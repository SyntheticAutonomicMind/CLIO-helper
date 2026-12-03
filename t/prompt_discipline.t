#!/usr/bin/perl
# SPDX-License-Identifier: GPL-3.0-only
#
# Verify the prompt-level guard rails for the confidently-wrong failure mode
# seen on fewtarius/llama-ai#11. These are content-level tests: if anyone
# edits the prompt and silently drops the anti-defensive framing or the
# three evidence rules, the test fails.

use strict;
use warnings;
use Test::More;

my $issue_triage = do { local $/; open my $fh, '<', 'prompts/issue-triage.md' or die "open issue-triage.md: $!"; <$fh> };
my $pr_review    = do { local $/; open my $fh, '<', 'prompts/pr-review.md'    or die "open pr-review.md: $!"; <$fh> };

# EVIDENCE DISCIPLINE must be short - just the three core rules plus the
# cross-repo note. If it balloons back to the ~80-line version, the
# structural test catches it.
ok($issue_triage =~ /^##\s+EVIDENCE DISCIPLINE\n\nThree rules govern what you can assert/m,
   'issue-triage.md EVIDENCE DISCIPLINE opens with the three-rules framing');

ok($issue_triage =~ /Commit SHAs must be fetched, not generated/,
   'issue-triage.md EVIDENCE DISCIPLINE rule 1: commit SHAs fetched not generated');

ok($issue_triage =~ /Function and file names must come from files you opened/,
   'issue-triage.md EVIDENCE DISCIPLINE rule 2: function/file names from opened files');

ok($issue_triage =~ /User's local state is never asserted/,
   'issue_triage.md EVIDENCE DISCIPLINE rule 3: user state never asserted');

ok($issue_triage =~ /recommend filing against the actual project/,
   'issue-triage.md EVIDENCE DISCIPLINE routes cross-repo bugs to the right project');

# The trimmed section should NOT contain the over-engineered scaffolding
# from the previous version. These assertions catch accidental regressions
# back to the long form.
ok($issue_triage !~ /Hard rule:\s*If you cite\s+`?root_cause\.files`/i,
   'issue-triage.md EVIDENCE DISCIPLINE does not have hard rules scaffolding');
ok($issue_triage !~ /### What counts as evidence/,
   'issue-triage.md EVIDENCE DISCIPLINE does not have expanded evidence categories');
ok($issue_triage !~ /Anti-fabrication examples/i,
   'issue-triage.md EVIDENCE DISCIPLINE does not have BAD/GOOD examples section');
ok($issue_triage !~ /When the bug is in another project/i,
   'issue-triage.md EVIDENCE DISCIPLINE does not have expanded cross-repo section');
ok($issue_triage !~ /"evidence_examined":\s*\[/,
   'issue-triage.md JSON schema does not include evidence_examined field');
ok($issue_triage !~ /Empty `evidence_examined`/i,
   'issue-triage.md does not have the empty-evidence-examined inconsistency rule');

# RE-ANALYSIS PROTOCOL must be anti-defensive. The core anti-defensive
# framing must be present.
ok($issue_triage =~ /Re-analysis is fresh analysis informed by new evidence, not defense/,
   'issue-triage.md RE-ANALYSIS PROTOCOL has anti-defensive framing');

ok($issue_triage =~ /Reversal is the default, not a failure/,
   'issue-triage.md RE-ANALYSIS PROTOCOL frames reversal as default');

ok($issue_triage =~ /Hard triggers for reversal/,
   'issue-triage.md RE-ANALYSIS PROTOCOL lists reversal triggers');

ok($issue_triage =~ /Specificity is not evidence/,
   'issue-triage.md RE-ANALYSIS PROTOCOL has specificity-is-not-evidence rule');

ok($issue_triage =~ /Confidence should decrease across re-analyses/,
   'issue-triage.md RE-ANALYSIS PROTOCOL has confidence-decreases-across-re-analyses rule');

ok($issue_triage =~ /Do not generate new specifics to defend/,
   'issue-triage.md RE-ANALYSIS PROTOCOL forbids generating new specifics to defend');

# The reversal triggers must include the actual user pushback patterns
# from the llama-ai#11 incident (user says they're up to date, fix didn't
# work, cited commit doesn't fix, explicit "you're wrong").
ok($issue_triage =~ /user says they.*re already on the version/is,
   'issue-triage.md reversal triggers include user-state contradiction');
ok($issue_triage =~ /suggested fix didn.t work/is,
   "issue-triage.md reversal triggers include fix-didn't-work");
ok($issue_triage =~ /cited commit or PR doesn't fix the issue/is,
   'issue-triage.md reversal triggers include commit-doesnt-fix-issue');
ok($issue_triage =~ /you're wrong/is,
   'issue-triage.md reversal triggers include explicit wrong claim');

# The core problem framing must reference the actual failure pattern.
ok($issue_triage =~ /fewtarius\/llama-ai#11/,
   'issue-triage.md RE-ANALYSIS PROTOCOL references the actual incident');

# PR review EVIDENCE DISCIPLINE should mirror the trimmed approach.
ok($pr_review =~ /^##\s+EVIDENCE DISCIPLINE\n\nThree rules govern what you can assert/m,
   'pr-review.md EVIDENCE DISCIPLINE opens with the three-rules framing');

ok($pr_review =~ /File paths and line numbers in findings must be verifiable/,
   'pr-review.md EVIDENCE DISCIPLINE rule 1: verifiable file:line citations');

ok($pr_review =~ /Do not invent cross-references/,
   'pr-review.md EVIDENCE DISCIPLINE rule 2: no invented cross-references');

ok($pr_review =~ /Do not assert user state/,
   'pr-review.md EVIDENCE DISCIPLINE rule 3: no user state assertions');

# PR review should NOT have the BAD/GOOD anti-fabrication example.
ok($pr_review !~ /Anti-fabrication example/i,
   'pr-review.md EVIDENCE DISCIPLINE does not have BAD/GOOD examples section');

# The IssueMonitor comment path must NOT have the evidence_examined ledger
# or warning blockquote. Read the file and check.
my $monitor = do { local $/; open my $fh, '<', 'lib/CLIO/Daemon/IssueMonitor.pm' or die "open IssueMonitor.pm: $!"; <$fh> };
ok($monitor !~ /evidence_examined/,
   'IssueMonitor.pm does not reference evidence_examined field');
ok($monitor !~ /Evidence ledger is empty/,
   'IssueMonitor.pm does not have empty-ledger warning blockquote');

# Third-party integration review. These lock in the provenance and
# data-handling analysis so the prompts cannot drift back to technical-only
# triage of vendor proposals.
my $tp_ref = do {
    open my $fh, '<', 'prompts/third-party-review-reference.md'
        or die "open third-party-review-reference.md: $!";
    local $/; <$fh>
};

ok($tp_ref =~ /Does the project already hold its own dependencies to this standard/,
   'third-party reference has the consistency gate question');

ok($tp_ref =~ /not a blocker/i,
   'third-party reference distinguishes new standards from blockers');

ok($tp_ref =~ /Mark unverified facts as unverified/,
   'third-party reference requires unverified facts to be marked');

ok($tp_ref =~ /Separate vendor gaps from project gaps/,
   'third-party reference separates vendor gaps from project gaps');

ok($tp_ref =~ /Affiliation disclosure is a positive signal, not a trust verdict/,
   'third-party reference does not treat affiliation as a trust verdict');

# Credential precedent: the failure mode was scoping the precedent query to the
# interface, which found only legacy paths and declared them the standard.
ok($tp_ref =~ /Protocol conformance is not the precedent boundary/,
   'third-party reference rejects interface-scoped credential precedent');
ok($tp_ref =~ /regardless of\s+which interface consumes them/is,
   'third-party reference asks about all third-party secrets, not just this interface');

# Entity research: "not verifiable" must follow a named attempt.
ok($tp_ref =~ /"Not verifiable" is a conclusion, not a stopping point/,
   'third-party reference requires a named attempt before "not verifiable"');
ok($tp_ref =~ /RDAP for the domain/,
   'third-party reference names RDAP as an entity source');
ok($tp_ref =~ /gap in the review, not a gap in the world/,
   'third-party reference treats an unlooked-up entity as a review gap');

# Alternatives must be checked for lifecycle status.
ok($tp_ref =~ /Verify the alternatives are alive/,
   'third-party reference requires checking that fallbacks still exist');

# Output must lead with the decision.
ok($tp_ref =~ /Lead with the decision/,
   'third-party reference requires a decision-first response');

ok($issue_triage =~ /^##\s+THIRD-PARTY INTEGRATION REVIEW/m,
   'issue-triage.md has THIRD-PARTY INTEGRATION REVIEW section');
ok($issue_triage =~ /third-party-review-reference\.md/,
   'issue-triage.md points at the third-party reference');
ok($issue_triage =~ /"third_party_review":\s*\{/,
   'issue-triage.md JSON schema includes third_party_review');

ok($pr_review =~ /^##\s+THIRD-PARTY INTEGRATION REVIEW/m,
   'pr-review.md has THIRD-PARTY INTEGRATION REVIEW section');
ok($pr_review =~ /third-party-review-reference\.md/,
   'pr-review.md points at the third-party reference');
ok($pr_review =~ /"third_party_review":\s*\{/,
   'pr-review.md JSON schema includes third_party_review');

my $discussion = do {
    open my $fh, '<', 'prompts/analyzer-default.md'
        or die "open analyzer-default.md: $!";
    local $/; <$fh>
};
ok($discussion =~ /third-party-review-reference\.md/,
   'analyzer-default.md points at the third-party reference');

my $pr_monitor = do {
    open my $fh, '<', 'lib/CLIO/Daemon/PRMonitor.pm'
        or die "open PRMonitor.pm: $!";
    local $/; <$fh>
};
ok($monitor =~ /third_party_review/,
   'IssueMonitor.pm renders third_party_review');
ok($pr_monitor =~ /third_party_review/,
   'PRMonitor.pm renders third_party_review');

# Regression: an unconditional "Capability parity" header rendered an empty
# section in production when the model emitted rows without a `capability` key.
# The header must be guarded by a non-empty row list.
ok($monitor =~ /if \(\@cap_lines\) \{\s*\n\s*\$comment \.= "\*\*Capability parity:/,
   'IssueMonitor.pm guards the capability parity header behind non-empty rows');
ok($pr_monitor =~ /if \(\@cap_lines\) \{\s*\n\s*\$comment \.= "\*\*Capability parity:/,
   'PRMonitor.pm guards the capability parity header behind non-empty rows');

# Same failure class for the data terms header.
ok($monitor =~ /if \(\@term_lines\) \{/,
   'IssueMonitor.pm guards the data terms header behind non-empty rows');
ok($pr_monitor =~ /if \(\@term_lines\) \{/,
   'PRMonitor.pm guards the data terms header behind non-empty rows');

# Verdict and blockers must render before the context fields so a maintainer
# can act from the top of the block.
ok($monitor =~ /\*\*Verdict:\*\*[^\n]*\n\n\s*if \(\$tp->\{blocking_issues\}/,
   'IssueMonitor.pm renders blocking issues immediately after the verdict');

done_testing();
