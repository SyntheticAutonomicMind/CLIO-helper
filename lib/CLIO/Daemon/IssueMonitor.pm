package CLIO::Daemon::IssueMonitor;

use strict;
use warnings;
use utf8;

binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

use Carp qw(croak);
use JSON::PP qw(encode_json decode_json);
use File::Spec;
use POSIX qw(strftime);
use FindBin;
use CLIO::Daemon::GH;

=head2 _gh_run

Run a gh CLI subcommand with stderr captured. Returns 1 on success, 0 on
failure. Centralised so failures (e.g. bot lacks permission to add labels or
close issues) do not pollute the log with gh's raw error output.

=cut

sub _gh_run {
    my ($self, @args) = @_;
    my $logger = sub {
        my ($level, $msg) = @_;
        $self->_log($level, $msg);
    };
    return $self->{gh}->run([@args], logger => $logger);
}

=head2 _safe_shell_arg

Sanitize a value for safe interpolation into shell commands.
Strips characters outside a conservative allowlist.

=cut

sub _safe_shell_arg {
    my ($val) = @_;
    return '' unless defined $val;
    $val =~ s/[^a-zA-Z0-9_\-\.\/\@\: ]//g;
    return $val;
}

=head1 NAME

CLIO::Daemon::IssueMonitor - GitHub Issue triage monitor

=head1 SYNOPSIS

    use CLIO::Daemon::IssueMonitor;
    
    my $monitor = CLIO::Daemon::IssueMonitor->new(
        config => $config_hashref,
        state  => $state_instance,
        debug  => 1,
    );
    
    $monitor->poll_cycle();

=head1 DESCRIPTION

Monitors GitHub repositories for new or updated issues and uses CLIO AI
to perform automated triage: classification, priority assignment, labeling,
and assignment.

Features:
- Polls for new/updated issues on a configurable interval
- Skips already-triaged issues (those with classification labels)
- Checks timeline events for linked commits (already-addressed detection)
- Posts triage summary comments
- Applies labels and assignments via gh CLI
- Tracks processed issues in State database to avoid re-processing

=cut

sub new {
    my ($class, %args) = @_;

    my $self = {
        config    => $args{config} || croak("config required"),
        state     => $args{state}  || croak("state required"),
        debug     => $args{debug}  || 0,
        analyzer  => undef,
        gh        => CLIO::Daemon::GH->new(debug => $args{debug} || 0),
        gh_token  => $args{config}{github_token} || $ENV{GH_TOKEN} || $ENV{GITHUB_TOKEN} || '',
        _repo_activity_cache => {},
    };
    
    bless $self, $class;
    
    # Auto-detect bot_username if not configured
    unless ($self->{config}{bot_username}) {
        # Use posting_token (the bot's token) to detect the bot username,
        # not github_token (which may be a personal token for a maintainer)
        my $detect_token = $self->{config}{posting_token} || $self->{gh_token};
        local $ENV{GH_TOKEN} = $detect_token if $detect_token;
        my $gh_user = `gh api user --jq '.login' 2>/dev/null`;
        if ($gh_user && $? == 0) {
            chomp $gh_user;
            $self->{config}{bot_username} = $gh_user;
            $self->_log("DEBUG", "Auto-detected bot_username: $gh_user");
        }
    }
    
    $self->_init_analyzer();
    
    return $self;
}

=head2 _init_analyzer

Initialize the CLIO Analyzer for issue triage.

=cut

sub _init_analyzer {
    my ($self) = @_;

    require CLIO::Daemon::Analyzer;

    $self->{analyzer} = CLIO::Daemon::Analyzer->new(
        model         => $self->{config}{model} || 'minimax/MiniMax-M3',
        route         => $self->{config}{route} || '',
        timeout       => $self->{config}{clio_timeout} || 900,
        fallback_timeout => $self->{config}{fallback_timeout} || 1600,
        debug         => $self->{debug},
        clio_path     => $self->{config}{clio_path} || 'clio',
        repos_path    => $self->{config}{repos_dir} || '',
        prompts_dir   => $self->{config}{prompts_dir} || '',
        prompt_file   => $self->_get_prompt_file(),
        placeholders  => $self->_build_placeholders(),
    );
}

=head2 _build_placeholders

Return the hashref of {{KEY}} substitutions to apply to prompt templates.
Reads values from config, falling back to sensible defaults so a missing
config value does not break the analyzer. Callers can pass this directly
to `CLIO::Daemon::Analyzer->new(placeholders => ...)`.

=cut

sub _build_placeholders {
    my ($self) = @_;

    my $cfg = $self->{config} || {};
    my $bot = $cfg->{bot_username} || 'CLIO-Bot';
    my $org = $cfg->{org_name} || ($self->_detect_org_name() || 'this organization');
    my $signature = $cfg->{bot_signature} || "- $bot";

    return {
        ORG_NAME     => $org,
        BOT_NAME     => $bot,
        BOT_SIGNATURE => $signature,
        REPO         => $cfg->{_placeholder_repo} || '',  # filled per-call if needed
    };
}

=head2 _detect_org_name

Best-effort org name detection from the first configured repo. Used as a
fallback when `org_name` is not explicitly set in config.

=cut

sub _detect_org_name {
    my ($self) = @_;
    my $repos = $self->{config}{repos} || [];
    return '' unless @$repos;
    return $repos->[0]{owner} || '';
}

=head2 _get_prompt_file

Get the path to the issue triage prompt file.

=cut

sub _get_prompt_file {
    my ($self) = @_;
    
    # Check custom prompts directory
    if ($self->{config}{prompts_dir} && -f "$self->{config}{prompts_dir}/issue-triage.md") {
        return "$self->{config}{prompts_dir}/issue-triage.md";
    }
    
    # Fall back to bundled prompt
    my $bundled = File::Spec->catfile($FindBin::Bin, 'prompts', 'issue-triage.md');
    return $bundled if -f $bundled;
    
    return '';
}

=head2 poll_cycle

Run a single poll cycle: fetch new issues, analyze, and triage.

=cut

sub poll_cycle {
    my ($self) = @_;
    
    for my $repo (@{$self->{config}{repos}}) {
        my $owner = $repo->{owner};
        my $name  = $repo->{repo};
        
        eval {
            $self->_poll_repo($owner, $name);
        };
        if ($@) {
            $self->_log("ERROR", "Failed to poll $owner/$name issues: $@");
        }
    }
}

=head2 _poll_repo

Poll a single repository for new/updated issues.

=cut

sub _poll_repo {
    my ($self, $owner, $name) = @_;
    
    $self->_log("DEBUG", "Polling issues for $owner/$name");
    
    # Skip inactive repos to conserve GitHub API rate limit budget
    unless ($self->_is_repo_active($owner, $name)) {
        return;
    }
    
    # Fetch recent issues (open, updated in last hour)
    my $issues = $self->_fetch_issues($owner, $name);
    return unless $issues && @$issues;
    
    $self->_log("INFO", "Found " . scalar(@$issues) . " issues to check in $owner/$name");
    
    for my $issue (@$issues) {
        my $issue_id = "issue:$owner/$name#$issue->{number}";

        # Reset per-issue flags. _re_analysis is set later if we've already
        # posted to this issue and new user activity is detected.
        $self->{_re_analysis} = 0;
        $self->{_mention_triggered} = 0;
        $self->{_mention_request_body} = '';

        # Skip if already has classification labels
        if ($self->_has_triage_labels($issue)) {
            $self->_log("DEBUG", "Skipping issue #$issue->{number} (already triaged)");
            $self->{state}->record_check($issue_id, 'skip-already-triaged');
            next;
        }

        # Skip old issues — don't respond to issues older than
        # max_response_age_hours (default 24h). This prevents the bot
        # from triaging stale issues that have already been archived or
        # resolved upstream.
        my $max_age_hours = $self->{config}{max_response_age_hours} || 24;
        my $created_epoch = $self->_parse_iso8601($issue->{created_at});
        if ($created_epoch && (time() - $created_epoch) > ($max_age_hours * 3600)) {
            $self->_log("DEBUG", "Skipping issue #$issue->{number} (created >${max_age_hours}h ago)");
            $self->{state}->record_check($issue_id, 'skip-old');
            next;
        }
        
        # Skip bot-created issues
        if ($issue->{user} && $issue->{user}{type} eq 'Bot') {
            $self->_log("DEBUG", "Skipping issue #$issue->{number} (created by bot)");
            $self->{state}->record_check($issue_id, 'skip-bot');
            next;
        }
        
        # Check if we've already responded to this issue (authoritative DB check)
        my $last_response_time = $self->{state}->get_last_response($issue_id);
        if ($last_response_time) {
            # Direct @-mention of CLIO bypasses cooldown, response cap, and
            # the activity check. A user explicitly addressing the bot is an
            # authoritative request to re-analyze; silencing it because the
            # bot spoke recently is the exact failure mode this hook exists
            # to prevent.
            my $mention_body = $self->_find_mention_since(
                $owner, $name, $issue->{number}, $last_response_time
            );
            if (length $mention_body) {
                $self->{_mention_triggered} = 1;
                $self->{_mention_request_body} = $mention_body;
                $self->_log("INFO", "Issue #$issue->{number} directly addressed - bypassing cooldown/cap");
            } else {
                # Apply cooldown if no mention
                my $age = time() - $last_response_time;
                my $cooldown = ($self->{config}{issue_cooldown_minutes} || 60) * 60;
                if ($age < $cooldown) {
                    $self->_log("DEBUG", "Skipping issue #$issue->{number} (already responded, cooldown ${age}s)");
                    next;
                }

                # Cap: don't re-triage beyond max_responses_per_issue. Prevents
                # the bot from posting another near-duplicate analysis when
                # the conversation keeps cycling on an issue where a user
                # comment didn't materially change anything.
                my $max_responses = $self->{config}{max_responses_per_issue} || 2;
                my $response_count = $self->{state}->get_response_count($issue_id);
                if ($response_count >= $max_responses) {
                    $self->_log("INFO", "Skipping issue #$issue->{number} (cap reached: $response_count/$max_responses responses)");
                    $self->{state}->record_check($issue_id, 'skip-response-cap');
                    next;
                }

                # Cooldown passed - but only re-process if there's new user activity
                if (!$self->_has_new_user_comments($owner, $name, $issue->{number}, $last_response_time)) {
                    $self->_log("DEBUG", "Skipping issue #$issue->{number} (already responded, no new user activity)");
                    $self->{state}->record_check($issue_id, 'skip-already-responded');
                    next;
                }
            }

            $self->_log("INFO", "Re-checking issue #$issue->{number} (new user activity since our response)");
            $self->{_re_analysis} = 1;  # signal _build_issue_context / _triage_issue
        }
        
        # Skip if recently checked (even without responding - prevents rapid re-checks)
        my ($last_check, $last_action) = $self->{state}->get_last_check($issue_id);
        if ($last_check && !$last_response_time) {
            my $age = time() - $last_check;
            my $cooldown;
            if ($last_action && ($last_action eq 'skip' || $last_action eq 'processing' || $last_action eq 'dry-run')) {
                # CLIO failure (timeout/parse error) - retry sooner
                $cooldown = ($self->{config}{clio_failure_retry_minutes} || 5) * 60;
            } else {
                $cooldown = ($self->{config}{issue_cooldown_minutes} || 60) * 60;
            }
            if ($age < $cooldown) {
                $self->_log("DEBUG", "Skipping issue #$issue->{number} (checked ${age}s ago, cooldown ${cooldown}s)");
                next;
            }
        }
        
        # Skip if last comment is from CLIO/bot or maintainer (live API check)
        # Bypassed when a direct @-mention was detected above: the user's
        # mention IS the signal that re-analysis is wanted, regardless of
        # who currently holds the last-comment slot.
        unless ($self->{_mention_triggered}) {
            if ($self->_last_comment_is_from_bot($owner, $name, $issue->{number})) {
                $self->_log("DEBUG", "Skipping issue #$issue->{number} (last comment from bot/maintainer)");
                $self->{state}->record_check($issue_id, 'skip-bot-replied');
                next;
            }
        }
        
        # Claim this issue before starting (prevents double-post if cycles overlap)
        $self->{state}->record_check($issue_id, 'processing');

        # Triage this issue
        eval {
            $self->_triage_issue($owner, $name, $issue);
        };
        if ($@) {
            $self->_log("ERROR", "Failed to triage $owner/$name#$issue->{number}: $@");
            $self->{state}->record_check($issue_id, 'error');
        }
    }
}

=head2 _sync_repo

Clone or pull the latest code from a repository with submodule support.
Called lazily when we need code context for analysis.

=cut

sub _sync_repo {
    my ($self, $owner, $name) = @_;
    
    return unless $self->{config}{auto_pull};
    
    my $repos_dir = $self->{config}{repos_dir};
    $repos_dir =~ s/^~/$ENV{HOME}/;
    
    # Sanitize for shell interpolation
    my $s_repos_dir = _safe_shell_arg($repos_dir);
    my $s_owner     = _safe_shell_arg($owner);
    my $s_name      = _safe_shell_arg($name);
    
    # Create repos directory if needed
    unless (-d $repos_dir) {
        require File::Path;
        File::Path::mkpath($repos_dir);
        $self->_log("DEBUG", "Created repos directory: $repos_dir");
    }
    
    my $repo_path = "$repos_dir/$owner/$name";
    my $s_repo_path = "$s_repos_dir/$s_owner/$s_name";
    
    if (-d "$repo_path/.git") {
        # Repo exists, pull latest with submodules
        $self->_log("DEBUG", "Pulling latest for $owner/$name (with submodules)");
        my $result = `cd "$s_repo_path" && git pull --recurse-submodules 2>&1`;
        my $exit_code = $? >> 8;
        
        if ($exit_code != 0) {
            $self->_log("WARN", "Git pull failed for $owner/$name: $result");
            # Try reset and pull
            `cd "$s_repo_path" && git fetch origin --recurse-submodules && git reset --hard origin/HEAD && git submodule update --init --recursive 2>&1`;
        } else {
            # Ensure submodules are updated even if pull succeeded
            `cd "$s_repo_path" && git submodule update --init --recursive 2>&1`;
        }
    } else {
        # Clone the repo with submodules
        $self->_log("INFO", "Cloning $owner/$name with submodules");
        
        require File::Path;
        File::Path::mkpath("$repos_dir/$owner");
        
        my $clone_url = "https://github.com/$s_owner/$s_name.git";
        my $result = `git clone --recurse-submodules "$clone_url" "$s_repo_path" 2>&1`;
        my $exit_code = $? >> 8;
        
        if ($exit_code != 0) {
            $self->_log("WARN", "Git clone failed for $owner/$name: $result");
        } else {
            $self->_log("INFO", "Cloned $owner/$name to $repo_path");
        }
    }
}

=head2 _parse_iso8601

Parse an ISO 8601 timestamp (e.g. 2026-09-07T10:24:21Z) to Unix epoch.
Returns 0 on parse failure.

=cut

sub _parse_iso8601 {
    my ($self, $ts) = @_;

    return 0 unless $ts;

    if ($ts =~ /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})/) {
        require Time::Local;
        my ($y, $m, $d, $h, $min, $s) = ($1, $2, $3, $4, $5, $6);
        return Time::Local::timegm($s, $min, $h, $d, $m - 1, $y - 1900);
    }

    return 0;
}

=head2 _fetch_issues

Fetch recent issues from a repository using gh CLI.

=cut

sub _fetch_issues {
    my ($self, $owner, $name) = @_;
    
    my $token = $self->{gh_token};
    my $limit = $self->{config}{issue_poll_limit} || 10;
    
    # Fetch open issues updated recently
    my $s_owner = _safe_shell_arg($owner);
    my $s_name  = _safe_shell_arg($name);
    my $s_limit = _safe_shell_arg($limit);
    my $cmd = qq{gh api "repos/$s_owner/$s_name/issues?state=open&sort=updated&direction=desc&per_page=$s_limit" 2>/dev/null};
    
    # Set GH_TOKEN for gh CLI
    local $ENV{GH_TOKEN} = $token if $token;
    
    my $response = `$cmd`;
    if ($? != 0) {
        $self->_log("WARN", "Failed to fetch issues for $owner/$name (rate limited or API error)");
        return [];
    }
    
    my $issues;
    eval {
        $issues = decode_json($response);
    };
    if ($@ || ref($issues) ne 'ARRAY') {
        $self->_log("WARN", "Failed to parse issues response for $owner/$name");
        return [];
    }
    
    # Filter out pull requests (GitHub API returns PRs in issues endpoint)
    my @real_issues = grep { !$_->{pull_request} } @$issues;
    
    return \@real_issues;
}

=head2 _has_triage_labels

Check if an issue has already been triaged by CLIO-helper.

Only CLIO-applied labels indicate prior triage - specifically:
  priority:critical, priority:high, priority:medium, priority:low,
  triaged, clio-reviewed, needs-info

GitHub default labels (bug, enhancement, question, etc.) are NOT
triage indicators - users apply those when filing issues and should
not cause CLIO to skip triage.

=cut

sub _has_triage_labels {
    my ($self, $issue) = @_;
    
    # Only skip if CLIO-helper has already processed this issue.
    # GitHub default labels (bug, enhancement, question, etc.) are NOT
    # triage indicators - they are applied by users at filing time.
    my @clio_triage_labels = (
        "priority:critical",
        "priority:high",
        "priority:medium",
        "priority:low",
        "triaged",
        "clio-reviewed",
        "needs-info",
    );
    my %clio_set = map { $_ => 1 } @clio_triage_labels;
    
    for my $label (@{$issue->{labels} || []}) {
        my $name = ref($label) ? $label->{name} : $label;
        return 1 if $clio_set{$name};
    }
    
    return 0;
}

=head2 _triage_issue

Analyze and triage a single issue.

=cut

sub _triage_issue {
    my ($self, $owner, $name, $issue) = @_;
    
    my $number = $issue->{number};
    my $issue_id = "issue:$owner/$name#$number";
    
    $self->_log("INFO", "Triaging $owner/$name#$number: $issue->{title}");
    
    # Build context for the analyzer
    my $context = $self->_build_issue_context($owner, $name, $issue);
    
    # Pre-filter with programmatic guardrails
    my $guardrail_result = $self->_check_guardrails($context);
    if ($guardrail_result->{action} ne 'proceed') {
        $self->_log("INFO", "Guardrails triggered for issue #$number: $guardrail_result->{action}");
        $self->_log("DEBUG", "Flags: " . join(', ', @{$guardrail_result->{flags}}));
        
        if ($guardrail_result->{action} eq 'moderate') {
            # High-severity: skip triage and close the issue
            $self->_log("WARN", "Issue #$number blocked by guardrails: " .
                join(', ', @{$guardrail_result->{flags}}));
            my $triage = {
                recommendation => 'close',
                close_reason   => 'Closed by automated moderation.',
                summary       => 'Content flagged by security guardrails.',
            };
            $self->_post_close_comment($owner, $name, $number, $triage);
            if ($self->{config}{dry_run}) {
                $self->{state}->record_check($issue_id, 'dry-run');
            } else {
                $self->{state}->record_response($issue_id, 'auto_moderate',
                    "Guardrail flags: " . join(', ', @{$guardrail_result->{flags}}));
            }
            return;
        } elsif ($guardrail_result->{action} eq 'flag') {
            # Medium-severity: proceed with caution
            $self->_log("INFO", "Issue #$number flagged by guardrails - proceeding with caution");
        }
    }
    
    # Run analysis
    my $result = $self->{analyzer}->analyze($context);
    
    unless ($result && $result->{action}) {
        $self->_log("WARN", "No actionable result from analyzer for #$number");
        $self->{state}->record_check($issue_id, 'no-result');
        return;
    }
    
    $self->_log("INFO", "Triage result for #$number: $result->{action}");

    # Get triage data - prefer the structured triage from Analyzer,
    # fall back to extracting from the raw message
    my $triage = $result->{triage} || $self->_extract_triage_json($result);

    # Note: we intentionally do NOT programmatically override the model's
    # `already-addressed` recommendation. Earlier versions of this code
    # used a regex-based persistence detector to catch cases like "still
    # broken" / "not fixed" and force the recommendation to ready-for-review
    # when the user reported persistence. That guard was too narrow (it
    # missed indirect signals like "I believe I am on master" + "let me
    # test more configs") and brittle (the regex had to be expanded every
    # time a new phrasing came up). The prompt's RE-ANALYSIS PROTOCOL now
    # instructs the model to engage with the user's actual message and
    # default to ready-for-review unless the user explicitly confirms
    # resolution - the model does this reasoning better than a regex can.

    # No-meaningful-change guard: if this is a re-analysis and the AI's
    # new triage would be substantively identical to the prior response,
    # skip posting to avoid posting a duplicate of the bot's own comment
    # when a user's follow-up didn't actually change anything material.
    # Bypassed when the user directly @-mentioned CLIO: if someone took
    # the trouble to address the bot, they want a response, not silence.
    if ($triage && $self->{_re_analysis} && $context->{prior_response} && !$self->{_mention_triggered}) {
        if ($self->_is_substantively_same($triage, $context->{prior_response})) {
            $self->_log("INFO", "Skipping follow-up comment: no substantive change from prior response");
            $self->{state}->record_check($issue_id, 'skip-no-change');
            # record_check already prevents re-trying; do NOT call
            # record_response with 'skip' - that would trap the issue as
            # "already responded" on all future cycles.
            return;
        }
    }

    if ($triage) {
        # Pass current labels so apply_triage only removes labels that exist
        my @current_labels = map { ref($_) ? $_->{name} : $_ } @{$issue->{labels} || []};

        # Apply triage results
        $self->_apply_triage($owner, $name, $number, $triage, \@current_labels);
    } else {
        $self->_log("WARN", "Could not extract triage JSON for #$number");
    }
   
   # Record the result. Skip actions do NOT post a comment, so they must
   # use record_check (not record_response) to avoid permanently blocking
   # the issue on future cycles.
   if ($result->{action} eq 'skip') {
       $self->{state}->record_check($issue_id, 'skip');
   } elsif ($self->{config}{dry_run}) {
       # In dry-run mode, don't write a "response" record (that would
       # trigger the response cooldown and prevent re-checking). Use
       # record_check with a dry-run action instead so the issue is
       # revisited on the next poll cycle.
       $self->{state}->record_check($issue_id, 'dry-run');
   } else {
       $self->{state}->record_response($issue_id, $result->{action}, $result->{message} || '');
   }
}

=head2 _build_issue_context

Build analysis context for an issue (similar to workflow ISSUE_INFO.md).

=cut

sub _build_issue_context {
    my ($self, $owner, $name, $issue) = @_;

    my $number = $issue->{number};

    # Sync repo first to ensure we have the latest code (including submodules)
    # This is critical for analyzing submodule-heavy repos like fewtarius/llama-ai
    # where CachyLLama is a submodule that must be updated for the bot to
    # see the actual code it needs to analyze.
    $self->_sync_repo($owner, $name);

    # Fetch comments
    my $comments = $self->_fetch_issue_comments($owner, $name, $number);

    # Fetch timeline events
    my $events = $self->_fetch_issue_events($owner, $name, $number);

    # Build current labels string
    my @label_names = map { ref($_) ? $_->{name} : $_ } @{$issue->{labels} || []};
    my $labels_str = @label_names ? join(', ', @label_names) : 'none';

    # Determine repo-specific path for code context
    my $repos_dir = $self->{config}{repos_dir} || '';
    $repos_dir =~ s/^~/$ENV{HOME}/;  # Expand tilde
    my $repo_path = '';
    if ($repos_dir && -d "$repos_dir/$owner/$name") {
        $repo_path = "$repos_dir/$owner/$name";
    } elsif ($repos_dir && -d "$repos_dir/$owner/" . lc($name)) {
        $repo_path = "$repos_dir/$owner/" . lc($name);
    }

    # Re-analysis context: when this is a follow-up to a prior bot response,
    # surface the prior recommendation + summary so the analyzer can engage
    # with what was already said instead of starting from scratch.
    my $issue_id = "issue:$owner/$name#$number";
    my $prior_response;
    my $prior_message;
    my $prior_posted_at;
    if ($self->{_re_analysis}) {
        my $history = $self->{state}->get_response_history($issue_id, 1);
        if ($history && @$history) {
            $prior_message   = $history->[0]{message} || '';
            $prior_posted_at = $history->[0]{posted_at} || '';
        }
    }

    # Build context hash (Analyzer expects this format)
    my $context = {
        type              => 'issue',
        repo              => "$owner/$name",
        repos_path        => $repo_path,
        re_analysis       => $self->{_re_analysis} ? 1 : 0,
        mention_triggered => $self->{_mention_triggered} ? 1 : 0,
        mention_request   => $self->{_mention_request_body} || '',
        prior_response    => $prior_message,
        prior_response_posted_at => $prior_posted_at,
        bot_username      => $self->{config}{bot_username} || '',
        maintainers       => $self->{config}{maintainers} || [],
        discussion        => {
            number   => $number,
            title    => $issue->{title},
            body     => $issue->{body} || '',
            author   => $issue->{user}{login} || 'unknown',
            url      => $issue->{html_url} || "https://github.com/$owner/$name/issues/$number",
            category => 'issue',
            labels   => $labels_str,
        },
        comments => $comments,
        events   => $events,
    };

    return $context;
}

=head2 _fetch_issue_comments

Fetch comments on an issue.

=cut

sub _fetch_issue_comments {
    my ($self, $owner, $name, $number) = @_;
    
    local $ENV{GH_TOKEN} = $self->{gh_token} if $self->{gh_token};
    
    my $s_owner  = _safe_shell_arg($owner);
    my $s_name   = _safe_shell_arg($name);
    my $s_number = _safe_shell_arg($number);
    my $cmd = qq{gh api "repos/$s_owner/$s_name/issues/$s_number/comments" 2>/dev/null};
    my $response = `$cmd`;
    return [] if $? != 0;
    
    my $data;
    eval { $data = decode_json($response); };
    return [] if $@ || ref($data) ne 'ARRAY';
    
    my @comments;
    for my $c (@$data) {
        push @comments, {
            author  => $c->{user}{login} || 'unknown',
            body    => $c->{body} || '',
            created => $c->{created_at} || '',
        };
    }
    
    return \@comments;
}

=head2 _last_comment_is_from_bot

Check if the most recent comment on an issue is from CLIO/bot or a maintainer.

Returns 1 if the last commenter is the bot or a maintainer, 0 otherwise.

=cut

sub _last_comment_is_from_bot {
    my ($self, $owner, $name, $number) = @_;
    
    local $ENV{GH_TOKEN} = $self->{gh_token} if $self->{gh_token};
    
    # Fetch all comments sorted by created date descending, take the first
    # (GitHub REST API defaults to ascending sort, so we must sort ourselves
    # or fetch enough to find the last one)
    my $s_owner  = _safe_shell_arg($owner);
    my $s_name   = _safe_shell_arg($name);
    my $s_number = _safe_shell_arg($number);
    my $cmd = qq{gh api "repos/$s_owner/$s_name/issues/$s_number/comments?per_page=100" 2>/dev/null};
    my $response = `$cmd`;
    return 0 if $? != 0;
    
    my $data;
    eval { $data = decode_json($response); };
    return 0 if $@ || ref($data) ne 'ARRAY';
    return 0 unless @$data;
    
    # Last element is the most recent comment (API returns ascending by default)
    my $last_comment = $data->[-1];
    my $last_author = $last_comment->{user}{login} || '';
    my $maintainers = $self->{config}{maintainers} || [];
    
    # Check if last commenter is a maintainer (skip if maintainer replied)
    if (grep { $_ eq $last_author } @$maintainers) {
        $self->_log("DEBUG", "Last comment on $owner/$name#$number is from maintainer $last_author, skipping");
        return 1;
    }
    
    # Check if last commenter is a bot
    my $bot_user = $self->{config}{bot_username} || '';
    return 1 if $last_author =~ /clio/i;
    return 1 if $last_author =~ /\[bot\]$/;
    return 1 if $last_author eq 'github-actions';
    return 1 if $bot_user && $last_author eq $bot_user;
    
    return 0;
}

=head2 _has_new_user_comments

Check if there are new comments from non-bot users since a given timestamp.
Used to determine if we should re-process an issue we already responded to.

=cut

sub _has_new_user_comments {
    my ($self, $owner, $name, $number, $since_ts) = @_;
    
    local $ENV{GH_TOKEN} = $self->{gh_token} if $self->{gh_token};
    
    # Convert epoch to ISO 8601 for GitHub API since parameter
    my $since_iso = POSIX::strftime("%Y-%m-%dT%H:%M:%SZ", gmtime($since_ts));
    
    my $s_owner    = _safe_shell_arg($owner);
    my $s_name     = _safe_shell_arg($name);
    my $s_number   = _safe_shell_arg($number);
    my $s_since    = _safe_shell_arg($since_iso);
    my $cmd = qq{gh api "repos/$s_owner/$s_name/issues/$s_number/comments?since=$s_since&per_page=100" 2>/dev/null};
    my $response = `$cmd`;
    return 0 if $? != 0;
    
    my $data;
    eval { $data = decode_json($response); };
    return 0 if $@ || ref($data) ne 'ARRAY';
    
    my $bot_user = $self->{config}{bot_username} || '';
    my $maintainers = $self->{config}{maintainers} || [];
    
    for my $comment (@$data) {
        my $author = $comment->{user}{login} || '';

        # Skip bot comments
        next if $author =~ /clio/i;
        next if $author =~ /\[bot\]$/;
        next if $author eq 'github-actions';
        next if $bot_user && $author eq $bot_user;

        # Skip maintainer comments (maintainers handle it themselves)
        next if grep { $_ eq $author } @$maintainers;

        # Found a new user comment since our response
        return 1;
    }

    return 0;
}

=head2 _is_bot_mention

Detect whether a comment body contains a direct @-mention of the bot.

Recognises (case-insensitive):
- @<configured bot_username>
- @clio-bot / @clio_bot / @cliobot
- @clio (alone)

The @ must be preceded by a non-word character (or start of string) so
that email addresses and mid-word occurrences (e.g. "subclio") do not
trigger. Used to let any user summon the bot by @-mentioning it,
not just maintainers.

=cut

sub _is_bot_mention {
    my ($self, $body) = @_;

    return 0 unless defined $body && length($body);

    my $bot_user = $self->{config}{bot_username} || '';
    my $pattern;

    if ($bot_user) {
        $pattern = qr/(?:^|[^\w])\@(?:\Q$bot_user\E|clio(?:[-_]?bot)?)\b/i;
    } else {
        $pattern = qr/(?:^|[^\w])\@clio(?:[-_]?bot)?\b/i;
    }

    return $body =~ $pattern ? 1 : 0;
}

=head2 _find_mention_since

Fetch comments since a timestamp and return the body of the most recent
comment containing a bot mention, or empty string. Used to bypass
cooldown/response-cap gates when a user directly addresses the bot.

Returns '' if no mention is found or the API call fails.

=cut

sub _find_mention_since {
    my ($self, $owner, $name, $number, $since_ts) = @_;

    local $ENV{GH_TOKEN} = $self->{gh_token} if $self->{gh_token};

    my $since_iso = POSIX::strftime("%Y-%m-%dT%H:%M:%SZ", gmtime($since_ts));

    my $s_owner  = _safe_shell_arg($owner);
    my $s_name   = _safe_shell_arg($name);
    my $s_number = _safe_shell_arg($number);
    my $s_since  = _safe_shell_arg($since_iso);
    my $cmd = qq{gh api "repos/$s_owner/$s_name/issues/$s_number/comments?since=$s_since&per_page=100" 2>/dev/null};
    my $response = `$cmd`;
    return '' if $? != 0;

    my $data;
    eval { $data = decode_json($response); };
    return '' if $@ || ref($data) ne 'ARRAY';

    # Walk newest -> oldest so we return the most recent mention.
    for my $comment (reverse @$data) {
        my $author = $comment->{user}{login} || '';

        # The bot cannot @-mention itself in a way that should retrigger
        # its own analysis. Skip self-authored comments defensively.
        my $bot_user = $self->{config}{bot_username} || '';
        next if $bot_user && $author eq $bot_user;
        next if $author =~ /clio/i;
        next if $author =~ /\[bot\]$/;
        next if $author eq 'github-actions';

        if ($self->_is_bot_mention($comment->{body} || '')) {
            return $comment->{body} || '';
        }
    }

    return '';
}

=head2 _fetch_issue_events

Fetch timeline events for an issue (linked commits, close/reopen history).

=cut

sub _fetch_issue_events {
    my ($self, $owner, $name, $number) = @_;
    
    local $ENV{GH_TOKEN} = $self->{gh_token} if $self->{gh_token};
    
    my $s_owner  = _safe_shell_arg($owner);
    my $s_name   = _safe_shell_arg($name);
    my $s_number = _safe_shell_arg($number);
    my $cmd = qq{gh api "repos/$s_owner/$s_name/issues/$s_number/timeline" 2>/dev/null};
    my $response = `$cmd`;
    return [] if $? != 0;
    
    my $data;
    eval { $data = decode_json($response); };
    return [] if $@ || ref($data) ne 'ARRAY';
    
    my @events;
    for my $e (@$data) {
        my $event = $e->{event} || '';
        next unless $event =~ /^(referenced|closed|reopened|cross-referenced)$/;
        
        push @events, {
            event    => $event,
            actor    => $e->{actor}{login} || 'unknown',
            created  => $e->{created_at} || '',
            commit   => $e->{commit_id} ? substr($e->{commit_id}, 0, 8) : '',
        };
    }
    
    return \@events;
}

=head2 _extract_triage_json

Extract triage JSON from analyzer response.

=cut

sub _extract_triage_json {
    my ($self, $result) = @_;
    
    my $message = $result->{message} || '';
    
    # Strip ANSI escape codes
    $message =~ s/\x{1b}\[[0-9;]*[mK]//g;
    
    # Try to find JSON in markdown code fence first
    my $json_str;
    if ($message =~ /```json\s*(\{.*?\})\s*```/s) {
        $json_str = $1;
    }
    
    # Try balanced brace extraction for nested JSON (handles root_cause, etc.)
    unless ($json_str) {
        $json_str = $self->_extract_balanced_json($message, 'classification');
    }
    
    # Last resort: simple non-nested match
    unless ($json_str) {
        if ($message =~ /(\{[^{}]*"classification"[^{}]*\})/s) {
            $json_str = $1;
        }
    }
    
    unless ($json_str) {
        $self->_log("WARN", "Could not find JSON in analyzer response");
        $self->_log("DEBUG", "Response was: " . substr($message, 0, 500));
        return undef;
    }
    
    # Strip any remaining ANSI codes from extracted JSON
    $json_str =~ s/\x{1b}\[[0-9;]*[mK]//g;
    
    my $triage;
    eval {
        $triage = decode_json($json_str);
    };
    if ($@) {
        $self->_log("WARN", "Failed to parse JSON: $@");
        $self->_log("DEBUG", "JSON was: " . substr($json_str, 0, 500));
        return undef;
    }
    
    return $triage if ref($triage) eq 'HASH' && $triage->{classification};
    
    return undef;
}

=head2 _extract_balanced_json

Extract the largest balanced JSON object containing a specific key.
Handles nested objects and arrays (unlike simple regex).

=cut

sub _extract_balanced_json {
    my ($self, $text, $required_key) = @_;
    
    my $best_json;
    my $best_len = 0;
    
    # Find all opening braces and try to match balanced JSON
    while ($text =~ /\{/g) {
        my $start = pos($text) - 1;
        my $depth = 1;
        my $in_string = 0;
        my $escape = 0;
        my $pos = $start + 1;
        my $len = length($text);
        
        while ($pos < $len && $depth > 0) {
            my $ch = substr($text, $pos, 1);
            
            if ($escape) {
                $escape = 0;
            } elsif ($ch eq '\\' && $in_string) {
                $escape = 1;
            } elsif ($ch eq '"' && !$escape) {
                $in_string = !$in_string;
            } elsif (!$in_string) {
                if ($ch eq '{') { $depth++; }
                elsif ($ch eq '}') { $depth--; }
                elsif ($ch eq '[') { $depth++; }
                elsif ($ch eq ']') { $depth--; }
            }
            $pos++;
        }
        
        if ($depth == 0) {
            my $candidate = substr($text, $start, $pos - $start);
            
            # Validate it's actual JSON with the required key
            if ($candidate =~ /"$required_key"/ && length($candidate) > $best_len) {
                my $parsed;
                eval { $parsed = decode_json($candidate); };
                if (!$@ && ref($parsed) eq 'HASH') {
                    $best_json = $candidate;
                    $best_len = length($candidate);
                }
            }
        }
    }
    
    return $best_json;
}

=head2 _is_substantively_same

Compare a new triage to the bot's prior response and decide whether the
new triage would just restate the same conclusion. Used to avoid posting
duplicate near-identical summaries when a user comment didn't actually
change anything material.

Returns 1 if the recommendation, classification, priority, and the gist of
the summary all match the prior response, 0 otherwise.

=cut

sub _is_substantively_same {
    my ($self, $new_triage, $prior_message) = @_;

    return 0 unless $new_triage && $prior_message && length $prior_message;

    # Normalize: strip markdown emphasis, drop the standard CLIO footer,
    # collapse whitespace, lowercase. This compares the actual content
    # rather than markdown noise.
    my $normalize = sub {
        my $s = shift || '';
        $s =~ s/[`*_]//g;
        $s =~ s/\s+/ /g;
        # Strip the standard CLIO footer that follows every triage comment.
        $s =~ s/\s*this is an automated analysis\.\s*a maintainer will review shortly\.\s*//i;
        # Strip any other automated-* footer variants.
        $s =~ s/\s*automated\s+(triage|analysis)[\s\w.]*//i;
        $s = lc($s);
        $s =~ s/^\s+|\s+\z//g;
        return $s;
    };

    my $new_summary = $normalize->($new_triage->{summary} || '');
    return 0 unless length $new_summary;

    # Pull summary-shaped content out of the prior comment by extracting
    # the first chunk after "Analysis:" or "**Analysis:**". Fall back to
    # the full prior message if those headers aren't present.
    my $prior_summary = $prior_message;
    if ($prior_message =~ /(?:^|\n)(?:\*\*)?Analysis:?\*?\*?\s*(.{0,800})/s) {
        $prior_summary = $1;
    }
    $prior_summary = $normalize->($prior_summary);

    return 0 unless length $prior_summary;

    # Truncate to a comparable window and use a Jaccard-like token
    # similarity. If the first ~200 normalized chars of each share
    # >= 65% of their tokens, the new triage is effectively a restatement
    # of the prior one and we skip posting to avoid emitting a duplicate
    # bot comment that doesn't add anything the user hasn't already seen.
    my $new_short = substr($new_summary, 0, 200);
    my $prior_short = substr($prior_summary, 0, 200);

    my %new_tokens = map { $_ => 1 } split /\s+/, $new_short;
    my %prior_tokens = map { $_ => 1 } split /\s+/, $prior_short;
    my $new_count = scalar(keys %new_tokens);
    my $prior_count = scalar(keys %prior_tokens);
    return 0 unless $new_count || $prior_count;

    my $shared = 0;
    for my $t (keys %new_tokens) {
        $shared++ if $prior_tokens{$t};
    }
    # Jaccard = |A intersect B| / |A union B|
    my $union = $new_count + $prior_count - $shared;
    return 0 unless $union;

    my $jaccard = $shared / $union;

    return $jaccard >= 0.65 ? 1 : 0;
}

=head2 _apply_triage

Apply triage results: labels, assignment, comment. All side-effect operations
are best-effort - if the bot lacks permission to add labels, close issues, or
assign, the failure is logged once and the rest of the triage proceeds. The
triage comment is always posted because it is the primary deliverable.

$current_labels is a listref of label names already on the issue. It is used
to avoid trying to remove priority labels that were never applied (which
would error with "label not found" and spam the log).

=cut

sub _apply_triage {
    my ($self, $owner, $name, $number, $triage, $current_labels) = @_;

    my $dry_run = $self->{config}{dry_run};

    # Set GH_TOKEN to the posting bot token (may differ from github_token).
    if (!$dry_run) {
        my $posting_token = $self->{config}{posting_token} || $self->{gh_token};
        local $ENV{GH_TOKEN} = $posting_token if $posting_token;
    }

    # Apply labels (best-effort)
    my @labels = @{$triage->{labels} || []};
    if (@labels) {
        $self->_apply_labels($owner, $name, $number, $current_labels || [], \@labels);
    }

    # Assign (best-effort). Skipped for close recommendations since the
    # issue is going away.
    my $assign_to = $triage->{assign_to};
    if ($assign_to && ($triage->{recommendation} || '') ne 'close') {
        $self->_assign_issue($owner, $name, $number, $assign_to);
    }

    # Post comment based on recommendation - this is the primary deliverable
    # and runs even if label/assign/close steps above failed.
    my $rec = $triage->{recommendation} || 'ready-for-review';

    # Whether this is a follow-up to our own prior response. Used by the
    # comment formatters to label the comment as a follow-up rather than
    # re-emit an "Automated Triage Summary" header that looks like a fresh
    # triage to readers. When the user directly @-mentioned CLIO, label
    # the response as a direct reply so the user can see the bot heard
    # them.
    my $followup = $self->{_re_analysis} ? 1 : 0;
    my $mention_reply = $self->{_mention_triggered} ? 1 : 0;

    if ($rec eq 'close') {
        $self->_post_close_comment($owner, $name, $number, $triage);
    } elsif ($rec eq 'needs-info') {
        $self->_post_needs_info_comment($owner, $name, $number, $triage);
    } elsif ($rec eq 'already-addressed') {
        $self->_post_addressed_comment($owner, $name, $number, $triage);
    } else {
        $self->_post_triage_comment($owner, $name, $number, $triage, $followup, $mention_reply);
    }
}

=head2 _apply_labels

Apply triage labels to an issue. Best-effort: removes priority labels that
are actually on the issue, then tries to add each new label. Each step logs
a single warning on failure and continues.

Returns nothing meaningful - callers should not depend on the result.

=cut

sub _apply_labels {
    my ($self, $owner, $name, $number, $current_labels, $labels) = @_;

    my $dry_run = $self->{config}{dry_run};

    # Build the set of currently-applied label names for fast lookup
    my %current_set = map { $_ => 1 } @$current_labels;

    # Build the set of new labels (after trimming whitespace, dropping blanks)
    my @clean_labels = grep { defined && s/^\s+|\s+$//g && length } @$labels;
    my %new_set = map { $_ => 1 } @clean_labels;

    # Remove old CLIO priority labels that are on the issue but not in the
    # new set. We only remove labels that actually exist to avoid the
    # "label not found" error that previously spammed the log.
    my @priority_labels = qw(priority:critical priority:high priority:medium priority:low);
    for my $old_label (@priority_labels) {
        next unless $current_set{$old_label};
        next if $new_set{$old_label};  # same label is being reapplied

        if ($dry_run) {
            $self->_log("DRY-RUN", "Would remove label: $old_label");
            next;
        }

        my $ok = $self->_gh_run('issue', 'edit', '--repo', "$owner/$name", "$number", '--remove-label', $old_label);
        if ($ok) {
            $self->_log("DEBUG", "Removed label: $old_label");
        } else {
            $self->_log("WARN", "Could not remove label '$old_label' (continuing)");
        }
    }

    # Add each new label (best-effort)
    for my $label (@clean_labels) {
        if ($current_set{$label}) {
            $self->_log("DEBUG", "Label '$label' already on issue, skipping");
            next;
        }

        $self->_log("INFO", "  Adding label: $label");

        if ($dry_run) {
            next;
        }

        # Try to create the label in the repo. This may fail with 403/404 if
        # the bot lacks label-creation permission; that's fine, the next
        # step will report whether the label can be added.
        $self->_gh_run('label', 'create', '--repo', "$owner/$name", $label, '--color', 'c5def5');

        # Try to add the label. The bot may lack AddLabelsToLabelable
        # permission (e.g. on repos where it only has comment access).
        my $ok = $self->_gh_run('issue', 'edit', '--repo', "$owner/$name", "$number", '--add-label', $label);
        if (!$ok) {
            $self->_log("WARN", "Could not add label '$label' (bot may lack label permission - triage comment was still posted)");
        }
    }
}

=head2 _assign_issue

Assign an issue to a user. Best-effort: logs a warning on failure.

=cut

sub _assign_issue {
    my ($self, $owner, $name, $number, $assignee) = @_;

    my $dry_run = $self->{config}{dry_run};

    $self->_log("INFO", "  Assigning to: $assignee");

    if ($dry_run) {
        return;
    }

    my $ok = $self->_gh_run('issue', 'edit', '--repo', "$owner/$name", "$number", '--add-assignee', $assignee);
    if (!$ok) {
        $self->_log("WARN", "Could not assign to '$assignee' (bot may lack assignment permission)");
    }
}

=head2 _post_triage_comment

Post a triage summary comment on the issue.

=cut

sub _post_triage_comment {
    my ($self, $owner, $name, $number, $triage, $followup, $mention_reply) = @_;

    my $classification = $triage->{classification} || 'unknown';
    my $priority = $triage->{priority} || 'medium';
    my $completeness = $triage->{completeness} || 'N/A';
    my $summary = $triage->{summary} || 'Issue triaged successfully.';

    my $comment;
    if ($mention_reply) {
        $comment = "## Direct Reply (Re: @-mention)\n\n";
        $comment .= "_CLIO-Bot was directly addressed in a recent comment. Re-engaged with the thread based on what you said._\n\n";
    } elsif ($followup) {
        $comment = "## Follow-up Triage\n\n";
        $comment .= "_Re-analysis triggered by new activity on this issue. Updated triage based on the latest comments._\n\n";
    } else {
        $comment = "## Automated Triage Summary\n\n";
    }

    $comment .= "| Field | Value |\n|-------|-------|\n";
    $comment .= "| Classification | \`$classification\` |\n";
    $comment .= "| Priority | \`$priority\` |\n";
    $comment .= "| Completeness | ${completeness}% |\n\n";
    $comment .= "**Analysis:** $summary\n\n";
    
    # Root cause analysis (if present)
    if ($triage->{root_cause} && $triage->{root_cause}{hypothesis}) {
        my $rc = $triage->{root_cause};
        my $confidence = $rc->{confidence} || 'unknown';

        $comment .= "### Root Cause Analysis\n\n";
        $comment .= "**Confidence:** \`$confidence\`\n\n";

        # List affected files
        if ($rc->{files} && ref($rc->{files}) eq 'ARRAY' && @{$rc->{files}}) {
            $comment .= "**Relevant files:**\n";
            for my $f (@{$rc->{files}}) {
                $comment .= "- \`$f\`\n";
            }
            $comment .= "\n";
        }

        # List affected functions
        if ($rc->{functions} && ref($rc->{functions}) eq 'ARRAY' && @{$rc->{functions}}) {
            $comment .= "**Relevant functions:**\n";
            for my $f (@{$rc->{functions}}) {
                $comment .= "- \`$f\`\n";
            }
            $comment .= "\n";
        }

        $comment .= "$rc->{hypothesis}\n\n";
    }

    # Third-party integration review (if present)
    if ($triage->{third_party_review}
        && ref($triage->{third_party_review}) eq 'HASH'
        && $triage->{third_party_review}{triggered}) {
        my $tp = $triage->{third_party_review};

        $comment .= "### Third-Party Integration Review\n\n";

        # Verdict and blockers first. A maintainer should be able to approve
        # or redirect from the top of the block without reading the rest.
        my $verdict = $tp->{verdict} || 'maintainer-decision';
        $comment .= "**Verdict:** `$verdict`\n\n";

        if ($tp->{blocking_issues}
            && ref($tp->{blocking_issues}) eq 'ARRAY'
            && @{$tp->{blocking_issues}}) {
            $comment .= "**Blocking issues:**\n";
            for my $issue (@{$tp->{blocking_issues}}) {
                $comment .= "- $issue\n";
            }
            $comment .= "\n";
        }

        if ($tp->{entity}) {
            $comment .= "**Entity:** $tp->{entity}\n\n";
        }
        if ($tp->{age}) {
            $comment .= "**Age:** $tp->{age}\n\n";
        }

        if ($tp->{terms} && ref($tp->{terms}) eq 'HASH') {
            my $t = $tp->{terms};
            my @term_lines;
            push @term_lines, "- Logged: $t->{logged}" if $t->{logged};
            push @term_lines, "- Retention: $t->{retention}" if $t->{retention};
            push @term_lines, "- Content use: $t->{content_use}" if $t->{content_use};
            push @term_lines, "- Exceptions: $t->{exceptions}" if $t->{exceptions};
            if (@term_lines) {
                $comment .= "**Data terms:**\n";
                $comment .= "$_\n" for @term_lines;
                $comment .= "\n";
            }
        }

        # Build the rows before printing the header. The model does not always
        # emit objects here - plain strings are valid - and an unconditional
        # header produced an empty section in production.
        if ($tp->{capability_parity} && ref($tp->{capability_parity}) eq 'ARRAY') {
            my @cap_lines;
            for my $cp (@{$tp->{capability_parity}}) {
                if (ref($cp) eq 'HASH') {
                    next unless $cp->{capability};
                    my $replaced = $cp->{replaced_provider} || 'unknown';
                    my $proposed = $cp->{proposed} || 'unknown';
                    push @cap_lines, "- $cp->{capability}: replaced=`$replaced`, proposed=`$proposed`";
                } elsif (defined $cp && !ref($cp) && length $cp) {
                    push @cap_lines, "- $cp";
                }
            }
            if (@cap_lines) {
                $comment .= "**Capability parity:**\n";
                $comment .= "$_\n" for @cap_lines;
                $comment .= "\n";
            }
        }

        if ($tp->{credential_model}) {
            $comment .= "**Credential model:** $tp->{credential_model}\n\n";
        }
        if ($tp->{existing_bar}) {
            $comment .= "**Existing bar in this project:** $tp->{existing_bar}\n\n";
        }
        if ($tp->{consistency}) {
            $comment .= "**Consistency:** $tp->{consistency}\n\n";
        }

        if ($tp->{unverified}
            && ref($tp->{unverified}) eq 'ARRAY'
            && @{$tp->{unverified}}) {
            $comment .= "**Unverified:**\n";
            for my $item (@{$tp->{unverified}}) {
                $comment .= "- $item\n";
            }
            $comment .= "\n";
        }
    }
    
    # Affected areas (if present)
    if ($triage->{affected_areas} && ref($triage->{affected_areas}) eq 'ARRAY' && @{$triage->{affected_areas}}) {
        $comment .= "### Affected Areas\n\n";
        for my $area (@{$triage->{affected_areas}}) {
            $comment .= "- $area\n";
        }
        $comment .= "\n";
    }
    
    $comment .= "---\n";
    $comment .= "_This is an automated analysis. A maintainer will review shortly._\n";
    
    $self->_post_comment($owner, $name, $number, $comment);
}

=head2 _post_close_comment

Post a close comment and close the issue.

=cut

sub _post_close_comment {
    my ($self, $owner, $name, $number, $triage) = @_;
    
    my $reason = $triage->{close_reason} || 'Issue closed by automated triage.';
    my $summary = $triage->{summary} || '';
    
    my $comment = "## Automated Triage Result\n\n";
    $comment .= "This issue has been automatically closed.\n\n";
    $comment .= "**Reason:** $reason\n\n";
    $comment .= "$summary\n\n" if $summary;
    $comment .= "If you believe this is incorrect, please reopen the issue with additional information.\n";
    
    $self->_post_comment($owner, $name, $number, $comment);

    if ($self->{config}{dry_run}) {
        $self->_log("DRY-RUN", "Would close issue");
        return;
    }

    # Best-effort close. The bot may lack the closeIssue GraphQL permission
    # on some repos; in that case the comment is still posted and a
    # maintainer can close manually.
    my $ok = $self->_gh_run('issue', 'close', '--repo', "$owner/$name", "$number", '--reason', 'not planned');
    if (!$ok) {
        $self->_log("WARN", "Could not close issue (bot may lack close permission - triage comment was still posted)");
    }
}

=head2 _post_needs_info_comment

Post a needs-info comment.

=cut

sub _post_needs_info_comment {
    my ($self, $owner, $name, $number, $triage) = @_;
    
    my $summary = $triage->{summary} || 'More information is needed.';
    my @missing = @{$triage->{missing_info} || ['Additional details needed']};
    
    my $comment = "## More Information Needed\n\n";
    $comment .= "$summary\n\n";
    $comment .= "**Please provide:**\n";
    $comment .= join("\n", map { "- $_" } @missing) . "\n\n";
    $comment .= "Once you've added this information, the issue will be re-evaluated.\n";
    
    $self->_post_comment($owner, $name, $number, $comment);

    if ($self->{config}{dry_run}) {
        $self->_log("DRY-RUN", "Would add needs-info label");
        return;
    }

    # Best-effort needs-info label. The bot may not be able to create
    # the label in this repo or add it to the issue; log a single
    # warning and move on.
    $self->_gh_run('label', 'create', '--repo', "$owner/$name", 'needs-info', '--color', 'd876e3');
    my $ok = $self->_gh_run('issue', 'edit', '--repo', "$owner/$name", "$number", '--add-label', 'needs-info');
    if (!$ok) {
        $self->_log("WARN", "Could not add 'needs-info' label (continuing - triage comment was still posted)");
    }
}

=head2 _post_addressed_comment

Post an already-addressed comment.

=cut

sub _post_addressed_comment {
    my ($self, $owner, $name, $number, $triage) = @_;
    
    my $summary = $triage->{summary} || 'This issue appears to have been addressed by recent commits.';
    
    my $comment = "## Already Addressed\n\n";
    $comment .= "$summary\n\n";
    $comment .= "_This is an automated analysis. Please reopen if the issue persists._\n";
    
    $self->_post_comment($owner, $name, $number, $comment);
}

=head2 _post_comment

Post a comment on a GitHub issue.

=cut

sub _post_comment {
    my ($self, $owner, $name, $number, $body) = @_;
    
    if ($self->{config}{dry_run}) {
        $self->_log("DRY-RUN", "Would post comment on $owner/$name#$number:\n$body");
        return;
    }
    
    local $ENV{GH_TOKEN} = $self->{config}{posting_token} || $self->{gh_token};
    
    # Write body to temp file for safety (avoids shell escaping issues)
    require File::Temp;
    my ($fh, $tmpfile) = File::Temp::tempfile(UNLINK => 1);
    print $fh $body;
    close $fh;

    my $ok = $self->_gh_run('issue', 'comment', '--repo', "$owner/$name", "$number", '--body-file', $tmpfile);

    if ($ok) {
        $self->_log("INFO", "Posted triage comment on $owner/$name#$number");
    } else {
        $self->_log("ERROR", "Failed to post comment on $owner/$name#$number");
    }
}

=head2 _check_guardrails

Run programmatic guardrails on issue content before AI analysis.
Checks title, body, and comments for prompt injection, social engineering,
encoded content, and invisible character attacks.

=cut

sub _check_guardrails {
    my ($self, $context) = @_;
    
    require CLIO::Daemon::Guardrails;
    my $guard = CLIO::Daemon::Guardrails->new(debug => $self->{debug});
    
    # Combine all text to check
    my @text_parts;
    push @text_parts, $context->{discussion}{title} || '';
    push @text_parts, $context->{discussion}{body} || '';
    
    for my $comment (@{$context->{comments} || []}) {
        push @text_parts, $comment->{body} || '';
    }
    
    my $full_text = join("\n\n", @text_parts);
    
    return $guard->check($full_text);
}

=head2 _log

Log a message with timestamp and level.

=cut

sub _log {
    my ($self, $level, $msg) = @_;
    
    return if $level eq 'DEBUG' && !$self->{debug};
    
    my $timestamp = strftime("%Y-%m-%d %H:%M:%S", localtime);
    print STDERR "[$timestamp][$level][IssueMonitor] $msg\n";
}

=head2 _is_repo_active

Check if a repository has been active recently (at least one push within
min_repo_activity_days). Results are cached in-memory for
repo_activity_cache_hours (default 24) to avoid an extra API call
per repo on every poll cycle.

=cut

sub _is_repo_active {
    my ($self, $owner, $name) = @_;

    my $min_days = $self->{config}{min_repo_activity_days} || 180;
    my $cache_hours = $self->{config}{repo_activity_cache_hours} || 24;
    my $cache_ttl = $cache_hours * 3600;

    my $repo_key = "$owner/$name";
    my $cached = $self->{_repo_activity_cache}{$repo_key};
    if ($cached && (time() - $cached->{checked}) < $cache_ttl) {
        return $cached->{active};
    }

    local $ENV{GH_TOKEN} = $self->{gh_token} if $self->{gh_token};

    my $s_owner = _safe_shell_arg($owner);
    my $s_name  = _safe_shell_arg($name);
    my $cmd = qq{gh api "repos/$s_owner/$s_name" --jq '.pushed_at' 2>/dev/null};
    my $response = `$cmd`;

    if ($? != 0) {
        # Can't determine activity - assume active so we don't miss issues
        $self->_log("DEBUG", "Could not check activity for $owner/$name, assuming active");
        $self->{_repo_activity_cache}{$repo_key} = { checked => time(), active => 1 };
        return 1;
    }

    chomp $response;
    my $pushed_epoch = $self->_parse_iso8601($response);
    if (!$pushed_epoch) {
        $self->{_repo_activity_cache}{$repo_key} = { checked => time(), active => 1 };
        return 1;
    }

    my $is_active = (time() - $pushed_epoch) < ($min_days * 86400);
    $self->{_repo_activity_cache}{$repo_key} = { checked => time(), active => $is_active };

    if (!$is_active) {
        $self->_log("INFO", "Skipping $owner/$name (inactive for more than $min_days days)");
    }

    return $is_active;
}

1;

__END__

=head1 AUTHOR

CLIO Development Team

=head1 LICENSE

GPL-3.0-only

=cut
