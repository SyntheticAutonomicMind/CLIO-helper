package CLIO::Daemon::PRMonitor;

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
failure. Centralised so failures (e.g. bot lacks label permission) do not
pollute the log with gh's raw error output.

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

CLIO::Daemon::PRMonitor - GitHub Pull Request review monitor

=head1 SYNOPSIS

    use CLIO::Daemon::PRMonitor;
    
    my $monitor = CLIO::Daemon::PRMonitor->new(
        config => $config_hashref,
        state  => $state_instance,
        debug  => 1,
    );
    
    $monitor->poll_cycle();

=head1 DESCRIPTION

Monitors GitHub repositories for new or updated pull requests and uses
CLIO AI to perform automated code review: analyzing changes, identifying
issues, and posting review comments.

Features:
- Polls for new/updated PRs on a configurable interval
- Skips draft PRs, bot PRs, and already-reviewed PRs
- Fetches PR diff, changed files, and description
- Posts review comments with code analysis
- Tracks processed PRs in State database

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

Initialize the CLIO Analyzer for PR review.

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
config value does not break the analyzer.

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

Get the path to the PR review prompt file.

=cut

sub _get_prompt_file {
    my ($self) = @_;
    
    if ($self->{config}{prompts_dir} && -f "$self->{config}{prompts_dir}/pr-review.md") {
        return "$self->{config}{prompts_dir}/pr-review.md";
    }
    
    my $bundled = File::Spec->catfile($FindBin::Bin, 'prompts', 'pr-review.md');
    return $bundled if -f $bundled;
    
    return '';
}

=head2 poll_cycle

Run a single poll cycle: fetch new PRs, analyze, and review.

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
            $self->_log("ERROR", "Failed to poll $owner/$name PRs: $@");
        }
    }
}

=head2 _poll_repo

Poll a single repository for new/updated PRs.

=cut

sub _poll_repo {
    my ($self, $owner, $name) = @_;
    
    $self->_log("DEBUG", "Polling PRs for $owner/$name");
    
    # Skip inactive repos to conserve GitHub API rate limit budget
    unless ($self->_is_repo_active($owner, $name)) {
        return;
    }
    
    my $prs = $self->_fetch_prs($owner, $name);
    return unless $prs && @$prs;
    
    $self->_log("INFO", "Found " . scalar(@$prs) . " PRs to check in $owner/$name");
    
    for my $pr (@$prs) {
        my $pr_id = "pr:$owner/$name#$pr->{number}";

        # Reset per-PR flags. _mention_triggered is set later when a direct
        # @-mention is detected, bypassing cooldown/cap/last-review gates.
        $self->{_mention_triggered} = 0;
        $self->{_mention_request_body} = '';

        # Skip draft PRs
        if ($pr->{draft}) {
            $self->_log("DEBUG", "Skipping PR #$pr->{number} (draft)");
            next;
        }

        # Skip bot PRs
        if ($pr->{user} && $pr->{user}{type} eq 'Bot') {
            $self->_log("DEBUG", "Skipping PR #$pr->{number} (bot)");
            $self->{state}->record_check($pr_id, 'skip-bot');
            next;
        }

        # Check if we've already responded to this PR (authoritative DB check)
        my $last_response_time = $self->{state}->get_last_response($pr_id);
        if ($last_response_time) {
            # Direct @-mention of CLIO bypasses cooldown and the no-new-
            # activity skip. A user explicitly addressing the bot is an
            # authoritative re-review request.
            my $mention_body = $self->_find_mention_since(
                $owner, $name, $pr->{number}, $last_response_time
            );
            my $has_mention = length $mention_body ? 1 : 0;
            if ($has_mention) {
                $self->{_mention_triggered} = 1;
                $self->{_mention_request_body} = $mention_body;
                $self->_log("INFO", "PR #$pr->{number} directly addressed - bypassing cooldown");
            }

            # We already posted a review. Check if there are new commits.
            my $has_new_commits = 0;
            # Get the SHA from the most recent response (not from discussion_checks,
            # which gets overwritten with skip-* actions on subsequent checks)
            my $last_review_sha = $self->_get_last_review_sha($pr_id);
            if ($last_review_sha) {
                my $head_sha = $pr->{head}{sha} || '';
                if ($last_review_sha ne substr($head_sha, 0, length($last_review_sha))) {
                    $has_new_commits = 1;
                }
            }

            # Only re-review if there are new commits since our last review,
            # new user activity, or a direct @-mention of CLIO.
            unless ($has_new_commits || $has_mention) {
                # Also check for new user comments since our response
                if (!$self->_has_new_user_comments($owner, $name, $pr->{number}, $last_response_time)) {
                    $self->_log("DEBUG", "Skipping PR #$pr->{number} (already reviewed, no new commits or user activity)");
                    $self->{state}->record_check($pr_id, 'skip-already-reviewed');
                    next;
                }
            }

            # Apply cooldown even for new commits/activity, unless the user
            # directly @-mentioned the bot.
            unless ($has_mention) {
                my $age = time() - $last_response_time;
                my $cooldown = ($self->{config}{pr_cooldown_minutes} || 30) * 60;
                if ($age < $cooldown) {
                    $self->_log("DEBUG", "Skipping PR #$pr->{number} (in cooldown, ${age}s ago)");
                    next;
                }
            }

            $self->_log("INFO", "Re-reviewing PR #$pr->{number} (" .
                ($has_new_commits ? "new commits"
                 : $has_mention ? "direct @-mention"
                 : "new user activity") . ")");
        } else {
            # Never responded - apply check cooldown to avoid rapid rechecks
            my ($last_check, $last_action) = $self->{state}->get_last_check($pr_id);
            if ($last_check) {
                my $age = time() - $last_check;
                my $cooldown;
                if ($last_action && ($last_action eq 'skip' || $last_action eq 'processing')) {
                    # CLIO failure (timeout/parse error) - retry sooner
                    $cooldown = ($self->{config}{clio_failure_retry_minutes} || 5) * 60;
                } else {
                    $cooldown = ($self->{config}{pr_cooldown_minutes} || 30) * 60;
                }
                if ($age < $cooldown) {
                    $self->_log("DEBUG", "Skipping PR #$pr->{number} (checked ${age}s ago, cooldown ${cooldown}s)");
                    next;
                }
            }
        }

        # Skip if last review comment is from CLIO/bot or maintainer (live API check)
        # BUT: if a maintainer requested re-review OR the bot was directly
        # @-mentioned, don't skip.
        my $re_review_requested = 0;
        if ($last_response_time) {
            my $re_review_ctx = $self->_get_re_review_context($owner, $name, $pr->{number}, $last_response_time);
            if ($re_review_ctx) {
                $re_review_requested = 1;
                $self->_log("INFO", "Re-review requested by maintainer for PR #$pr->{number}");
            }
        }

        if (!$re_review_requested && !$self->{_mention_triggered} && $self->_last_review_is_from_bot($owner, $name, $pr->{number})) {
            $self->_log("DEBUG", "Skipping PR #$pr->{number} (last comment from bot or maintainer)");
            $self->{state}->record_check($pr_id, 'skip-bot-reviewed');
            next;
        }
        
        # Claim before processing
        $self->{state}->record_check($pr_id, 'processing');
        
        # Check for re-review context
        my $re_review_context = '';
        if ($last_response_time) {
            $re_review_context = $self->_get_re_review_context($owner, $name, $pr->{number}, $last_response_time);
        }
        
        # Review this PR
        eval {
            $self->_review_pr($owner, $name, $pr, $re_review_context);
        };
        if ($@) {
            $self->_log("ERROR", "Failed to review $owner/$name#$pr->{number}: $@");
            $self->{state}->record_check($pr_id, 'error');
            # Restore branch on error too
            $self->_restore_branch();
        }
    }
}

=head2 _fetch_prs

Fetch recent open PRs from a repository.

=cut

sub _fetch_prs {
    my ($self, $owner, $name) = @_;
    
    my $limit = $self->{config}{pr_poll_limit} || 10;
    
    local $ENV{GH_TOKEN} = $self->{gh_token} if $self->{gh_token};
    
    my $s_owner = _safe_shell_arg($owner);
    my $s_name  = _safe_shell_arg($name);
    my $s_limit = _safe_shell_arg($limit);
    my $cmd = qq{gh api "repos/$s_owner/$s_name/pulls?state=open&sort=updated&direction=desc&per_page=$s_limit" 2>/dev/null};
    my $response = `$cmd`;
    if ($? != 0) {
        $self->_log("WARN", "Failed to fetch PRs for $owner/$name (rate limited or API error)");
        return [];
    }
    
    my $prs;
    eval { $prs = decode_json($response); };
    if ($@ || ref($prs) ne 'ARRAY') {
        $self->_log("WARN", "Failed to parse PRs response for $owner/$name");
        return [];
    }
    
    return $prs;
}

=head2 _review_pr

Analyze and review a single PR.

=cut

sub _review_pr {
    my ($self, $owner, $name, $pr, $re_review_context) = @_;
    
    my $number = $pr->{number};
    my $pr_id = "pr:$owner/$name#$number";
    my $head_sha = substr($pr->{head}{sha} || 'unknown', 0, 8);
    
    $self->_log("INFO", "Reviewing $owner/$name#$number: $pr->{title}");
    
    # Check if this is a re-review (new commits since last review)
    my $is_update = 0;
    my ($last_check, $last_action) = $self->{state}->get_last_check($pr_id);
    if ($last_action && $last_action =~ /^reviewed:sha:/) {
        $is_update = 1;
    }
    
    # Build context
    my $context = $self->_build_pr_context($owner, $name, $pr, $is_update, $pr_id);

    # Pre-filter with programmatic guardrails
    my $guardrail_result = $self->_check_guardrails($context);
    if ($guardrail_result->{action} ne 'proceed') {
        $self->_log("INFO", "Guardrails triggered for PR #$number: $guardrail_result->{action}");
        $self->_log("DEBUG", "Flags: " . join(', ', @{$guardrail_result->{flags}}));

        if ($guardrail_result->{action} eq 'moderate') {
            # High-severity: skip review entirely and alert maintainers
            $self->_log("WARN", "PR #$number blocked by guardrails: " .
                join(', ', @{$guardrail_result->{flags}}));
            $self->{state}->record_check($pr_id, "guardrail:blocked");
            $self->_restore_branch();
            return;
        } elsif ($guardrail_result->{action} eq 'flag') {
            # Medium-severity: proceed with caution, log the flags
            $self->_log("INFO", "PR #$number flagged by guardrails - proceeding with caution");
        }
    }

    # Add re-review context if present
    if ($re_review_context && length($re_review_context)) {
        $context->{re_review} = 1;
        $context->{re_review_request} = $re_review_context;
    }

    # Surface direct @-mention as a distinct signal so the analyzer
    # treats it as an authoritative correction rather than a generic
    # comment in the activity list.
    if ($self->{_mention_triggered} && length($self->{_mention_request_body})) {
        $context->{mention_triggered} = 1;
        $context->{mention_request} = $self->{_mention_request_body};
        # Treat a mention as a re-review too so the prompt's
        # re-review framing applies.
        $context->{re_review} = 1;
        $context->{re_review_request} = $self->{_mention_request_body}
            unless $context->{re_review_request};
    }
    
    # Run analysis
    my $result = $self->{analyzer}->analyze($context);
    
    unless ($result && $result->{action} && $result->{action} ne 'skip') {
        $self->_log("WARN", "No actionable result from analyzer for PR #$number");
        $self->{state}->record_check($pr_id, "no-result:sha:$head_sha");
        $self->_restore_branch();
        return;
    }
    
    # Extract review JSON - prefer structured review from Analyzer,
    # fall back to extracting from raw message
    my $review = $result->{review} || $self->_extract_review_json($result);
    
    # No-meaningful-change suppression: if this is a re-review and the AI's
    # new review would be substantively identical to the prior response,
    # skip posting to avoid posting a duplicate of the bot's own comment
    # when a user's follow-up didn't actually change anything material.
    # Bypassed when the user directly @-mentioned CLIO: if someone took
    # the trouble to address the bot, they want a response, not silence.
    if ($review && $is_update && $context->{prior_response} && !$self->{_mention_triggered}) {
        # Get prior response from state
        my $history = $self->{state}->get_response_history($pr_id, 1);
        my $prior_message = $history && @$history ? $history->[0]{message} : '';
        
        if ($self->_is_substantively_same($review, $prior_message)) {
            $self->_log("INFO", "Skipping follow-up review: no substantive change from prior response");
            $self->{state}->record_check($pr_id, 'skip-no-change');
            # record_check already prevents re-trying; do NOT call
            # record_response with 'skip' - that would trap the PR as
            # "already reviewed" on all future cycles.
            $self->_restore_branch();
            return;
        }
    }
    
    my $posted = 0;
    if ($review) {
        # Format and post structured review
        my $comment = $self->_format_review_comment($review, $is_update);
        $self->_post_review($owner, $name, $number, $comment);
        $posted = 1;
        
        # Apply labels
        my @labels = @{$review->{suggested_labels} || []};
        $self->_apply_labels($owner, $name, $number, \@labels) if @labels;
    } elsif ($result->{action} eq 'respond' && $result->{message}) {
        # Fall back to raw message if JSON extraction fails
        $self->_post_review($owner, $name, $number, $result->{message});
        $posted = 1;
    }
    
    # Only record as reviewed if we actually posted something
    if ($posted) {
        $self->{state}->record_response($pr_id, "reviewed:sha:$head_sha", $result->{message} || '');
    } else {
        $self->_log("WARN", "PR #$number analysis produced no review content, not recording as reviewed");
        $self->{state}->record_check($pr_id, "no-review-content:sha:$head_sha");
    }
    
    # Restore the repo to its original branch after review
    $self->_restore_branch();
}

=head2 _extract_review_json

Extract review JSON from analyzer response.

=cut

sub _extract_review_json {
    my ($self, $result) = @_;
    
    my $message = $result->{message} || '';
    
    # Try to find JSON with recommendation field (review-specific)
    if ($message =~ /(\{[^{}]*"recommendation"[^{}]*\})/s) {
        my $json_str = $&;
        my $review;
        eval { $review = decode_json($json_str); };
        return $review unless $@;
    }
    
    # Try parsing the whole message as JSON
    my $review;
    eval { $review = decode_json($message); };
    return $review if !$@ && ref($review) eq 'HASH' && $review->{recommendation};
    
    # Try to find JSON block in markdown
    if ($message =~ /```json\s*(\{.*?\})\s*```/s) {
        eval { $review = decode_json($1); };
        return $review if !$@ && ref($review) eq 'HASH' && $review->{recommendation};
    }
    
    return undef;
}

=head2 _format_review_comment

Format review JSON into a GitHub comment.

=cut

sub _format_review_comment {
    my ($self, $review, $is_update) = @_;
    
    my $recommendation = $review->{recommendation} || 'needs-review';
    my $test_cov = $review->{test_coverage} || 'unknown';
    my $breaking = $review->{breaking_changes} ? 'true' : 'false';
    my $summary = $review->{summary} || 'Analysis complete.';
    
    my ($emoji, $verdict);
    if ($recommendation eq 'approve' || $recommendation eq 'approved') {
        $emoji = ':white_check_mark:'; $verdict = 'LGTM - Ready for Human Review';
    } elsif ($recommendation eq 'needs-changes') {
        $emoji = ':warning:'; $verdict = 'Changes Requested';
    } elsif ($recommendation eq 'security-concern') {
        $emoji = ':no_entry:'; $verdict = 'Security Review Required';
    } else {
        $emoji = ':mag:'; $verdict = 'Needs Review';
    }
    
    my $header = $is_update ? "CLIO Automated Review (Updated)" : "CLIO Automated Review";

    # Indicate if this was a requested re-review
    my $is_re_review = $review->{_re_review} || 0;
    if ($is_re_review) {
        $header = "CLIO Automated Re-Review (Requested)";
    }

    # Direct @-mention of CLIO gets a distinct header so the user can see
    # at a glance that the bot heard them.
    if ($self->{_mention_triggered}) {
        $header = "CLIO Automated Re-Review (Direct Reply)";
    }

    my $comment = "## $emoji $header: $verdict\n\n";
    $comment .= "**Summary:** $summary\n\n";
    $comment .= "| Metric | Value |\n|--------|-------|\n";
    $comment .= "| Test Coverage | \`$test_cov\` |\n";
    $comment .= "| Breaking Changes | \`$breaking\` |\n\n";
    
    # Security concerns
    if ($review->{security_concerns} && ref($review->{security_concerns}) eq 'ARRAY' && @{$review->{security_concerns}}) {
        $comment .= "### :lock: Security Concerns\n\n";
        for my $concern (@{$review->{security_concerns}}) {
            $comment .= ":warning: $concern\n";
        }
        $comment .= "\n";
    }
    
    # Third-party integration review
    if ($review->{third_party_review}
        && ref($review->{third_party_review}) eq 'HASH'
        && $review->{third_party_review}{triggered}) {
        my $tp = $review->{third_party_review};

        $comment .= "### :globe_with_meridians: Third-Party Integration Review\n\n";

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

        $comment .= "**Entity:** $tp->{entity}\n\n" if $tp->{entity};
        $comment .= "**Age:** $tp->{age}\n\n" if $tp->{age};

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

        $comment .= "**Credential model:** $tp->{credential_model}\n\n" if $tp->{credential_model};
        $comment .= "**Existing bar in this project:** $tp->{existing_bar}\n\n" if $tp->{existing_bar};
        $comment .= "**Consistency:** $tp->{consistency}\n\n" if $tp->{consistency};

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

    # File-level findings
    if ($review->{file_comments} && ref($review->{file_comments}) eq 'ARRAY' && @{$review->{file_comments}}) {
        $comment .= "### File Review\n\n";
        
        for my $fc (@{$review->{file_comments}}) {
            next unless $fc->{file} && $fc->{findings};
            $comment .= "#### \`$fc->{file}\`\n\n";
            
            for my $finding (@{$fc->{findings}}) {
                my $sev = $finding->{severity} || 'note';
                my $desc = $finding->{description} || '';
                my $ctx = $finding->{context} || '';
                
                my $sev_icon;
                if ($sev eq 'error') { $sev_icon = ':x: **Error**'; }
                elsif ($sev eq 'warning') { $sev_icon = ':warning: **Warning**'; }
                elsif ($sev eq 'suggestion') { $sev_icon = ':bulb: **Suggestion**'; }
                else { $sev_icon = ':memo: **Note**'; }
                
                $comment .= "$sev_icon - $desc\n";
                $comment .= "  > _${ctx}_\n" if $ctx;
                $comment .= "\n";
            }
        }
    }
    
    # Style issues
    if ($review->{style_issues} && ref($review->{style_issues}) eq 'ARRAY' && @{$review->{style_issues}}) {
        $comment .= "### Style Issues\n\n";
        for my $issue (@{$review->{style_issues}}) {
            $comment .= "- $issue\n";
        }
        $comment .= "\n";
    }
    
    # Documentation issues
    if ($review->{documentation_issues} && ref($review->{documentation_issues}) eq 'ARRAY' && @{$review->{documentation_issues}}) {
        $comment .= "### Documentation\n\n";
        for my $issue (@{$review->{documentation_issues}}) {
            $comment .= "- $issue\n";
        }
        $comment .= "\n";
    }
    
    # Detailed feedback
    if ($review->{detailed_feedback} && ref($review->{detailed_feedback}) eq 'ARRAY' && @{$review->{detailed_feedback}}) {
        $comment .= "### Overall Feedback\n\n";
        for my $fb (@{$review->{detailed_feedback}}) {
            $comment .= "- $fb\n";
        }
        $comment .= "\n";
    }
    
    $comment .= "---\n";
    $comment .= "_This is an automated review. A human maintainer will provide final approval._\n";
    
    return $comment;
}

=head2 _apply_labels

Apply labels to a PR.

=cut

sub _apply_labels {
    my ($self, $owner, $name, $number, $labels) = @_;

    return unless @$labels;
    return if $self->{config}{dry_run};

    local $ENV{GH_TOKEN} = $self->{config}{posting_token} || $self->{gh_token};

    for my $label (@$labels) {
        $label =~ s/^\s+|\s+$//g;
        next unless $label;

        $self->_log("INFO", "  Adding label: $label");

        # Best-effort label creation + application. Failures (e.g. bot
        # lacks label permission) are logged as a single warning and the
        # rest of the label list continues.
        $self->_gh_run('label', 'create', '--repo', "$owner/$name", $label, '--color', 'c5def5');
        my $ok = $self->_gh_run('pr', 'edit', '--repo', "$owner/$name", "$number", '--add-label', $label);
        if (!$ok) {
            $self->_log("WARN", "Could not add label '$label' to PR (bot may lack label permission)");
        }
    }
}

=head2 _build_pr_context

Build analysis context for a PR.

=cut

sub _build_pr_context {
    my ($self, $owner, $name, $pr, $is_update, $pr_id) = @_;
    
    my $number = $pr->{number};
    
    # Fetch diff
    my $diff = $self->_fetch_pr_diff($owner, $name, $number);
    
    # Fetch changed files list
    my $files = $self->_fetch_pr_files($owner, $name, $number);
    
    # Fetch review comments
    my $comments = $self->_fetch_pr_comments($owner, $name, $number);
    
    # Build files summary
    my $files_summary = '';
    for my $f (@$files) {
        my $status = $f->{status} || 'modified';
        my $additions = $f->{additions} || 0;
        my $deletions = $f->{deletions} || 0;
        $files_summary .= "- $f->{filename} ($status, +$additions/-$deletions)\n";
    }
    
    # Sync repo and checkout PR branch for code context
    my $repo_path = $self->_sync_repo($owner, $name);
    my $original_branch = '';
    if ($repo_path) {
        $original_branch = $self->_checkout_pr_head($repo_path, $pr);
    }
    
    # Re-review context: when this is a follow-up to a prior bot response,
    # surface the prior recommendation + summary so the analyzer can engage
    # with what was already said instead of starting from scratch.
    my $prior_response;
    my $prior_posted_at;
    if ($is_update) {
        my $history = $self->{state}->get_response_history($pr_id, 1);
        if ($history && @$history) {
            $prior_response   = $history->[0]{message} || '';
            $prior_posted_at  = $history->[0]{posted_at} || '';
        }
    }
    
    my $context = {
        type              => 'pull_request',
        repo              => "$owner/$name",
        repos_path        => $repo_path,
        re_review         => $is_update ? 1 : 0,
        mention_triggered => $self->{_mention_triggered} ? 1 : 0,
        mention_request   => $self->{_mention_request_body} || '',
        prior_response    => $prior_response,
        prior_response_posted_at => $prior_posted_at,
        discussion        => {
            number   => $number,
            title    => $pr->{title},
            body     => $pr->{body} || '',
            author   => $pr->{user}{login} || 'unknown',
            url      => $pr->{html_url} || "https://github.com/$owner/$name/pull/$number",
            category => 'pull_request',
            diff     => $diff,
            files    => $files_summary,
            base     => $pr->{base}{ref} || 'main',
            head     => $pr->{head}{ref} || 'unknown',
            head_sha => $pr->{head}{sha} || '',
        },
        comments => $comments,
    };
    
    # Store original branch for restoration after review
    $self->{_original_branch} = $original_branch if $original_branch;
    $self->{_repo_path}       = $repo_path if $repo_path;
    
    return $context;
}

=head2 _sync_repo

Clone or pull the repository for code context during reviews.
Returns the local repo path on success, empty string on failure.

=cut

sub _sync_repo {
    my ($self, $owner, $name) = @_;
    
    my $repos_dir = $self->{config}{repos_dir} || '';
    $repos_dir =~ s/^~/$ENV{HOME}/;
    return '' unless $repos_dir;
    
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
        # Repo exists, fetch all branches and pull - MUST recurse submodules
        # or the bot will see stale code (e.g. fewtarius/llama-ai#11).
        $self->_log("DEBUG", "Fetching latest for $owner/$name (with submodules)");
        local $ENV{GH_TOKEN} = $self->{gh_token} if $self->{gh_token};
        my $result = `cd "$s_repo_path" && git fetch --all --recurse-submodules 2>&1 && git pull --rebase --recurse-submodules 2>&1`;
        my $exit_code = $? >> 8;
        if ($exit_code != 0) {
            $self->_log("WARN", "Git fetch/pull failed for $owner/$name, trying reset: $result");
            # Reset and re-pull with submodules explicitly
            `cd "$s_repo_path" && git fetch --recurse-submodules origin 2>&1`;
            `cd "$s_repo_path" && git reset --hard origin/HEAD 2>&1`;
            `cd "$s_repo_path" && git submodule update --init --recursive 2>&1`;
        } else {
            # Ensure nested submodules are also updated
            `cd "$s_repo_path" && git submodule update --init --recursive 2>&1`;
        }
    } else {
        # Clone the repo - must recurse submodules on initial clone
        $self->_log("INFO", "Cloning $owner/$name for PR review context (with submodules)");
        require File::Path;
        File::Path::mkpath("$repos_dir/$owner");

        local $ENV{GH_TOKEN} = $self->{gh_token} if $self->{gh_token};
        my $clone_url = "https://github.com/$s_owner/$s_name.git";
        my $result = `git clone --recurse-submodules "$clone_url" "$s_repo_path" 2>&1`;
        my $exit_code = $? >> 8;

        if ($exit_code != 0) {
            $self->_log("WARN", "Git clone failed for $owner/$name: $result");
            return '';
        }
        $self->_log("INFO", "Cloned $owner/$name to $repo_path");
    }
    
    return (-d $repo_path) ? $repo_path : '';
}

=head2 _checkout_pr_head

Checkout the PR's head commit so CLIO can read the actual source files.
Returns the original branch name for later restoration.

=cut

sub _checkout_pr_head {
    my ($self, $repo_path, $pr) = @_;
    
    my $head_sha = $pr->{head}{sha} || '';
    my $head_ref = $pr->{head}{ref} || '';
    my $head_repo = $pr->{head}{repo}{full_name} || '';
    my $base_ref = $pr->{base}{ref} || 'main';
    
    return '' unless $repo_path && -d $repo_path;
    return '' unless $head_sha;
    
    # Sanitize for shell interpolation
    my $s_repo_path = _safe_shell_arg($repo_path);
    my $s_head_sha  = _safe_shell_arg($head_sha);
    my $s_head_ref  = _safe_shell_arg($head_ref);
    
    # Record the current branch so we can restore it
    my $original_branch = `cd "$s_repo_path" && git rev-parse --abbrev-ref HEAD 2>/dev/null`;
    chomp $original_branch;
    
    # If we're in detached HEAD, capture the full SHA as restore point
    if ($original_branch eq 'HEAD' || !$original_branch) {
        my $original_sha = `cd "$s_repo_path" && git rev-parse HEAD 2>/dev/null`;
        chomp $original_sha;
        $original_branch = $original_sha || 'HEAD';
    }
    
    # Fetch the PR head if it's from a fork
    local $ENV{GH_TOKEN} = $self->{gh_token} if $self->{gh_token};
    
    if ($head_repo && $head_repo ne "$pr->{base}{repo}{full_name}") {
        # PR from a fork - fetch the head ref
        # Sanitize the clone URL from the GitHub API (untrusted input)
        my $head_clone_url = $pr->{head}{repo}{clone_url} || "https://github.com/$head_repo.git";
        my $s_head_clone_url = _safe_shell_arg($head_clone_url);
        $self->_log("DEBUG", "Fetching PR head from fork: $head_repo");
        `cd "$s_repo_path" && git fetch "$s_head_clone_url" "$s_head_ref" 2>&1`;
    }
    
    # Checkout the head SHA
    $self->_log("DEBUG", "Checking out PR head: $head_sha");
    my $result = `cd "$s_repo_path" && git checkout "$s_head_sha" 2>&1`;
    my $exit_code = $? >> 8;
    
    if ($exit_code != 0) {
        $self->_log("WARN", "Failed to checkout PR head $head_sha: $result");
        # Try to restore original branch/SHA
        my $s_orig = _safe_shell_arg($original_branch);
        `cd "$s_repo_path" && git checkout "$s_orig" 2>/dev/null`;
        return '';
    }
    
    return $original_branch;
}

=head2 _restore_branch

Restore the repo to its original branch after review.

=cut

sub _restore_branch {
    my ($self) = @_;
    
    my $repo_path = delete $self->{_repo_path} || '';
    my $original_branch = delete $self->{_original_branch} || '';
    
    return unless $repo_path && $original_branch && -d $repo_path;
    
    my $s_repo_path = _safe_shell_arg($repo_path);
    my $s_orig = _safe_shell_arg($original_branch);
    
    $self->_log("DEBUG", "Restoring to $original_branch in $repo_path");
    `cd "$s_repo_path" && git checkout "$s_orig" 2>/dev/null`;
}

=head2 _fetch_pr_diff

Fetch the diff for a PR.

=cut

sub _fetch_pr_diff {
    my ($self, $owner, $name, $number) = @_;
    
    local $ENV{GH_TOKEN} = $self->{gh_token} if $self->{gh_token};
    
    my $s_owner  = _safe_shell_arg($owner);
    my $s_name   = _safe_shell_arg($name);
    my $s_number = _safe_shell_arg($number);
    my $cmd = qq{gh api "repos/$s_owner/$s_name/pulls/$s_number" -H "Accept: application/vnd.github.diff" 2>/dev/null};
    my $diff = `$cmd`;
    return '' if $? != 0;
    
    # Truncate very large diffs
    my $max_len = $self->{config}{max_diff_size} || 50000;
    if (length($diff) > $max_len) {
        $diff = substr($diff, 0, $max_len) . "\n\n... [diff truncated at ${max_len} chars] ...\n";
    }
    
    return $diff;
}

=head2 _fetch_pr_files

Fetch list of changed files in a PR.

=cut

sub _fetch_pr_files {
    my ($self, $owner, $name, $number) = @_;
    
    local $ENV{GH_TOKEN} = $self->{gh_token} if $self->{gh_token};
    
    my $s_owner  = _safe_shell_arg($owner);
    my $s_name   = _safe_shell_arg($name);
    my $s_number = _safe_shell_arg($number);
    my $cmd = qq{gh api "repos/$s_owner/$s_name/pulls/$s_number/files" 2>/dev/null};
    my $response = `$cmd`;
    return [] if $? != 0;
    
    my $files;
    eval { $files = decode_json($response); };
    return [] if $@ || ref($files) ne 'ARRAY';
    
    return $files;
}

=head2 _fetch_pr_comments

Fetch review comments and issue comments on a PR.

=cut

sub _fetch_pr_comments {
    my ($self, $owner, $name, $number) = @_;
    
    local $ENV{GH_TOKEN} = $self->{gh_token} if $self->{gh_token};
    
    # Get issue-level comments
    my $s_owner  = _safe_shell_arg($owner);
    my $s_name   = _safe_shell_arg($name);
    my $s_number = _safe_shell_arg($number);
    my $cmd = qq{gh api "repos/$s_owner/$s_name/issues/$s_number/comments" 2>/dev/null};
    my $response = `$cmd`;
    
    my @comments;
    if ($? == 0) {
        my $data;
        eval { $data = decode_json($response); };
        if (!$@ && ref($data) eq 'ARRAY') {
            for my $c (@$data) {
                push @comments, {
                    author  => $c->{user}{login} || 'unknown',
                    body    => $c->{body} || '',
                    created => $c->{created_at} || '',
                };
            }
        }
    }
    
    return \@comments;
}

=head2 _last_review_is_from_bot

Check if the most recent PR review comment is from CLIO/bot or a maintainer.

Returns 1 if the last reviewer is the bot or a maintainer, 0 otherwise.

=cut

sub _last_review_is_from_bot {
    my ($self, $owner, $name, $number) = @_;
    
    local $ENV{GH_TOKEN} = $self->{gh_token} if $self->{gh_token};
    
    # Fetch all comments and check the last one
    # (GitHub REST API returns ascending by default, so last element is newest)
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
    
    # Last element is the most recent comment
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
Used to determine if we should re-review a PR we already responded to.

=cut

sub _has_new_user_comments {
    my ($self, $owner, $name, $number, $since_ts) = @_;
    
    local $ENV{GH_TOKEN} = $self->{gh_token} if $self->{gh_token};
    
    # Convert epoch to ISO 8601 for GitHub API since parameter
    my $since_iso = POSIX::strftime("%Y-%m-%dT%H:%M:%SZ", gmtime($since_ts));
    
    my $s_owner  = _safe_shell_arg($owner);
    my $s_name   = _safe_shell_arg($name);
    my $s_number = _safe_shell_arg($number);
    my $s_since  = _safe_shell_arg($since_iso);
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
        
        # Check for re-review request from maintainer FIRST
        # (must come before bot skip, since maintainer may also be bot_username
        # if github_token is a personal token)
        if (grep { $_ eq $author } @$maintainers) {
            if ($self->_is_re_review_request($comment->{body} || '')) {
                return 1;  # Treat as new activity requiring re-review
            }
            next;  # Skip other maintainer comments
        }
        
        # Skip bot comments
        next if $author =~ /clio/i;
        next if $author =~ /\[bot\]$/;
        next if $author eq 'github-actions';
        next if $bot_user && $author eq $bot_user;
        
        # Found a new user comment since our response
        return 1;
    }
    
    return 0;
}

=head2 _is_re_review_request

Check if a comment body contains a re-review request.

Recognised patterns (case-insensitive):
- "re-review" / "re review" / "rereview"
- "please re-review" / "re-review this"
- "review again" / "review this again"
- "recheck" / "re-check"
- any direct @-mention of the bot (@clio, @clio-bot, @clio_bot, @<bot_username>)

Bare @-mentions count as re-review requests regardless of accompanying
keywords. A user who @-pings the bot has explicitly asked for engagement.

=cut

sub _is_re_review_request {
    my ($self, $body) = @_;
    return 0 unless defined $body && length($body);

    # Normalize whitespace for matching
    my $normalized = $body;
    $normalized =~ s/\s+/ /g;

    # Match re-review patterns
    return 1 if $normalized =~ /\bre-?\s*review\b/i;
    return 1 if $normalized =~ /\brereview\b/i;
    return 1 if $normalized =~ /\breview\s+again\b/i;
    return 1 if $normalized =~ /\bre-?\s*check\b/i;
    return 1 if $normalized =~ /\brecheck\b/i;

    # Bare @-mention of the bot is a re-review request in itself.
    return 1 if $self->_is_bot_mention($body);

    return 0;
}

=head2 _is_substantively_same

Compare a new review to the bot's prior response and decide whether the
new review would just restate the same conclusion. Used to avoid posting
duplicate near-identical reviews when a user comment didn't actually
change anything material.

Returns 1 if the recommendation, summary, and key findings all match the
prior response, 0 otherwise.

=cut

sub _is_substantively_same {
    my ($self, $new_review, $prior_message) = @_;

    return 0 unless $new_review && $prior_message && length $prior_message;

    # Normalize: strip markdown emphasis, drop the standard CLIO footer,
    # collapse whitespace, lowercase. This compares the actual content
    # rather than markdown noise.
    my $normalize = sub {
        my $s = shift || '';
        $s =~ s/[`*_]//g;
        $s =~ s/\s+/ /g;
        # Strip the standard CLIO footer that follows every review comment.
        $s =~ s/\s*this is an automated review\.\s*a human maintainer will provide final approval\.\s*//i;
        # Strip any other automated-* footer variants.
        $s =~ s/\s*automated\s+(review|analysis)[\s\w.]*//i;
        $s = lc($s);
        $s =~ s/^\s+|\s+\z//g;
        return $s;
    };

    my $new_summary = $normalize->($new_review->{summary} || '');
    return 0 unless length $new_summary;

    # Pull summary-shaped content out of the prior comment by extracting
    # the first chunk after "Summary:" or "**Summary:**". Fall back to
    # the full prior message if those headers aren't present.
    my $prior_summary = $prior_message;
    if ($prior_message =~ /(?:^|\n)(?:\*\*)?Summary:?\*?\*?\s*(.{0,800})/s) {
        $prior_summary = $1;
    }
    $prior_summary = $normalize->($prior_summary);

    return 0 unless length $prior_summary;

    # Truncate to a comparable window and use a Jaccard-like token
    # similarity. If the first ~200 normalized chars of each share
    # >= 65% of their tokens, the new review is effectively a restatement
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

=head2 _is_bot_mention

Detect whether a comment body contains a direct @-mention of the bot.

Recognises (case-insensitive):
- @<configured bot_username>
- @clio-bot / @clio_bot / @cliobot
- @clio (alone)

The @ must be preceded by a non-word character (or start of string) so
that email addresses and mid-word occurrences (e.g. "subclio") do not
trigger.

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
cooldown gates when a user directly addresses the bot.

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

    my $bot_user = $self->{config}{bot_username} || '';

    # Walk newest -> oldest so we return the most recent mention.
    for my $comment (reverse @$data) {
        my $author = $comment->{user}{login} || '';

        # The bot cannot @-mention itself in a way that should retrigger
        # its own analysis. Skip self-authored comments defensively.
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

=head2 _get_re_review_context

Extract re-review context from comments since a given timestamp.
Returns the body of the most recent re-review request or bot mention,
or empty string.

Looks for both:
- Re-review keyword patterns from maintainers (legacy behaviour)
- Direct @-mentions of the bot from any user (the new path - lets
  contributors, not just maintainers, summon the bot by @-pinging it)

The mention path takes precedence because it is the more explicit signal
of user intent.

=cut

sub _get_re_review_context {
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

    my $maintainers = $self->{config}{maintainers} || [];
    my $bot_user = $self->{config}{bot_username} || '';

    # First pass: look for any direct @-mention of the bot from any user.
    # Most recent mention wins.
    for my $comment (reverse @$data) {
        my $author = $comment->{user}{login} || '';
        next if $bot_user && $author eq $bot_user;
        next if $author =~ /clio/i;
        next if $author =~ /\[bot\]$/;
        next if $author eq 'github-actions';

        if ($self->_is_bot_mention($comment->{body} || '')) {
            return $comment->{body};
        }
    }

    # Second pass: fall back to legacy maintainer-only re-review requests.
    for my $comment (reverse @$data) {
        my $author = $comment->{user}{login} || '';
        next unless grep { $_ eq $author } @$maintainers;

        if ($self->_is_re_review_request($comment->{body} || '')) {
            return $comment->{body};
        }
    }

    return '';
}

=head2 _get_last_review_sha

Get the SHA from the most recent review response for a PR.
Uses the responses table (not discussion_checks) since the
discussion_checks last_action gets overwritten with skip-* actions.

=cut

sub _get_last_review_sha {
    my ($self, $pr_id) = @_;
    
    my $history = $self->{state}->get_response_history($pr_id, 10);
    for my $resp (@$history) {
        my $action = $resp->{action} || '';
        if ($action =~ /sha:(\w+)/) {
            return $1;
        }
    }
    
    return undef;
}

=head2 _post_review

Post a review comment on a PR.

=cut

sub _post_review {
    my ($self, $owner, $name, $number, $body) = @_;
    
    if ($self->{config}{dry_run}) {
        $self->_log("DRY-RUN", "Would post review on $owner/$name#$number:\n$body");
        return;
    }
    
    local $ENV{GH_TOKEN} = $self->{config}{posting_token} || $self->{gh_token};
    
    require File::Temp;
    my ($fh, $tmpfile) = File::Temp::tempfile(UNLINK => 1);
    print $fh $body;
    close $fh;
    
    my $ok = $self->_gh_run('pr', 'comment', '--repo', "$owner/$name", "$number", '--body-file', $tmpfile);

    if ($ok) {
        $self->_log("INFO", "Posted review on $owner/$name#$number");
    } else {
        $self->_log("ERROR", "Failed to post review on $owner/$name#$number");
    }
}

=head2 _check_guardrails

Run programmatic guardrails on PR content before AI analysis.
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
    print STDERR "[$timestamp][$level][PRMonitor] $msg\n";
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

=head2 _parse_iso8601

Parse an ISO 8601 timestamp to Unix epoch. Returns 0 on parse failure.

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

1;

__END__

=head1 AUTHOR

CLIO Development Team

=head1 LICENSE

GPL-3.0-only

=cut

=head2 _is_substantively_same

Compare a new review to the bot's prior response and decide whether the
new review would just restate the same conclusion. Used to avoid posting
duplicate near-identical reviews when a user comment didn't actually
change anything material.

Returns 1 if the recommendation, summary, and key findings all match the
prior response, 0 otherwise.

=cut

sub _is_substantively_same {
    my ($self, $new_review, $prior_message) = @_;

    return 0 unless $new_review && $prior_message && length $prior_message;

    # Normalize: strip markdown emphasis, drop the standard CLIO footer,
    # collapse whitespace, lowercase. This compares the actual content
    # rather than markdown noise.
    my $normalize = sub {
        my $s = shift || '';
        $s =~ s/[`*_]//g;
        $s =~ s/\s+/ /g;
        # Strip the standard CLIO footer that follows every review comment.
        $s =~ s/\s*this is an automated review\.\s*a human maintainer will provide final approval\.\s*//i;
        $s =~ s/\s*automated\s+review[\s\w.]*//i;
        $s = lc($s);
        $s =~ s/^\s+|\s+\z//g;
        return $s;
    };

    # Extract summary and key content from new review
    my $new_summary = $normalize->($new_review->{summary} || '');
    my $new_recommendation = $normalize->($new_review->{recommendation} || '');
    my $new_findings = '';
    if ($new_review->{file_comments} && ref($new_review->{file_comments}) eq 'ARRAY') {
        for my $fc (@{$new_review->{file_comments}}) {
            if ($fc->{findings} && ref($fc->{findings}) eq 'ARRAY') {
                for my $finding (@{$fc->{findings}}) {
                    $new_findings .= $normalize->($finding->{description} || '') . ' ';
                }
            }
        }
    }
    my $new_content = $new_summary . ' ' . $new_recommendation . ' ' . $new_findings;
    $new_content =~ s/\s+/ /g;
    $new_content =~ s/^\s+|\s+\z//g;
    
    return 0 unless length $new_content;

    # Extract summary from prior message
    my $prior_summary = $prior_message;
    if ($prior_message =~ /(?:^|\n)(?:\*\*)?Summary:?\*?\*?\s*(.{0,800})/s) {
        $prior_summary = $1;
    }
    $prior_summary = $normalize->($prior_summary);

    return 0 unless length $prior_summary;

    # Truncate to a comparable window and use a Jaccard-like token
    # similarity. If the first ~200 normalized chars of each share
    # >= 65% of their tokens, the new review is effectively a restatement
    # of the prior one and we skip posting to avoid emitting a duplicate
    # bot comment that doesn't add anything the user hasn't already seen.
    my $new_short = substr($new_content, 0, 200);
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

=head2 _log

Log a message with timestamp and level.

=cut

sub _log {
    my ($self, $level, $msg) = @_;
    
    return if $level eq 'DEBUG' && !$self->{debug};
    
    my $timestamp = strftime("%Y-%m-%d %H:%M:%S", localtime);
    print STDERR "[$timestamp][$level][PRMonitor] $msg\n";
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

=head2 _parse_iso8601

Parse an ISO 8601 timestamp to Unix epoch. Returns 0 on parse failure.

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

1;

__END__

=head1 AUTHOR

CLIO Development Team

=head1 LICENSE

GPL-3.0-only

=cut

1;

__END__

=head1 AUTHOR

CLIO Development Team

=head1 LICENSE

GPL-3.0-only

=cut
