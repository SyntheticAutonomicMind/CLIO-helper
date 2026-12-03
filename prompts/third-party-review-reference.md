# Third-Party Integration Review Reference

Use this checklist when an issue, PR, or discussion proposes adding or replacing a
third-party service, API, SDK, hosted dependency, data source, or vendor account.

The question is not "is this vendor good?" It is "what changes for the project's
users, and does the project already accept this risk elsewhere?"

---

## 1. Triggers

Run this review when the artifact:

- adds a network call to a host the project does not already call
- replaces a provider that is being shut down or deprecated
- introduces a paid or account-gated API
- adds an SDK, client library, or hosted service as a dependency
- changes how credentials for an external service are stored or supplied
- changes what user data is sent to a third party, or how much of it

If the change is purely internal (refactor, local library, build tooling), skip this
review and say so. Do not pad the output.

---

## 2. Establish the entity

Record what is verifiable, and mark what is not:

| Field | How to establish it |
|---|---|
| Legal name and form | Vendor site, terms of service, corporate registry |
| Ownership | Parent company, subsidiaries, investors if disclosed |
| Age | Domain registration (RDAP), source-host org creation, funding announcements, earliest release |
| Product maturity | General availability date, changelog depth, status page history |
| Jurisdiction | Terms of service, privacy policy, data processing location |

**Affiliation disclosure is a positive signal, not a trust verdict.** A contributor
who states "I work for this company" has been honest. That says nothing about the
company's terms, retention, or longevity. Review those separately.

**Age is context, not disqualification.** A two-month-old product is a supply-chain
risk for a five-year commitment and a non-issue for an opt-in integration. State the
age and let the maintainer weigh it.

Commonly missed sources: RDAP for domain registration, the source host's API for org
creation date, funding press coverage, and the vendor's own changelog.

**"Not verifiable" is a conclusion, not a stopping point.** Before you write it, you
must have tried each of these and be able to say which one failed:

1. RDAP for the domain (`https://rdap.org/domain/<domain>`, or the registry's own
   RDAP endpoint). This gives registration and expiry dates.
2. The source host's API for the organisation's creation date and its earliest
   repositories.
3. The jurisdiction's corporate registry, or a public company-data aggregator when
   the registry is closed.
4. Funding announcements and press coverage.
5. The vendor's changelog, status page history, and earliest release.

Write the attempt, not a shrug: "CA Secretary of State lookup returned 403; funding
date confirmed from press coverage instead." **"Not verifiable from here" with no
named source is a gap in the review, not a gap in the world.** A ten-month-old org
with no corporate record is a material finding. An org you did not look up is not a
finding at all.

**Date the product, not just the company.** Report the domain registration, the org
creation, and the current major version's release date separately. A four-year-old
company that shipped its production API three weeks ago is a three-week-old
dependency.

---

## 3. Read the actual terms

Do not summarize marketing copy. Read the binding documents and quote specifics:

- **What is logged**, per request, on the default plan. Queries, URLs, prompts, IP,
  user agent, account and key identifiers.
- **Retention.** A number, or the explicit absence of one. "No fixed period" is a
  finding, not a neutral detail.
- **Use rights.** Does the license over submitted content cover service operation
  only, or also model training, product improvement, marketing, and affiliates?
  Quote the scope. Compare it to the vendor being replaced, not to an ideal.
- **Retention or training exceptions.** Which plan or contract they require, whether
  they follow an API key or an organization, and whether an individual can enable
  them self-serve.
- **Subprocessors and data location.** Published list, or not.
- **Compliance artifacts.** SOC 2, ISO 27001, DPA availability. Note whether they are
  self-serve or enterprise-only.
- **Security contact.** `security.txt`, disclosure policy, response commitments.
- **Consumer suitability.** Many B2B services disclaim personal or household use.
  That matters for a desktop or consumer product even when it is irrelevant for a
  server deployment.

**The vendor's docs are not the only evidence, and they are not neutral.** Treat them
as claims. Cross-check the claims that change the decision.

**If you cannot fetch a document, say so.** Write "retention not verified - docs
returned 404" rather than inferring an answer. An unverified fact is a valid finding.
A guessed fact is a fabricated one. **Mark unverified facts as unverified.**

---

## 4. Capability parity

A replacement must be measured against the full contract it replaces, not the happy
path the proposer demonstrated.

1. Open the interface or protocol the existing implementation satisfies.
2. Enumerate every required method and option, including ones the current
   implementation already fakes or returns empty for.
3. Map each one to the proposed vendor. Mark: supported, approximated, or absent.
4. Check option semantics, not just option names. A safe-search level, a language
   filter, a date window, and a result limit each need a real mapping or an explicit
   gap.
5. State the gaps plainly. Do not describe a partial replacement as a replacement.
6. **Verify the alternatives are alive.** A proposal to replace a dying provider is
   worth nothing if the fallbacks are already dead. Check each provider the issue
   names as an existing alternative against the vendor's lifecycle announcement.
   Report the real current surface, not the one in the source tree. Code that still
   calls a retired endpoint is a finding in its own right, and it usually changes how
   urgent the proposal is.

Distinguish two kinds of gap. **Separate vendor gaps from project gaps.**

- **Vendor gap** - the vendor cannot do it. The maintainer decides whether to accept
  the loss, keep the old provider for that mode, or add a second vendor.
- **Project gap** - the project's own interface pretends every provider is
  interchangeable. That is the project's bug, not the vendor's. Fix it in the project
  rather than asking the vendor to change shape.

---

## 5. Credential model

Compare against **in-project precedent**, not against an external ideal.

**Protocol conformance is not the precedent boundary.** The question is not "which
classes implement this interface" but "how does this project store secrets for
comparable third-party services." A paid provider used from the UI, a settings pane,
or a tool path is precedent for a paid provider even when it lives outside the
abstraction you are extending.

Scoping the precedent query to the interface produces the wrong answer every time:
it finds only the legacy paths that happen to implement the interface, and it then
concludes that the legacy pattern is the standard. That is a structural answer to a
policy question.

Ask all three, in this order:

1. **What secrets does the project store for third-party services**, regardless of
   which interface consumes them?
2. **Which of those are opt-in, commercial, or carry a billing relationship?**
3. **What pattern do those use** - environment variable, OS keychain, config file,
   settings UI with a toggle, shipped key, keyless endpoint?

Then recommend the pattern used by the closest match on those axes: opt-in and
commercial first, then closest on interface. Name the precedent in `existing_bar`
and say explicitly whether the recommendation matches it or raises it.

If the project has two patterns, prefer the stronger one for a new integration that
is opt-in, commercial, or touches personal data, and say why. Write it as an
implementation choice for the maintainer, not a demand on the contributor.

Never recommend a shipped shared key, a maintainer-owned proxy, or a keyless endpoint
as a default path without an explicit warning about attribution and logging.

---

## 6. Consistency gate (mandatory)

Before writing any recommendation, ask:

> Does the project already hold its own dependencies to this standard?

- If **yes**, the finding is fair. State the precedent.
- If **no**, the finding is a request to raise the bar. Say that explicitly, mark it
  as a maintainer decision, and lower its severity. Do not present a new standard as
  a blocker.
- If the project's docs make a claim the new integration would narrow, flag the docs
  update. Do not manufacture a policy the project never had.

Examples of how this changes the shape:

- Demanding a DPA from a vendor when the project has no DPA with any existing vendor
  is inconsistent. Note it, do not block on it.
- Demanding a retention number when the existing vendor publishes one is consistent.
- Demanding keychain storage when the project already stores comparable secrets in a
  keychain is consistent, even when those secrets live outside the interface you are
  extending. Demanding it when every third-party secret in the project is an
  environment variable is a project-wide decision, not a condition on one
  contributor.

Write the consistency check into the output. The maintainer needs to see which
findings are "you are below our bar" and which are "we are considering raising it."

---

## 7. Output

For issue triage, return a `third_party_review` object:

```json
{
  "third_party_review": {
    "triggered": true,
    "entity": "Legal name, form, jurisdiction, ownership if known",
    "age": "Domain registered YYYY-MM, product GA YYYY-MM, org created YYYY-MM",
    "terms": {
      "logged": "What is logged per request on the default plan",
      "retention": "Number, or 'not stated' / 'not verified'",
      "content_use": "Scope of the license over submitted content",
      "exceptions": "Which plan or contract changes the above"
    },
    "capability_parity": [
      {"capability": "web search", "replaced_provider": "supported", "proposed": "supported"},
      {"capability": "images", "replaced_provider": "supported", "proposed": "absent"}
    ],
    "credential_model": "What the proposal uses, what the project already uses, recommendation",
    "existing_bar": "The project's current accepted risk, with the precedent named",
    "consistency": "which findings match the existing bar, which would raise it",
    "unverified": ["facts that could not be checked and why"],
    "verdict": "accept-opt-in | accept-with-conditions | maintainer-decision | decline",
    "blocking_issues": ["only issues that make the change unsafe or non-functional"]
  }
}
```

Keep `blocking_issues` small. A privacy preference is not a blocker for a personal
tool; an unauthenticated data path, a shipped key, or a silently enabled provider is.

For PR review, fold the same findings into `security_concerns` (blocking) and
`summary` (context), and prefix any consistency-dependent finding with
"maintainer decision:".

For discussion replies, lead with the answer, then the two or three facts that drive
it. Do not paste the full checklist into a community thread.

---

## 8. Response shape

**Lead with the decision.** The first line is the verdict and, if there is one, the
single question that would change it. A maintainer should be able to approve or
redirect after reading two sentences.

Then, in this order:

1. The facts that drive the verdict - three at most.
2. What you are **not** asking for, so the contributor is not chasing an enterprise
   checklist.
3. The implementation constraints, only if the proposal is accepted: opt-in,
   credentials, payload, disclosure.

When the proposal is not acceptable, replace step 3 with:

- the specific claim that failed and how you checked it
- the path that would make it acceptable

Never turn a disagreement about scope into a judgement about the contributor.

**Good:** "Verdict: accept, opt-in. One question changes the disclosure text: what is
the retention period? Everything else is our side."

**Bad:** a page of findings with the verdict at the bottom and no statement of what
the maintainer is being asked to decide.
