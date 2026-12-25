# MCP Tool Call Audit Trail in GitHub Actions

> **Scope.** The workflow below uses `sandbox-command`, which runs the test command under `assay sandbox`. The bundle of that run names the shell that ran the command, and nothing that the command did: no file operation, no other program, no network egress and no MCP tool call. Rows such as `assay.tool.decision` are in the evidence only when your run writes them into a bundle through a producer. To fail a pull request on a denied privileged tool call, use the [privileged-action PR gate](https://github.com/Rul1an/assay/blob/main/examples/privileged-action-gate/pr-gate.example.yml). The bundle excerpt on this page has not been re-verified against `@v3`.

*Last verified 2026-05-06 against `Rul1an/assay-action@v2` and `assay-cli` 3.9.1. Bundle excerpt below comes from `tests/fixtures/evidence/test-bundle.tar.gz` in the Assay repo.*

You run an agent that calls MCP tools (filesystem, shell, network, custom servers) under a CI test suite. You want a record in the PR of what that run did, reviewable by a human, downloadable and machine-readable.

This page shows the workflow that runs the test command under `assay sandbox` and reviews the bundle of that run together with the evidence bundles your run writes directly under `.assay/evidence/`. The `bundles` glob in the workflow does not descend into subdirectories. It also shows what the record looks like and what it does and does not prove. What the run did, tool decisions included, is part of the record only when your run writes it into a bundle.

## Who this is for

- You run pytest, vitest, or similar test suites against an agent in CI.
- The agent invokes MCP tools, function-calling APIs, or other tool-shaped resources.
- You need a PR-side artifact that says what the run did, as far as your run records it: which files it touched, which programs it ran, which network endpoints it contacted and which tools it called.

## What you get

- Content-addressed evidence bundles: the ones your run writes, with one event per tool or capability action that their producer recorded, and the sandbox bundle, which names the shell that ran the command.
- A GitHub job summary line indicating verification, finding count, and baseline delta.
- A SARIF projection in the Security tab.
- A downloadable `assay-reports-${{ github.run_id }}` artifact.

## What this does not claim

- The model is correct.
- The agent is safe.
- The policy is complete.
- The recorded list of tool calls is complete. It holds what a producer recorded during the test run.
- `assay sandbox` / `sandbox-command` captures the command's file operations, the programs it starts, its network egress or its MCP tool calls.

## One workflow

```yaml
name: agent-evidence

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

      - name: Run under sandbox and review agent tool-call evidence
        uses: Rul1an/assay-action@v3
        with:
          # Runs the command under `assay sandbox --dry-run` and lints the
          # resulting evidence bundle. On @v2 this was `mode: capture` + `run:`.
          sandbox-command: pytest tests/
          bundles: ".assay/evidence/*.tar.gz"
          baseline_key: ${{ github.event.repository.name }}
          write_baseline: ${{ github.ref == 'refs/heads/main' }}
          fail_on: error
```

The action installs the released Assay CLI binary, runs your test command under `assay sandbox --dry-run`, verifies the produced bundles, projects findings to SARIF, and uploads the named reports artifact before failing the PR if `fail_on` was triggered. With `--dry-run` the sandbox policy is not applied: nothing is blocked, and the run does not report what the policy would have blocked.

## Canonical artifact

A bundle is `.tar.gz` containing `manifest.json` and `events.ndjson`. Tool-call events appear as one line per recorded action, in CloudEvents 1.0 shape:

```json
{
  "id": "ci-test-run-001:1",
  "type": "assay.fs.access",
  "subject": "/tmp/test-file.txt",
  "source": "urn:assay:ci-test",
  "specversion": "1.0",
  "time": "2023-11-14T22:13:21Z",
  "datacontenttype": "application/json",
  "data": { "seq": 1, "subject": "/tmp/test-file.txt" },
  "assayrunid": "ci-test-run-001",
  "assayseq": 1,
  "assayproducer": "assay",
  "assayproducerversion": "2.10.1",
  "assaycontenthash": "sha256:ac0ace9f...",
  "assaypii": false,
  "assaysecrets": false
}
```

Capability event types that may appear in evidence bundles. The bundle of a `sandbox-command` run has none of them. Each appears only when another producer emits it:

| Event type | Subject means |
|---|---|
| `assay.fs.access` | filesystem path the agent touched |
| `assay.net.connect` | network endpoint the agent contacted (host:port) |
| `assay.process.exec` | process the agent invoked |
| `assay.tool.decision` | MCP tool invocation (`data.tool` is the tool name) |
| `assay.policy.evaluated` | policy decision (`data.rule`, `data.verdict`, `data.subject`) |

Run lifecycle is bracketed by `assay.profile.started` and `assay.profile.finished`.

## What the manifest proves

```json
{
  "schema_version": 1,
  "bundle_id": "sha256:8006a62a91ec8e75aceab62486650062fff5cac76a8986d3287fb774f836ab00",
  "run_id": "ci-test-run-001",
  "event_count": 5,
  "files": {
    "events.ndjson": {
      "bytes": 2473,
      "sha256": "sha256:cca207ec2ddf63c0c..."
    }
  },
  "producer": { "name": "assay", "version": "2.10.1" },
  "algorithms": {
    "canon": "jcs-rfc8785",
    "hash": "sha256",
    "root": "sha256(concat(content_hash + \"\\n\"))"
  }
}
```

The bundle is content-addressed: the `bundle_id` is a Merkle root over the canonical content hashes of every file. `assay evidence verify` confirms the bundle has not been tampered with since it was written.

## Boundary

A bundle like this one holds the tool and capability actions that its producer recorded during one test run, with a content-addressed digest of the events. It is auditable, portable, and verifiable.

It is **not** a proof that:

- the agent's outputs were correct
- the policy correctly anticipated all unsafe behaviors
- the test run exercised every code path the agent might take in production
- the absence of a tool call from this bundle means the agent did not make that call, or never will

The bundle shows what its producer recorded during this specific run. Compliance review and downstream gating use this artifact as evidence input, not as a certification.

## Verifying the bundle outside the action

```bash
assay evidence verify .assay/evidence/run-20260506.tar.gz
assay evidence lint --format json .assay/evidence/run-20260506.tar.gz
```

The same verify and lint commands the action runs are available locally. The bundle is portable: it can be inspected and re-verified anywhere `assay-cli` is installed.

## Related

- Action README and inputs reference: `Rul1an/assay-action`
- Evidence Receipts in Action: longer treatment of receipt and bundle shapes across producers
- ADR 0001: baseline-surface artifact contract for capability diff (planned `mode: diff`)
