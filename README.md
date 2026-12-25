# Assay GitHub Action

[![GitHub Marketplace](https://img.shields.io/badge/Marketplace-Assay-blue?logo=github)](https://github.com/marketplace/actions/assay-ai-agent-security)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](https://opensource.org/licenses/MIT)

Reviews Assay evidence bundles in a pull request. The action verifies each
bundle, lints it, uploads SARIF to code scanning, and writes a job summary and a
reports artifact. Pin `@v3` for the current action.

By default, a PR fails only when bundle verification fails or Assay finds
error-level evidence findings.

Use it when a step in your workflow already produces Assay evidence bundles
([the review step alone](#already-producing-bundles-just-the-review-step)), or
when you want to run a command under `assay sandbox` and have the bundle of that
run reviewed ([from zero](#from-zero-to-evidence-in-ci)).

The action does not capture MCP tool calls. A sandbox bundle names the program
that the sandbox started, and nothing that the program did: no file operation, no
other program, no network egress and no MCP tool call. An MCP tool decision is in
a bundle only when a producer wrote it there. To fail a pull request on a denied
privileged tool call, use the
[privileged-action PR gate](https://github.com/Rul1an/assay/blob/main/examples/privileged-action-gate/pr-gate.example.yml)
in the Assay repository. It runs the enforcing proxy and uploads its deny
decisions as SARIF, without this action.

## From Scratch

Paste the workflow below for the default sandbox evidence path. With
`sandbox-command` set, the action runs the command under `assay sandbox` using
the CLI default profile (`mcp-server-minimal`), materializes the bundle at
`.assay/sandbox-command/evidence.tar.gz`, verifies and lints it, and writes the
GitHub review surfaces. No separate `policy.yaml` is required for this
quickstart; custom policy authoring is a later step outside this default path.

## From Zero To Evidence In CI

Use this when you want the whole path in one workflow: install Assay, run a
command under `assay sandbox` on the default profile, then review the produced
sandbox-command evidence in GitHub.

```yaml
name: assay-evidence

on:
  pull_request:
  push:
    branches: [main]

permissions:
  contents: read
  security-events: write
  pull-requests: write

jobs:
  evidence:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v6

      - name: Capture and review evidence
        uses: Rul1an/assay-action@v3
        with:
          sandbox-command: "true"
          baseline_key: ${{ github.event.repository.name }}
          write_baseline: ${{ github.ref == 'refs/heads/main' }}
          fail_on: error
```

The action installs the released Assay binary, runs the capture command, uploads
the named reports artifact, and fails the PR only after the review surfaces are
written.

Ordering: install -> run -> upload artifacts -> fail. Reviewers always have the
evidence, even on red.

`true` is a placeholder that does nothing, so this first run shows the review
surfaces and little else. Replace it with your own command.
`sandbox-command` needs a Linux runner.

The action starts `bash` to run your command, so `bash` is the only program that
the sandbox bundle names. What your command did is in the evidence only when the
command writes its own bundles, which the action finds under `.assay/evidence/`.

The action runs `assay sandbox` with `--dry-run`, not `--enforce`. The sandbox
policy is then not applied: nothing is blocked, and the run does not report what
the policy would have blocked. The sandbox command can still fail the job, when
it exits non-zero. The bundle the sandbox wrote is reviewed first, like any
other bundle: verified and linted against `fail_on`. Its findings are uploaded
to code scanning as SARIF, and its lint reports and its row in the evidence
index go into the reports artifact. The artifact holds those reports, not the
bundle: the bundle stays in the job's workspace, at
`.assay/sandbox-command/evidence.tar.gz`. The job then fails in the
`Sandbox verdict` step, which names the exit code, and the job summary says
that the sandbox command failed. `fail_on` is the only lint gate on the
sandbox bundle.

If the sandbox wrote no bundle, there is no sandbox evidence to review, and
the job fails whatever the sandbox exited with. Any other bundle the action
finds is still reviewed, as a discovered bundle. When it finds none, the job
summary says that the run reviewed nothing, which is not a clean result.
Before the sandbox runs, the action removes the copy of the sandbox bundle
that an earlier use left in the workspace, so a sandbox that wrote nothing
does not have an earlier bundle reviewed in its place.

A run that stops before its review completes has no SARIF upload and no
reports artifact. A bundle that fails verification stops the review, and the
job summary counts the bundles that failed. A discover step that fails before
it says what it found (an unrecognized `evidence_mode`, for one) stops the run
before the review, and the job summary says that the discovery did not finish.

In v3.5.0 and earlier, a failed sandbox command failed the job before the
review, so that run had a job summary but no SARIF upload and no reports
artifact, and the sandbox step also linted the bundle itself without reading
`fail_on`.

## Already Producing Bundles? Just The Review Step

Use this shorter form when your repo already creates `.assay/evidence/*.tar.gz`
in an earlier test step.

```yaml
- name: Verify evidence artifacts
  uses: Rul1an/assay-action@v3
  with:
    bundles: ".assay/evidence/*.tar.gz"
    fail_on: error
```

No bundle yet? The action exits cleanly with a job-summary hint instead of
inventing evidence.

## Job Summary Preview

```markdown
## Assay Evidence Report

**Status:** Passed ✅

What fails this PR: bundle verification failure or error-level findings.

| Metric | Value |
|--------|-------|
| Bundles processed | 3 |
| Verified | 3 |
| Errors | 0 |
| Warnings | 1 |
| Baseline delta | +0 new error findings, +1 new warning findings vs main baseline |
| Finding diff | +1 added, -0 removed, 2 unchanged vs main baseline |
| Reports artifact | `assay-reports-123456789` |

Review the SARIF upload in the **Security** tab or download `assay-reports-123456789`.
```

## Recommended Setup

Keep a main-branch baseline so PRs get a small new-finding signal instead of
only a run-level summary.

```yaml
with:
  baseline_key: ${{ github.event.repository.name }}
  write_baseline: ${{ github.ref == 'refs/heads/main' }}
```

When a baseline is available, the job summary includes the compact v2 signal,
such as `+2 new error findings vs main baseline`, plus a fuller finding diff:
`+2 added, -1 removed, 4 unchanged vs main baseline`. For PRs targeting
something other than `main`, the actual base branch is shown.

This is still intentionally small in v2: it trains the PR-review shape without
pretending to be the full planned capability diff mode.

Baseline fingerprints use severity, rule ID, and canonical location. Messages
stay advisory so wording-only changes do not create fake new-finding deltas.

## Example Finding

The review of a `sandbox-command` run gives this warning, also when the command
succeeds:

```text
[warn] cicd-starter@1.0.0:CICD-002 (global) Missing both start (assay.profile.started) and finish (assay.profile.finished) events
```

The rule asks for one event at the start of a run and one at the end.
`assay sandbox` writes neither, so the warning says nothing about your command.
With the default `fail_on: error` it does not fail the PR. To read what the rule
checks, run `assay evidence lint --explain cicd-starter@1.0.0:CICD-002`.

Non-MCP runs use the same review shape. An OpenAI function-calling test that
records tool calls as Assay evidence still ends in a bundle, lint findings,
SARIF, and the same reports artifact. Run that test in a normal workflow step
before the v3 review step above.

Why it matters: a green test job says the tests passed. The bundle says what its
producer recorded about the run. Assay does not claim the model is correct or
safe. It makes that record reviewable.

## What You Get

| Surface | Name / Location | Purpose |
| --- | --- | --- |
| Job summary | GitHub Actions run summary | Fast PR review surface |
| Reports artifact | `assay-reports-${{ github.run_id }}` | Downloadable evidence review pack |
| SARIF | `.assay-reports/lint.sarif` | GitHub code scanning upload: one run with the findings of every bundle |
| Pack SARIF | `.assay-reports/pack-code-scanning.sarif` | Code scanning upload of pack findings, when `pack` is set |
| JSON report | `.assay-reports/lint.json` | Aggregated lint findings |
| Baseline delta | `.assay-reports/baseline-diff.json` | Added/removed/unchanged finding signal vs baseline |
| Per-bundle SARIF | `.assay-reports/lint-<bundle>.sarif` | Bundle-scoped projection. `<bundle>` is the file name without `.tar.gz`, with characters outside letters, digits, `.`, `_` and `-` replaced by `_`; a second bundle with the same name gets `-2`, a third `-3` |

The reports artifact is intentionally named and visible. If a reviewer asks
"what did this run check?", download `assay-reports-${{ github.run_id }}`.
When bundles are found, the action uploads the reports artifact even when the
final Assay threshold fails, and when an upload to code scanning fails.

## Why Use The Action?

You can script `assay evidence verify`, `assay evidence lint`, SARIF upload, job
summary writing, artifact upload, and PR comments yourself. This action packages
that plumbing into one stable GitHub-native review step.

Use the CLI for evidence capture and local debugging. Use this action when you
want the same evidence boundary to show up consistently in PRs.

For audit and compliance review, Assay bundles are content-addressed and
verifiable review artifacts. They are useful evidence inputs for SOC 2,
ISO/IEC 42001, or EU AI Act review processes, without claiming that the action
makes you compliant.

v2 reviews the run. The planned diff mode will review what this PR changed about
the agent capability surface.

Assay's own repository tests this action shape in CI with repo-local evidence
bundles. Use it alongside eval tools such as Promptfoo or similar CI eval
tooling: they help score output quality; Assay preserves and reviews the tested
capability boundary.

## Experimental Capability Diff Preview

Assay's planned diff mode is not exposed through the action yet, but an
experimental script preview is available for people who want to inspect the
early shape on their own bundles.

This preview is intentionally **scripts only**:

- no `mode: diff` in `action.yml`
- no PR gate
- no production "versus main" baseline claim
- schema and CLI may change in any commit

Do not rely on the preview in production CI. Production capability diff remains
blocked by [ADR 0001](docs/adrs/0001-baseline-surface.md) and
[ADR 0002](docs/adrs/0002-scope-b-observation-gate.md).

```bash
bash scripts/diff_surface.sh main-run.tar.gz pr-run.tar.gz
```

Example output:

```markdown
# Agent capability diff

### Network endpoints
  + api.openai.com:443

### Tool calls
  + shell.exec

### Policy verdicts (deny)
  + filesystem-sensitive:/etc/hosts

Summary: +3 new, -0 removed across capability dimensions.
```

See [Experimental Capability Diff Preview](docs/experimental-capability-diff.md)
for usage, guardrails, and the feedback path.

## Inputs

| Input | Default | Description |
| --- | --- | --- |
| `bundles` | auto-discover | Glob pattern for evidence bundles |
| `sandbox-command` | empty | Linux-only command to run under `assay sandbox`; empty disables sandbox capture. When the command fails, its bundle is still reviewed and the job fails after the review |
| `fail_on` | `error` | Fail threshold: `error`, `warn` (or `warning`), `info`, `none`. The CLI validates the value. |
| `evidence_mode` | `optional` | `optional` or `required`. `required` fails when discovery finds no bundles. Empty, whitespace-only, and unrecognized values fail closed. The default is declared only on the Action input. |
| `sarif` | `true` | Upload SARIF to GitHub code scanning |
| `category` | auto-generated | Code scanning category. Pack findings use `<category>/pack` |
| `baseline_key` | empty | Baseline cache lookup key. Empty skips the baseline restore |
| `baseline_dir` | empty | Path to baseline bundles for diff. Declared, but no step reads it in this version |
| `write_baseline` | `false` | Save baseline on `main` after a successful run |
| `comment_diff` | `true` | Keep one PR comment with the counts of the latest completed review. The comment is created when a run has something to report: an error or warning finding, a failed `fail_on` gate (also at `info`; the comment names the gate), or a failed sandbox command that left a bundle. Once the pull request has the comment, a later run that completes its review updates it, also a run with nothing to report, so it does not keep showing an older run's result. Every job that uses the action shares that comment: a job with nothing to report leaves it alone when another job of the same run attempt has already written it. A review that stopped before it counted findings (a bundle that does not verify) creates and updates nothing, and neither does a run without any bundle. In v3.5.0 and earlier, a run that failed on `fail_on` posted no comment, and a run without error or warning findings left an existing comment as it was |
| `version` | `latest` | Assay CLI version to install |
| `pack` | empty | Compliance pack(s) to apply, comma-separated: `eu-ai-act-baseline`, `soc2-baseline`, or a path such as `./custom.yaml` |
| `attest` | `false` | Generate a SLSA-aligned artifact attestation for the evidence bundles. Needs `attestations: write` and `id-token: write`; runs only on a push to the default branch |
| `attest-key` | empty | Ed25519 private key (PKCS#8 PEM) that signs the bundle's manifest as an in-toto/DSSE attestation through `assay evidence attest`. Pass it as a secret; empty disables the step |
| `store` | empty | BYOS store URL for evidence push. The action accepts `s3://` only. It needs an OIDC trust relationship for the role and `id-token: write` in the workflow permissions |
| `store_provider` | `auto` | Cloud provider for OIDC authentication: `aws`, or `auto` to detect it from an `s3://` URL. GCP and Azure are not supported yet |
| `store_role` | empty | IAM role for OIDC authentication, for example `arn:aws:iam::ACCOUNT:role/ROLE` |
| `store_region` | `us-east-1` | AWS region |
| `badge_gist` | empty | Gist ID for a dynamic coverage badge; runs only on a push to the default branch |
| `badge_token` | empty | GitHub PAT with `gist` scope for the badge update, passed as a secret; used only when `badge_gist` is set |
| `upload_artifacts` | `false` | Deprecated. Use the `reports_dir` output instead |
| `azure_client_id`, `azure_tenant_id`, `azure_subscription_id` | empty | Unused. Azure Blob stores are not supported yet |

## Code scanning

With `sarif: true` the action uploads two analyses of the tool `assay-evidence-lint`:

| Analysis | Category | Holds |
| --- | --- | --- |
| Lint | `<category>` | The findings of every reviewed bundle, as one run |
| Pack | `<category>/pack` | The findings of the rules in `pack`, when `pack` is set. Uploaded also when the lint gate or the pack gate fails the job |

`<category>` is the `category` input, or `assay-<workflow>-<job>-<os>` when it is not set. The
category stays the same from run to run, so an alert closes when its finding is gone. In v3.4.0
and earlier the category the action set was not used: each run was filed under the bundle's run id and
the CLI version, and only the first bundle's findings were uploaded. Alerts filed under those old
categories do not close on their own; delete the old analyses, or dismiss the alerts, once.

The lint analysis is uploaded also when `fail_on` fails the job, and the pack step, the pack
analysis and the reports artifact follow such a job too. A job that fails on its sandbox command
uploads them as well: that failure is applied after the review. A job that fails before the review
completed (a bundle that does not verify) uploads nothing. When an upload to code scanning itself
fails, the job fails and the reports artifact is still uploaded; in v3.5.0 and earlier the artifact
was then skipped, unless the job had also failed on `fail_on` or in the pack step. If you remove `pack` later, the
pack analysis is no longer uploaded and its open alerts stay open; delete that analysis, or dismiss
the alerts.

Rules a pack did not run are not findings and do not appear in code scanning. See
`pack_rules_not_run` and the job summary.

## Outputs

| Output | Description |
| --- | --- |
| `verified` | `true` if all indexed bundles passed integrity verification. Completed discovery with zero bundles emits the literal `false`, not an empty string. |
| `evidence_state` | `absent`, `discovered`, `verified`, or `rejected`. Empty when discovery produced no determination — it never ran, or it failed before indexing completed. |
| `evidence_index_path` | Workspace-relative path to the bounded evidence index. Populated whenever discovery completes, including optional zero evidence. |
| `evidence_index_digest` | SHA-256 of the exact evidence-index bytes. Populated with the path whenever discovery completes. |
| `findings_error` | Count of error-level findings |
| `findings_warn` | Count of warning-level findings |
| `findings_info` | Count of info-level findings. Empty when the CLI report carries no info count |
| `pack_rules_not_run` | Count of pack rules the CLI reports it did not run. Empty when the CLI does not report them; a rule that was not run produced no findings and did not pass |
| `sarif_path` | Path to generated SARIF |
| `diff_summary` | One-line evidence summary |
| `reports_dir` | Path to the reports directory before upload |
| `baseline_found` | `true` if the current run was compared with a baseline report, `false` if the baseline or the current report was missing or unreadable. Empty when the comparison step did not run |
| `diff_new_findings` | Count of findings present in the current run but absent from the baseline |

### Evidence state compatibility

`verified` remains the legacy integrity flag. `evidence_state` names the same
integrity step without collapsing later lint or pack gates into it.

| Situation | `verified` | `evidence_state` |
| --- | --- | --- |
| Discovery ran and found no bundles | `false` | `absent` |
| Bundles found, integrity not yet established | `false` | `discovered` |
| Integrity passed; a later lint or pack gate may still fail the job | `true` | `verified` |
| Integrity rejected | `false` | `rejected` |
| Discovery did not complete | empty | empty |

`evidence_state=verified` means integrity verification completed. It is not a
policy, lint, or compliance result. When discovery did not run or failed before
indexing completed, these outputs stay empty; the action does not invent
`absent`.

A successful optional run with zero evidence writes a deterministic empty
index (`bundles=[]`, `complete=true`), `evidence_state=absent`, and
`verified=false`. A missing index means discovery did not complete. `complete`
is true when every indexed row is `verified` or `rejected`, or when the
completed index has no rows.

The index lists every discovered bundle and any sandbox-command bundle that
participated, each with a workspace-relative path and the SHA-256 of the exact
bytes later verified. The 101st bundle fails the job; the action does not
publish a truncated index as complete.

## Permissions

```yaml
permissions:
  contents: read
  security-events: write  # SARIF upload
  pull-requests: write    # Optional PR comment (see comment_diff)
```

If you disable SARIF and PR comments, `contents: read` is enough.

## Node 24 Readiness

This action is a composite shell action and does not ship its own Node runtime.
Its nested GitHub Actions dependencies are kept on Node 24-ready major lines
where available:

| Dependency | Version |
| --- | --- |
| `actions/cache` | `v5` |
| `actions/upload-artifact` | `v7` |
| `peter-evans/find-comment` | `v4` |
| `peter-evans/create-or-update-comment` | `v5` |
| `github/codeql-action/upload-sarif` | `v4` |

For self-hosted runners, keep the Actions runner current enough for Node 24
actions before upgrading pinned workflow dependencies.

## How Evidence Bundles Fit

This action reviews evidence bundles. The Assay CLI creates them with the
released sandbox producer:

```bash
mkdir -p .assay/sandbox .assay/evidence/nested && assay sandbox --dry-run --profile .assay/sandbox/profile.yaml --bundle .assay/evidence/nested/sandbox.tar.gz -- true
```

That writes a discoverable evidence bundle at `.assay/evidence/nested/sandbox.tar.gz`.
The bundle names the program that the sandbox started, here `true`. It does not
say what that program did, and it does not attest that a test suite passed.

Sandbox bundles from Assay 4.0.0 to 9.1.0 claim more than that: their
coding-agent evidence pack can say `observed` for `files` and `commands`,
although the sandbox recorded no file access and only the program it started. Do
not read an empty `files_changed` in them as "no file was changed". The Assay
repository says
[how to read them](https://github.com/Rul1an/assay/blob/main/docs/guides/coding-agent-governance.md).

For the artifact-first receipt path, see
[Evidence Receipts in Action](https://github.com/Rul1an/assay/blob/main/docs/notes/EVIDENCE-RECEIPTS-IN-ACTION.md),
which shows how selected eval outcomes, runtime decisions, and model inventory
become portable receipts and CI-reviewable artifacts.

## Advanced Usage

### Fail On Warnings

```yaml
- uses: Rul1an/assay-action@v3
  with:
    fail_on: warn
```

### Pin The Assay CLI Version

```yaml
- uses: Rul1an/assay-action@v3
  with:
    version: v9.0.0
```

### Skip SARIF Upload

```yaml
- uses: Rul1an/assay-action@v3
  with:
    sarif: false
```

## FAQ

**What fails a PR?**

By default, verification failures and error-level evidence findings fail the
job. Warnings are visible but do not fail unless `fail_on: warn`; info findings
only fail with `fail_on: info`.

**Will this spam PRs?**

No. The action looks for its own earlier comment and updates that one instead
of adding another. It creates the comment when a run has something to report:
an error or warning finding, a failed `fail_on` gate, or a failed sandbox
command that left a bundle. The job summary is always available on the run.

**Is this an eval runner?**

No. This action reviews evidence artifacts that Assay already produced.

**Is this only for MCP agents?**

No. The action only needs Assay evidence bundles and has no MCP-specific input.
If your test run can produce a bundle, the review step is the same.

## Use Cases

Task-shaped reference docs. Each answers a single search-intent question with the same five-step pattern: problem, one workflow, canonical artifact, boundary, what it does not prove.

- [MCP Tool Call Audit Trail in GitHub Actions](docs/use-cases/mcp-tool-call-audit-trail-in-github-actions.md)
- [Evidence Receipts from Promptfoo JSONL](docs/use-cases/evidence-receipts-from-promptfoo-jsonl.md)
- [OpenFeature EvaluationDetails to CI Review Artifact](docs/use-cases/openfeature-evaluationdetails-to-ci-review-artifact.md)

For lessons from building these, see [the engineering blog](docs/blog/README.md).

## Related

- [Assay CLI](https://github.com/Rul1an/assay) — the engine. Compiles policy and produces evidence bundles.
- [Assay Harness](https://github.com/Rul1an/Assay-Harness) — the recipe, gate, and report layer. Use it for multi-step baseline/candidate recipes and release-proof runs; this action is the single-step GitHub-native entry point for the same evidence bundles.
- [Evidence Receipts in Action](https://github.com/Rul1an/assay/blob/main/docs/notes/EVIDENCE-RECEIPTS-IN-ACTION.md)

## Version notes

### v3.0.0

This is the AI Agent Security action. On top of verify, lint, diff, compliance
packs, BYOS push, artifact attestation, and coverage badges, v3 adds two optional
inputs:

- `sandbox-command` — run a command under `assay sandbox --dry-run`, producing an
  evidence bundle that the action lints.
- `attest-key` — sign the bundle's manifest as an in-toto/DSSE attestation via
  `assay evidence attest`, exposed as the `attestation_envelope` output.

Both are off by default. Historical commit
`d4bd4bf47f34bbcbca2067c430d1c732c41bbb5b` had `mode`/`run` inputs; neither
current `@v2` nor current `@v3` carries them.

When `sandbox-command` is set, the action writes the sandbox bundle into the
workspace at `.assay/sandbox-command/evidence.tar.gz` and includes that file in
the same verify and lint path as discovered bundles. A verify failure or a lint
finding at `fail_on` can fail the job. Earlier v3 releases linted the sandbox
bundle from the runner temp directory only and did not put it on that path, so
the same command could finish green.

### v3.0.2 install hardening

The Action accepts explicit software release tags, including the published
historical aliases `v1`, `v2`, and `v2.1`. The `v2` software release published
Linux assets only, so the installer rejects that alias on macOS; use `v2.1` or a
newer release there. When `version: latest` is used, the Action requires
GitHub's latest release to be a stable `vMAJOR.MINOR.PATCH` software tag. The
downloaded checksum-bound binary must exit successfully and report the exact
version selected by that tag before the Action continues.

### Removed `mode` and `run` inputs

Historical context: commit
[`d4bd4bf47f34bbcbca2067c430d1c732c41bbb5b`](https://github.com/Rul1an/assay-action/commit/d4bd4bf47f34bbcbca2067c430d1c732c41bbb5b)
contained a capture example using `mode` and `run`. Neither current `@v2` nor
current `@v3` defines those inputs, so that syntax is history, not a workflow to
copy. Migrate by separating capture from the v3 review step or by using
`sandbox-command`.

## License

MIT. See [LICENSE](LICENSE).
