#!/usr/bin/env bash
set -euo pipefail

# On a red run the reviewer still has the evidence.
#
# Two ways a run goes red are covered here, as journeys through the whole action:
#
#   1. The sandbox command fails (it exits non-zero, `assay sandbox --dry-run` exits 4, or it writes
#      no bundle). The bundle, when there is one, is still discovered, verified and linted, SARIF and
#      the reports artifact are still produced, and the job still ends red with the sandbox failure
#      as the stated reason. A sandbox that wrote no bundle is never a clean result.
#   2. The review step fails on `fail_on`. The pull request still gets its comment.
#
# The other contracts run one step's script at a time with a hand-written environment, so they
# cannot see a step that was skipped. A journey is run by scripts/composite_action_sim.rb, which
# reads action.yml as a document and decides, as a runner does, which steps run. Nothing here
# matches the text of action.yml.
#
# The expected values that depend on the CLI are read from the CLI: the exit code of its sandbox
# for the same command, and its own lint summary for the bundle the action reviewed.
#
# Usage:
#   bash scripts/test_red_run_evidence_contract.sh
#       Every journey with a stand-in CLI, then the mutations of action.yml, each of which must
#       turn a named journey red. Needs no Assay CLI.
#   ASSAY_BIN_DIR=<dir holding a released `assay`> bash scripts/test_red_run_evidence_contract.sh
#       Every journey with that CLI. The sandbox journeys then run the real `assay sandbox`.

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ACTION="$REPO_ROOT/action.yml"
SIM="$REPO_ROOT/scripts/composite_action_sim.rb"
FIXTURES="$REPO_ROOT/scripts/fixtures/cli-verdict"
failed=0

fail() {
  echo "FAIL: $*" >&2
  failed=$((failed + 1))
}

pass() {
  echo "PASS: $*"
}

check() { # <label> <command...>: pass when the command succeeds
  local label=$1
  shift
  if "$@"; then pass "$label"; else fail "$label"; fi
}

for tool in jq ruby python3; do
  command -v "$tool" >/dev/null || { echo "FAIL: $tool is required" >&2; exit 2; }
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/home" "$WORK/mutants"

# ---------------------------------------------------------------------------------------------------------------
# The CLI under test, and three variants of it
# ---------------------------------------------------------------------------------------------------------------

# A stand-in for the Assay CLI. A bundle is a text file with one finding per line, "<level> <rule id>", level
# error, warning or info. A file that starts with "not a bundle" does not verify. `sandbox` runs the command,
# writes a bundle with one warning and one info finding, and exits with the command's exit code.
write_stand_in() { # <dir>
  mkdir -p "$1"
  cat > "$1/assay" <<'SH'
#!/usr/bin/env bash
set -uo pipefail
unsupported() { echo "stand-in assay: unsupported: $*" >&2; exit 64; }
count() { grep -c "^$1 " "$2" || true; }
case "${1:-}" in
  --version) echo "assay 0.0.1"; exit 0 ;;
  sandbox)
    shift
    profile=""; bundle=""
    while [ $# -gt 0 ]; do
      case "$1" in
        --profile) profile=$2; shift 2 ;;
        --bundle) bundle=$2; shift 2 ;;
        --dry-run) shift ;;
        --) shift; break ;;
        *) unsupported "sandbox $1" ;;
      esac
    done
    "$@" < /dev/null
    code=$?
    : > "$profile"
    printf 'warning STANDIN-W1\ninfo STANDIN-I1\n' > "$bundle"
    exit "$code"
    ;;
  evidence)
    case "${2:-}" in
      verify)
        [ -f "${3:-}" ] || exit 1
        if head -n1 "$3" | grep -q '^not a bundle'; then exit 1; fi
        exit 0
        ;;
      stats) echo '{}'; exit 0 ;;
      lint)
        shift 2
        format=text; fail_on=error; bundle=""
        while [ $# -gt 0 ]; do
          case "$1" in
            --format) format=$2; shift 2 ;;
            --fail-on) fail_on=$2; shift 2 ;;
            -*) unsupported "evidence lint $1" ;;
            *) bundle=$1; shift ;;
          esac
        done
        [ -f "$bundle" ] || { echo "stand-in assay: no bundle at $bundle" >&2; exit 2; }
        if head -n1 "$bundle" | grep -q '^not a bundle'; then echo "stand-in assay: not a bundle" >&2; exit 2; fi
        errors=$(count error "$bundle"); warnings=$(count warning "$bundle"); infos=$(count info "$bundle")
        case "$fail_on" in
          error) hits=$errors ;;
          warn|warning) hits=$((errors + warnings)) ;;
          info) hits=$((errors + warnings + infos)) ;;
          none) hits=0 ;;
          *) echo "stand-in assay: invalid --fail-on $fail_on" >&2; exit 2 ;;
        esac
        case "$format" in
          json)
            findings=$(awk '$1 == "error" || $1 == "warning" || $1 == "info" {
              printf "%s{\"rule_id\":\"%s\",\"severity\":\"%s\"}", sep, $2, $1; sep = "," }' "$bundle")
            printf '{"findings":[%s],"summary":{"errors":%s,"warnings":%s,"infos":%s}}\n' \
              "$findings" "$errors" "$warnings" "$infos"
            ;;
          sarif)
            rules=$(awk '($1 == "error" || $1 == "warning" || $1 == "info") && !seen[$2]++ {
              printf "%s{\"id\":\"%s\"}", sep, $2; sep = "," }' "$bundle")
            results=$(awk '$1 == "error" || $1 == "warning" || $1 == "info" {
              printf "%s{\"ruleId\":\"%s\",\"level\":\"%s\",\"message\":{\"text\":\"stand-in finding\"},\"partialFingerprints\":{\"assayLintFingerprint/v1\":\"%s-%d\"}}", sep, $2, ($1 == "info" ? "note" : $1), $2, NR
              sep = "," }' "$bundle")
            printf '{"version":"2.1.0","runs":[{"tool":{"driver":{"name":"assay-evidence-lint","rules":[%s]}},"results":[%s]}]}\n' \
              "$rules" "$results"
            ;;
          text) echo "Summary: $errors errors, $warnings warnings, $infos info" ;;
          *) unsupported "evidence lint --format $format" ;;
        esac
        [ "$hits" -gt 0 ] && exit 1
        exit 0
        ;;
      *) unsupported "evidence ${2:-}" ;;
    esac
    ;;
  *) unsupported "$*" ;;
esac
SH
  chmod +x "$1/assay"
}

if [[ -n "${ASSAY_BIN_DIR:-}" ]]; then
  if [[ ! -x "$ASSAY_BIN_DIR/assay" ]]; then
    echo "FAIL: ASSAY_BIN_DIR is set and holds no assay binary" >&2
    exit 2
  fi
  CLI_DIR="$(cd "$ASSAY_BIN_DIR" && pwd)"
  CLI_KIND=released
else
  write_stand_in "$WORK/stand-in"
  CLI_DIR="$WORK/stand-in"
  CLI_KIND=stand-in
fi

cli() {
  env -i HOME="$WORK/home" PATH="$CLI_DIR:/usr/bin:/bin" "$CLI_DIR/assay" "$@"
}

CLI_VERSION="$(cli --version | awk '{print $2}')"
echo "CLI under test ($CLI_KIND): assay $CLI_VERSION"

# The CLI under test with one thing changed. Everything else, the version included, passes through.
cli_variant() { # <name> <bash lines run before the pass-through; $REAL is the CLI under test>
  mkdir -p "$WORK/cli-$1"
  {
    echo '#!/usr/bin/env bash'
    echo "REAL=\"$CLI_DIR/assay\""
    printf '%s\n' "$2"
    # shellcheck disable=SC2016 # Written into the variant, where it expands.
    echo 'exec "$REAL" "$@"'
  } > "$WORK/cli-$1/assay"
  chmod +x "$WORK/cli-$1/assay"
}
# shellcheck disable=SC2016 # The variants are scripts; their variables expand when they run.
{
  # Exit 4: what `assay sandbox --dry-run` returns for a logged action outside the sandbox policy. The bundle is
  # written first, as the CLI does.
  cli_variant exit4 'if [ "${1:-}" = "sandbox" ]; then "$REAL" "$@"; exit 4; fi'
  # The CLI's refusal paths: nothing is executed and no artifact is written.
  cli_variant no-bundle 'if [ "${1:-}" = "sandbox" ]; then echo "NOTE: --bundle not written: nothing was executed" >&2; exit 2; fi'
  # The same without a failing exit code: a bundle that is missing although the sandbox said it passed.
  cli_variant no-bundle-exit0 'if [ "${1:-}" = "sandbox" ]; then exit 0; fi'
  # A lint call that does not say which threshold applies gates on the CLI default. Here that default fires.
  cli_variant default-gate 'if [ "${1:-} ${2:-}" = "evidence lint" ] && [[ " $* " != *" --fail-on "* ]]; then
  echo "error-level finding at the default threshold" >&2; exit 1; fi'
}

# The sandbox ran, and what it left at the bundle path is replaced: by a bundle without findings, or by a file that
# is not a bundle. The exit code stays the command's.
# shellcheck disable=SC2016 # Script text for the variants.
{
  case "$CLI_KIND" in
    released) CLEAN_BUNDLE="cp \"$FIXTURES/clean.tar.gz\" \"\$bundle\"" ;;
    *) CLEAN_BUNDLE=': > "$bundle"' ;;
  esac
  NOT_A_BUNDLE='echo "not a bundle" > "$bundle"'
  REPLACE_BUNDLE='if [ "${1:-}" = "sandbox" ]; then
  "$REAL" "$@"; code=$?
  bundle=""; previous=""
  for argument in "$@"; do [ "$previous" = "--bundle" ] && bundle=$argument; previous=$argument; done
  WRITE_BUNDLE
  exit "$code"
fi'
}
cli_variant clean-bundle "${REPLACE_BUNDLE/WRITE_BUNDLE/$CLEAN_BUNDLE}"
cli_variant unverifiable-bundle "${REPLACE_BUNDLE/WRITE_BUNDLE/$NOT_A_BUNDLE}"

put_bundle() { # <warning|clean|unverifiable> <destination>
  mkdir -p "$(dirname "$2")"
  case "$CLI_KIND:$1" in
    *:unverifiable) printf 'not a bundle\n' > "$2" ;;
    released:warning) cp "$FIXTURES/warning.tar.gz" "$2" ;;
    released:clean) cp "$FIXTURES/clean.tar.gz" "$2" ;;
    stand-in:warning) printf 'warning STANDIN-W1\n' > "$2" ;;
    stand-in:clean) : > "$2" ;;
    *) echo "FAIL: no bundle of kind $1" >&2; exit 2 ;;
  esac
}

# The oracle for finding counts: the CLI's own summary, as "<errors> <warnings>".
lint_counts() { # <bundle>
  cli evidence lint --format json --fail-on none "$1" 2>/dev/null | jq -er '"\(.summary.errors) \(.summary.warnings)"'
}

# The oracle for the sandbox: what the CLI variant does with the command, as "<exit code> <bundle written: yes|no>".
sandbox_oracle() { # <cli dir> <command>
  local dir code=0
  dir="$(mktemp -d "$WORK/oracle.XXXXXX")"
  (cd "$dir" && env -i HOME="$WORK/home" PATH="$1:/usr/bin:/bin" "$1/assay" sandbox --profile "$dir/profile.yaml" \
    --bundle "$dir/bundle.tar.gz" --dry-run -- bash -lc "$2") > "$dir/log" 2>&1 < /dev/null || code=$?
  if [[ -f "$dir/bundle.tar.gz" ]]; then echo "$code yes"; else echo "$code no"; fi
}

# ---------------------------------------------------------------------------------------------------------------
# Running a journey and reading its report
# ---------------------------------------------------------------------------------------------------------------

RUN=canonical
PULL_REQUEST='{"event_name":"pull_request","event":{"pull_request":{"number":7,"head":{"repo":{"full_name":"example/consumer"}}}}}'
PUSH_TO_MAIN='{"event_name":"push","ref":"refs/heads/main"}'

new_journey() { # <name>: a fresh workspace; sets JOURNEY and J
  JOURNEY=$1
  J="$WORK/$RUN/$1"
  mkdir -p "$J/ws" "$J/tmp" "$J/home"
}

# Runs the action document on the journey's workspace. Sets R to the report. Returns 1 when there is no report.
simulate() { # <cli dir> <inputs as JSON> [github context as JSON]
  jq -n --arg ws "$J/ws" --arg tmp "$J/tmp" --arg home "$J/home" --arg action_dir "$REPO_ROOT" --arg cli "$1" \
    --arg version "v$CLI_VERSION" --argjson inputs "$2" --argjson github "${3:-"{}"}" '{
      workspace: $ws, temp: $tmp, home: $home, action_dir: $action_dir,
      path: [$cli, "/usr/bin", "/bin", "/usr/local/bin", "/opt/homebrew/bin"],
      inputs: ({version: $version, sarif: "true", comment_diff: "true"} + $inputs),
      github: $github
    }' > "$J/scenario.json"
  R="$J/out/report.json"
  if ! ruby "$SIM" "$ACTION" "$J/scenario.json" "$J/out" > "$J/sim.log" 2>&1 || [[ ! -f "$R" ]]; then
    fail "$JOURNEY: the journey could not be run: $(tr '\n' ' ' < "$J/sim.log")"
    return 1
  fi
  # The CLI on PATH is the version the journey asks for, so nothing is downloaded.
  if [[ "$(step_field "Install Assay CLI" .ran)" != "false" ]]; then
    fail "$JOURNEY: the journey would install a CLI"
    return 1
  fi
}

# One field of one step, found by id or by name. A step the action does not have is reported as such and is
# never read as "did not run".
step_field() { # <step> <jq path>
  jq -r --arg step "$1" "[.steps[] | select(.id == \$step or .name == \$step)]
    | if length == 1 then (.[0] | $2 | tostring) else \"<no such step>\" end" "$R"
}

expect_run() { # <step>...
  local step
  for step in "$@"; do
    check "$JOURNEY: the step '$step' runs" test "$(step_field "$step" .ran)" = "true"
  done
}

expect_no_run() { # <step>...
  local step
  for step in "$@"; do
    check "$JOURNEY: the step '$step' does not run" test "$(step_field "$step" .ran)" = "false"
  done
}

expect_outcome() { # <step> <success|failure>
  check "$JOURNEY: the step '$1' ends in $2" test "$(step_field "$1" .outcome)" = "$2"
}

expect_action() { # <success|failure>
  check "$JOURNEY: the action ends in $1" test "$(jq -r .outcome "$R")" = "$1"
}

expect_output() { # <action output> <value>
  check "$JOURNEY: the output $1 is '$2'" test "$(jq -r --arg name "$1" '.outputs[$name] // "<no such output>"' "$R")" = "$2"
}

summary_says() {
  grep -Fq -- "$1" "$J/out/summary.md"
}

log_says() { # <step> <text>
  local log
  log="$(step_field "$1" .log)"
  [[ -f "$log" ]] && grep -Fq -- "$2" "$log"
}

index_rows() { # the evidence index as "<path> <source> <integrity>" lines
  jq -r '.bundles[] | "\(.path) \(.source) \(.integrity)"' "$J/ws/.assay-reports/evidence-index.json" 2>/dev/null
}

# The review surfaces of a run that found a bundle: SARIF for code scanning, and the reports artifact.
expect_review_surfaces() {
  expect_run discover process finalize-evidence sarif-category upload-sarif "Write Job Summary" "Upload reports artifact"
  local sarif
  sarif="$(step_field upload-sarif .with.sarif_file)"
  check "$JOURNEY: the SARIF file that is uploaded exists and is one run" test "$(jq '.runs | length' "$sarif" 2>/dev/null)" = "1"
  check "$JOURNEY: the reports artifact holds the SARIF report and the evidence index" test \
    "$(step_field "Upload reports artifact" '[.files[]? | select(. == "lint.sarif" or . == "evidence-index.json")] | length')" = "2"
}

# The counts the action publishes are the CLI's own for the one bundle it reviewed.
expect_counts_of() { # <bundle the action reviewed>
  local counts
  if ! counts="$(lint_counts "$1")"; then
    fail "$JOURNEY: the CLI gives no summary for the bundle the action reviewed (${1#"$J/ws/"})"
    return 0
  fi
  expect_output findings_error "${counts% *}"
  expect_output findings_warn "${counts#* }"
}

# ---------------------------------------------------------------------------------------------------------------
# The reader's own rules
# ---------------------------------------------------------------------------------------------------------------

# The journeys are only as good as the reading of `if:`. These are the rules the two defects turned on.
reader_check() { # <label> <status of the action so far> <ruby expression that must hold>
  if ruby -r "$SIM" -e '
    scope = {
      "contexts" => { "inputs" => { "a" => "" }, "github" => {}, "runner" => {},
                      "steps" => { "s" => { "outputs" => { "zero" => "0", "flag" => "True" }, "outcome" => "failure" } } },
      "status" => ARGV[0], "inputs" => ["a"], "step_ids" => ["s"]
    }
    cond = ->(text) { Expression.condition(text, scope) }
    refused = ->(text) { begin; cond.(text); false; rescue Unmodelled; true; end }
    exit(eval(ARGV[1]) ? 0 : 1)' "$2" "$3" 2>/dev/null; then
    pass "reader: $1"
  else
    fail "reader: $1"
  fi
}
reader_check "a condition without a status function does not run after a failure" failure \
  '!cond.("inputs.a == \x27\x27")'
reader_check "the same condition runs when nothing failed (control)" success \
  'cond.("inputs.a == \x27\x27")'
reader_check "a status function anywhere in a condition replaces the implicit success()" failure \
  'cond.("inputs.a == \x27\x27 && (success() || steps.s.outcome == \x27failure\x27)")'
reader_check "always() runs after a failure" failure \
  'cond.("always() && inputs.a == \x27\x27")'
reader_check "an output that was never written equals '0' and '', because null compares as 0" success \
  '!cond.("steps.s.outputs.missing != \x270\x27") && cond.("steps.s.outputs.missing == \x27\x27")'
reader_check "an output that was written is compared as text, without regard to case" success \
  'cond.("steps.s.outputs.flag == \x27true\x27") && !cond.("steps.s.outputs.zero != \x270\x27")'
reader_check "format() fills its placeholders" success \
  'cond.("format(\x27refs/heads/{0}\x27, \x27main\x27) == \x27refs/heads/main\x27")'
reader_check "if: false never runs" success '!cond.(false)'
reader_check "a function it does not model stops the reader" success 'refused.("hashFiles(\x27x\x27) == \x27\x27")'
reader_check "an input the action does not declare stops the reader" success 'refused.("inputs.typo == \x27\x27")'
reader_check "a step id the action does not have stops the reader" success 'refused.("steps.typo.outcome == \x27failure\x27")'

# ---------------------------------------------------------------------------------------------------------------
# 1. The sandbox command fails
# ---------------------------------------------------------------------------------------------------------------

SANDBOX_BUNDLE_IN_WORKSPACE=".assay/sandbox-command/evidence.tar.gz"

# The sandbox command exits non-zero. The CLI still writes the bundle; the action reviews it and then fails.
journey_sandbox_command_fails() {
  new_journey sandbox-command-fails
  local oracle code
  oracle="$(sandbox_oracle "$CLI_DIR" "exit 3")"
  code=${oracle% *}
  if [[ "$code" == "0" || "$oracle" != *" yes" ]]; then
    fail "$JOURNEY: the CLI under test gives '$oracle' for a failing command, so nothing below discriminates"
    return 0
  fi
  pass "$JOURNEY: the CLI exits $code for the failing command and still writes the bundle (control)"
  simulate "$CLI_DIR" '{"sandbox-command": "exit 3", "fail_on": "error"}' "$PULL_REQUEST" || return 0

  expect_run sandbox-governance
  expect_review_surfaces
  check "$JOURNEY: the evidence index holds the sandbox bundle, verified" test \
    "$(index_rows)" = "$SANDBOX_BUNDLE_IN_WORKSPACE sandbox_command verified"
  expect_output evidence_state verified
  expect_output verified true
  expect_counts_of "$J/ws/$SANDBOX_BUNDLE_IN_WORKSPACE"

  expect_run sandbox-verdict
  expect_outcome sandbox-verdict failure
  check "$JOURNEY: the failing step names the sandbox failure and the CLI's exit code as the reason" \
    log_says sandbox-verdict "::error title=Sandbox command failed::assay sandbox exited $code."
  expect_action failure

  check "$JOURNEY: the job summary says the sandbox command failed" summary_says "**Sandbox command failed:**"
  check "$JOURNEY: the job summary says Failed" summary_says "**Status:** Failed"
  if summary_says "Passed"; then fail "$JOURNEY: the job summary says Passed"; else pass "$JOURNEY: the job summary never says Passed"; fi

  # The pull request comment, when the bundle has findings to report, says why the run is red.
  local counts
  counts="$(lint_counts "$J/ws/$SANDBOX_BUNDLE_IN_WORKSPACE" || true)"
  if [[ "$counts" =~ ^[0-9]+\ [0-9]+$ && "$counts" != "0 0" ]]; then
    expect_run "Post or update PR comment"
    check "$JOURNEY: the pull request comment names the sandbox failure" grep -Fq "Sandbox command failed" \
      <<<"$(step_field "Post or update PR comment" .with.body)"
  else
    fail "$JOURNEY: the sandbox bundle has no error or warning with this CLI, so the comment is not exercised"
  fi

  # Nothing that follows a passed run follows this one.
  expect_no_run coverage
}

# Control: the same journey with a command that passes.
journey_sandbox_command_passes() {
  new_journey sandbox-command-passes
  check "$JOURNEY: the CLI exits 0 for the passing command and writes the bundle (control)" test \
    "$(sandbox_oracle "$CLI_DIR" "true")" = "0 yes"
  simulate "$CLI_DIR" '{"sandbox-command": "true", "fail_on": "error"}' "$PULL_REQUEST" || return 0
  expect_review_surfaces
  expect_run sandbox-verdict coverage
  expect_outcome sandbox-verdict success
  expect_action success
  expect_output evidence_state verified
  if summary_says "Sandbox command failed"; then
    fail "$JOURNEY: the job summary reports a sandbox failure"
  else
    pass "$JOURNEY: the job summary reports no sandbox failure"
  fi
  local counts
  counts="$(lint_counts "$J/ws/$SANDBOX_BUNDLE_IN_WORKSPACE" || true)"
  if [[ "$counts" == "0 "* ]]; then
    check "$JOURNEY: the job summary says Passed" summary_says "**Status:** Passed"
  else
    fail "$JOURNEY: the sandbox bundle has error findings with this CLI ('$counts'), so Passed is not exercised"
  fi
  # The bundle has a finding, so the comment is written. A comment that was never written says nothing.
  if [[ "$counts" =~ ^[0-9]+\ [0-9]+$ && "$counts" != "0 0" ]]; then
    expect_run "Post or update PR comment"
    if grep -Fq "Sandbox command failed" <<<"$(step_field "Post or update PR comment" .with.body)"; then
      fail "$JOURNEY: the pull request comment reports a sandbox failure"
    else
      pass "$JOURNEY: the pull request comment reports no sandbox failure"
    fi
  else
    fail "$JOURNEY: the sandbox bundle has no error or warning with this CLI, so the comment is not exercised"
  fi
}

# `assay sandbox --dry-run` exits 4 for a logged action outside the sandbox policy. The bundle is reviewed.
journey_sandbox_exits_4() {
  new_journey sandbox-exits-4
  check "$JOURNEY: this CLI variant exits 4 and writes the bundle (control)" test \
    "$(sandbox_oracle "$WORK/cli-exit4" "true")" = "4 yes"
  simulate "$WORK/cli-exit4" '{"sandbox-command": "true", "fail_on": "error"}' "$PULL_REQUEST" || return 0
  expect_review_surfaces
  check "$JOURNEY: the evidence index holds the sandbox bundle, verified" test \
    "$(index_rows)" = "$SANDBOX_BUNDLE_IN_WORKSPACE sandbox_command verified"
  expect_outcome sandbox-verdict failure
  check "$JOURNEY: the failing step names exit 4" log_says sandbox-verdict "::error title=Sandbox command failed::assay sandbox exited 4."
  check "$JOURNEY: and says what exit 4 means under --dry-run" log_says sandbox-verdict "--dry-run"
  expect_action failure
}

# The sandbox wrote no bundle. There is nothing to review, and that is not a clean result.
journey_sandbox_writes_no_bundle() {
  local variant
  for variant in no-bundle no-bundle-exit0; do
    new_journey "sandbox-$variant"
    local oracle
    oracle="$(sandbox_oracle "$WORK/cli-$variant" "true")"
    check "$JOURNEY: this CLI variant writes no bundle (control)" test "${oracle#* }" = "no"
    # A bundle an earlier use of the action left at the same path is not this run's evidence.
    put_bundle warning "$J/tmp/assay-coding-agent.tar.gz"
    simulate "$WORK/cli-$variant" '{"sandbox-command": "true", "fail_on": "error"}' "$PULL_REQUEST" || continue

    expect_run sandbox-governance discover finalize-evidence "Write Job Summary" sandbox-verdict
    expect_no_run process upload-sarif "Upload reports artifact"
    check "$JOURNEY: the evidence index is empty: the earlier bundle is not reviewed as this run's" test \
      "$(jq -c '[.bundles, .complete]' "$J/ws/.assay-reports/evidence-index.json" 2>/dev/null)" = "[[],true]"
    expect_output evidence_state absent
    expect_output verified false
    expect_outcome sandbox-verdict failure
    check "$JOURNEY: the failing step says the sandbox exited ${oracle% *} and wrote no evidence bundle" log_says sandbox-verdict \
      "::error title=Sandbox command failed::assay sandbox exited ${oracle% *} and wrote no evidence bundle"
    expect_action failure
    check "$JOURNEY: the job summary says the sandbox command failed" summary_says "**Sandbox command failed:**"
    check "$JOURNEY: the job summary says there is no evidence to review" summary_says "### No Evidence To Review"
    if summary_says "Passed" || summary_says "To generate evidence bundles"; then
      fail "$JOURNEY: the job summary reads as a passed run or as a repository that has not set up evidence yet"
    else
      pass "$JOURNEY: the job summary reads neither as a pass nor as a setup hint"
    fi
  done
}

# A failed sandbox run is not a baseline. The same push with a passing command writes one.
journey_sandbox_failure_writes_no_baseline() {
  new_journey sandbox-fails-on-main
  simulate "$CLI_DIR" '{"sandbox-command": "exit 3", "fail_on": "error", "write_baseline": "true", "baseline_key": "k"}' \
    "$PUSH_TO_MAIN" || return 0
  expect_run process "Upload reports artifact" sandbox-verdict
  expect_no_run prepare-baseline "Save baseline to cache"
  expect_action failure

  new_journey sandbox-passes-on-main
  simulate "$CLI_DIR" '{"sandbox-command": "true", "fail_on": "error", "write_baseline": "true", "baseline_key": "k"}' \
    "$PUSH_TO_MAIN" || return 0
  expect_run prepare-baseline "Save baseline to cache"
  expect_action success
}

# The command fails and its bundle has no finding. The pull request still gets a comment, and it says why the run
# is red. The same bundle from a command that passed gets none.
journey_sandbox_failure_without_findings() {
  new_journey sandbox-fails-without-findings
  simulate "$WORK/cli-clean-bundle" '{"sandbox-command": "exit 3", "fail_on": "error"}' "$PULL_REQUEST" || return 0
  check "$JOURNEY: the CLI reports no error and no warning on the bundle (control)" test \
    "$(lint_counts "$J/ws/$SANDBOX_BUNDLE_IN_WORKSPACE" || true)" = "0 0"
  expect_output findings_error 0
  expect_output findings_warn 0
  expect_run "Post or update PR comment"
  check "$JOURNEY: the pull request comment names the sandbox failure" grep -Fq "Sandbox command failed" \
    <<<"$(step_field "Post or update PR comment" .with.body)"
  expect_outcome sandbox-verdict failure
  expect_action failure

  new_journey sandbox-passes-without-findings
  simulate "$WORK/cli-clean-bundle" '{"sandbox-command": "true", "fail_on": "error"}' "$PULL_REQUEST" || return 0
  expect_run find-comment
  expect_no_run "Post or update PR comment"
  expect_action success
}

# The command fails and what it left does not verify. The review stops there, as it does for any bundle that does
# not verify, and the sandbox failure is still stated: the failing step does not wait for the steps before it.
journey_sandbox_failure_with_unverifiable_bundle() {
  new_journey sandbox-fails-unverifiable-bundle
  simulate "$WORK/cli-unverifiable-bundle" '{"sandbox-command": "exit 3", "fail_on": "error"}' "$PULL_REQUEST" || return 0
  expect_outcome process failure
  check "$JOURNEY: the review step did not fail on its gate" test "$(step_field process .outputs.gate_failed)" = "null"
  expect_output evidence_state rejected
  expect_output verified false
  expect_no_run upload-sarif "Upload reports artifact" "Post or update PR comment"
  expect_run sandbox-verdict
  expect_outcome sandbox-verdict failure
  check "$JOURNEY: the failing step names the sandbox failure" log_says sandbox-verdict \
    "::error title=Sandbox command failed::assay sandbox exited"
  check "$JOURNEY: the job summary says the sandbox command failed" summary_says "**Sandbox command failed:**"
  if summary_says "Passed"; then fail "$JOURNEY: the job summary says Passed"; else pass "$JOURNEY: the job summary never says Passed"; fi
  expect_action failure
}

# One gate decides. A lint call that names no threshold would gate on the CLI default, whatever `fail_on` says.
journey_one_gate_decides() {
  new_journey one-gate-decides
  simulate "$WORK/cli-default-gate" '{"sandbox-command": "true", "fail_on": "none"}' "$PULL_REQUEST" || return 0
  expect_outcome sandbox-governance success
  expect_run process
  expect_outcome process success
  expect_action success
}

# ---------------------------------------------------------------------------------------------------------------
# 2. The review step fails on fail_on
# ---------------------------------------------------------------------------------------------------------------

REVIEW='{"bundles": ".assay/evidence/*.tar.gz"}'

# A warning at fail_on: warn fails the job. The pull request gets its comment, with the CLI's counts.
journey_gate_failure_posts_comment() {
  new_journey gate-failure-posts-comment
  put_bundle warning "$J/ws/.assay/evidence/w.tar.gz"
  local counts
  counts="$(lint_counts "$J/ws/.assay/evidence/w.tar.gz" || true)"
  if [[ ! "$counts" =~ ^0\ [1-9][0-9]*$ ]]; then
    fail "$JOURNEY: the warning bundle gives '$counts' with this CLI, so nothing below discriminates"
    return 0
  fi
  pass "$JOURNEY: the CLI reports ${counts#* } warning(s) and no error on the bundle (control)"
  simulate "$CLI_DIR" "$(jq -c '. + {fail_on: "warn"}' <<<"$REVIEW")" "$PULL_REQUEST" || return 0

  expect_outcome process failure
  check "$JOURNEY: the review step failed on its gate" test "$(step_field process .outputs.gate_failed)" = "true"
  expect_action failure
  expect_run find-comment "Post or update PR comment"
  local body
  body="$(step_field "Post or update PR comment" .with.body)"
  check "$JOURNEY: the comment carries the marker the next run finds it by" grep -Fq "<!-- assay-report -->" <<<"$body"
  check "$JOURNEY: the comment carries the CLI's warning count" grep -Fq "| Warnings | ${counts#* } |" <<<"$body"
  check "$JOURNEY: the comment carries the CLI's error count" grep -Fq "| Errors | ${counts% *} |" <<<"$body"
  # The surfaces that already followed a failed gate still do.
  expect_run upload-sarif "Upload reports artifact"
  check "$JOURNEY: the job summary says Failed" summary_says "**Status:** Failed"
}

# Where the comment does not belong.
journey_comment_controls() {
  # The gate passes and there is a warning: the comment is posted, as before.
  new_journey comment-when-gate-passes
  put_bundle warning "$J/ws/.assay/evidence/w.tar.gz"
  if simulate "$CLI_DIR" "$(jq -c '. + {fail_on: "error"}' <<<"$REVIEW")" "$PULL_REQUEST"; then
    expect_action success
    expect_run find-comment "Post or update PR comment"
  fi

  # No finding, no comment.
  new_journey no-comment-without-findings
  put_bundle clean "$J/ws/.assay/evidence/c.tar.gz"
  if simulate "$CLI_DIR" "$(jq -c '. + {fail_on: "warn"}' <<<"$REVIEW")" "$PULL_REQUEST"; then
    expect_action success
    expect_no_run "Post or update PR comment"
  fi

  # A bundle that does not verify fails the review step before it reviewed anything. That is not a gate failure:
  # no comment, no upload.
  new_journey no-comment-when-review-did-not-complete
  put_bundle unverifiable "$J/ws/.assay/evidence/u.tar.gz"
  if simulate "$CLI_DIR" "$(jq -c '. + {fail_on: "warn"}' <<<"$REVIEW")" "$PULL_REQUEST"; then
    expect_outcome process failure
    check "$JOURNEY: the review step did not fail on its gate" test "$(step_field process .outputs.gate_failed)" = "null"
    expect_no_run find-comment "Post or update PR comment" "Upload reports artifact"
    expect_action failure
  fi

  # comment_diff: false, and a push: no comment, also when the gate fails.
  new_journey no-comment-when-switched-off
  put_bundle warning "$J/ws/.assay/evidence/w.tar.gz"
  if simulate "$CLI_DIR" "$(jq -c '. + {fail_on: "warn", comment_diff: "false"}' <<<"$REVIEW")" "$PULL_REQUEST"; then
    expect_outcome process failure
    expect_no_run find-comment "Post or update PR comment"
  fi
  new_journey no-comment-on-push
  put_bundle warning "$J/ws/.assay/evidence/w.tar.gz"
  if simulate "$CLI_DIR" "$(jq -c '. + {fail_on: "warn"}' <<<"$REVIEW")" "$PUSH_TO_MAIN"; then
    expect_outcome process failure
    expect_no_run find-comment "Post or update PR comment"
  fi
}

JOURNEYS=(
  journey_sandbox_command_fails
  journey_sandbox_command_passes
  journey_sandbox_exits_4
  journey_sandbox_writes_no_bundle
  journey_sandbox_failure_without_findings
  journey_sandbox_failure_with_unverifiable_bundle
  journey_sandbox_failure_writes_no_baseline
  journey_one_gate_decides
  journey_gate_failure_posts_comment
  journey_comment_controls
)

for journey in "${JOURNEYS[@]}"; do
  "$journey"
done

if [[ "$failed" -gt 0 ]]; then
  echo "$failed check(s) failed with the $CLI_KIND CLI" >&2
  exit 1
fi

if [[ "$CLI_KIND" == "released" ]]; then
  echo "all journeys passed with the released CLI (assay $CLI_VERSION); the mutations run with the stand-in CLI"
  exit 0
fi

# ---------------------------------------------------------------------------------------------------------------
# Mutations: each one breaks the promise in action.yml, and a named journey must go red
# ---------------------------------------------------------------------------------------------------------------

# A mutant is the parsed document with one change, written back as YAML. The change is Ruby over `steps`;
# `step.(key)` finds a step by id or name and `swap.(text, from, to)` replaces text that must be present.
make_mutant() { # <destination> <ruby change, or "nil" for none>
  ruby -ryaml -e '
    doc = YAML.safe_load_file(ARGV[0], aliases: false)
    steps = doc.fetch("runs").fetch("steps")
    step = lambda { |key| steps.find { |s| s["id"] == key || s["name"] == key } or abort("the action has no step #{key}") }
    swap = lambda { |text, from, to| text.to_s.include?(from) ? text.sub(from, to) : abort("nothing to change: #{from.inspect} is not there") }
    before = Marshal.dump(doc)
    eval(ARGV[2])
    abort("the change changes nothing") if Marshal.dump(doc) == before && ARGV[2] != "nil"
    File.write(ARGV[1], YAML.dump(doc))
  ' "$REPO_ROOT/action.yml" "$1" "$2"
}

# Runs the journeys on a mutant, quietly. Leaves the number of checks that failed in FAILURES.
failures_on() { # <name> <journey>...
  local name=$1 kept_failed=$failed kept_action=$ACTION count journey
  shift
  ACTION="$WORK/mutants/$name.yml"
  RUN="mutant-$name"
  failed=0
  for journey in "$@"; do
    "$journey"
  done > "$WORK/mutants/$name.log" 2>&1
  count=$failed
  ACTION=$kept_action
  RUN=canonical
  failed=$kept_failed
  FAILURES=$count
}

# A mutation names the check it must fail. A journey that goes red for another reason, or that could not be run
# on the mutant at all, proves nothing about the change.
mutation() { # <name> <ruby change> <journey> <text of the check that must fail>
  local name=$1 change=$2 journey=$3 expected=$4
  if ! make_mutant "$WORK/mutants/$name.yml" "$change" 2> "$WORK/mutants/$name.err"; then
    fail "mutation $name: could not be made: $(tr '\n' ' ' < "$WORK/mutants/$name.err")"
    return 0
  fi
  failures_on "$name" "$journey"
  if grep -Fq "the journey could not be run" "$WORK/mutants/$name.log"; then
    fail "mutation $name: the journey could not be run on the mutant, which says nothing about the change"
  elif grep '^FAIL: ' "$WORK/mutants/$name.log" | grep -Fq -- "$expected"; then
    pass "mutation bites: $name fails \"$expected\" ($FAILURES check(s) of $journey fail)"
  elif [[ "$FAILURES" -gt 0 ]]; then
    fail "mutation $name: $journey goes red, but not on \"$expected\""
  else
    fail "mutation does not bite: $name (every check of $journey still passes)"
  fi
}

# Control: the document written back unchanged passes every journey, so a red below is the change, not the rewrite.
if make_mutant "$WORK/mutants/unchanged.yml" nil 2> "$WORK/mutants/unchanged.err"; then
  failures_on unchanged "${JOURNEYS[@]}"
  if [[ "$FAILURES" -eq 0 ]]; then
    pass "mutation control: the document written back unchanged passes every journey"
  else
    fail "mutation control: the document written back unchanged fails $FAILURES check(s)"
    grep '^FAIL: ' "$WORK/mutants/unchanged.log" | sed 's/^/    /' >&2 || true
  fi
else
  fail "mutation control: the document could not be written back"
fi

# shellcheck disable=SC2016 # The changes are Ruby and shell text, not expansions of this script.
{
  # --- the sandbox step ---
  # The step dies with the command again: nothing after it runs.
  mutation sandbox-step-fails-with-the-command \
    's = step.("sandbox-governance"); s["run"] = swap.(s["run"], "set +e\n", "")' \
    journey_sandbox_command_fails "the step 'discover' runs"
  # The tempting fix: let the step fail and continue. The step stops before it says where the bundle is.
  mutation sandbox-step-continue-on-error-instead \
    's = step.("sandbox-governance"); s["run"] = swap.(s["run"], "set +e\n", ""); s["continue-on-error"] = true' \
    journey_sandbox_command_fails "the evidence index holds the sandbox bundle"
  # `|| true`: a failed command is recorded as a passed one.
  mutation sandbox-command-or-true \
    's = step.("sandbox-governance"); s["run"] = swap.(s["run"], %q{-- bash -lc "$SANDBOX_COMMAND"}, %q{-- bash -lc "$SANDBOX_COMMAND" || true})' \
    journey_sandbox_command_fails "the action ends in failure"
  # The step lints the bundle itself again, at the CLI default instead of fail_on.
  mutation sandbox-step-lints-at-the-default \
    's = step.("sandbox-governance"); s["run"] += %Q{\nassay evidence lint "$BUNDLE"\n}' \
    journey_one_gate_decides "the action ends in success"
  # A missing bundle is no longer a failure.
  mutation missing-bundle-is-not-a-failure \
    's = step.("sandbox-governance"); s["run"] = swap.(s["run"], %q{if [ ! -f "$BUNDLE" ]; then}, "if false; then")' \
    journey_sandbox_writes_no_bundle "sandbox-no-bundle-exit0: the action ends in failure"
  # A bundle from an earlier use of the action is reviewed as this run's.
  mutation earlier-bundle-is-kept \
    's = step.("sandbox-governance"); s["run"] = swap.(s["run"], %Q{rm -f "$BUNDLE"\n}, "")' \
    journey_sandbox_writes_no_bundle "the evidence index is empty"

  # --- the step that fails the job ---
  mutation verdict-step-removed 'steps.delete(step.("sandbox-verdict"))' \
    journey_sandbox_command_fails "the action ends in failure"
  mutation verdict-step-if-false 'step.("sandbox-verdict")["if"] = false' \
    journey_sandbox_command_fails "the action ends in failure"
  mutation verdict-step-continue-on-error 'step.("sandbox-verdict")["continue-on-error"] = true' \
    journey_sandbox_command_fails "the action ends in failure"
  mutation verdict-step-exits-0 \
    's = step.("sandbox-verdict"); s["run"] = swap.(s["run"], "exit 1", "exit 0")' \
    journey_sandbox_command_fails "the action ends in failure"
  mutation verdict-step-is-told-passed 'step.("sandbox-verdict")["env"]["SANDBOX_RESULT"] = "passed"' \
    journey_sandbox_command_fails "the action ends in failure"
  # Fail first, review never: the order this action had.
  mutation verdict-step-before-the-review \
    'v = step.("sandbox-verdict"); steps.delete(v); steps.insert(steps.index(step.("discover")), v)' \
    journey_sandbox_command_fails "the step 'discover' runs"
  mutation verdict-step-before-the-uploads \
    'v = step.("sandbox-verdict"); steps.delete(v); steps.insert(steps.index(step.("process")) + 1, v)' \
    journey_sandbox_command_fails "the step 'Upload reports artifact' runs"

  # --- the review surfaces of a failed sandbox run ---
  mutation reports-artifact-step-removed 'steps.delete(step.("Upload reports artifact"))' \
    journey_sandbox_command_fails "the reports artifact holds the SARIF report and the evidence index"
  mutation discover-step-if-false 'step.("discover")["if"] = false' \
    journey_sandbox_command_fails "the step 'discover' runs"
  mutation summary-is-told-there-is-no-sandbox 'step.("Write Job Summary")["env"]["SANDBOX_COMMAND_SET"] = "false"' \
    journey_sandbox_command_fails "the job summary says the sandbox command failed"
  mutation comment-drops-the-sandbox-failure \
    'c = step.("Post or update PR comment"); c["with"]["body"] = c["with"]["body"].lines.reject { |line| line.include?("sandbox") }.join' \
    journey_sandbox_command_fails "the pull request comment names the sandbox failure"
  mutation baseline-is-written-after-a-failed-sandbox \
    'b = step.("prepare-baseline"); b["if"] = swap.(b["if"], %Q{ &&\n(inputs.sandbox-command == \x27\x27 || steps.sandbox-governance.outputs.sandbox_result == \x27passed\x27)}, "")' \
    journey_sandbox_failure_writes_no_baseline "the step 'prepare-baseline' does not run"
  # Without always() the failing step waits for the steps before it, and says nothing when one of them failed.
  mutation verdict-step-needs-success \
    'v = step.("sandbox-verdict"); v["if"] = swap.(v["if"], "always() && ", "")' \
    journey_sandbox_failure_with_unverifiable_bundle "the step 'sandbox-verdict' runs"
  # A sandbox failure whose bundle has no finding leaves no comment.
  mutation no-comment-for-a-sandbox-failure-without-findings \
    'c = step.("Post or update PR comment"); c["if"] = swap.(c["if"], %Q{ || steps.sandbox-governance.outputs.sandbox_result == \x27failed\x27}, "")' \
    journey_sandbox_failure_without_findings "sandbox-fails-without-findings: the step 'Post or update PR comment' runs"

  # --- the pull request comment after a failed gate ---
  mutation find-comment-needs-success-again \
    'c = step.("find-comment"); c["if"] = swap.(c["if"], %Q{ && (success() || steps.process.outputs.gate_failed == \x27true\x27)}, "")' \
    journey_gate_failure_posts_comment "the step 'find-comment' runs"
  mutation post-comment-needs-success-again \
    'c = step.("Post or update PR comment"); c["if"] = swap.(c["if"], %Q{ && (success() || steps.process.outputs.gate_failed == \x27true\x27)}, "")' \
    journey_gate_failure_posts_comment "the step 'Post or update PR comment' runs"
  mutation post-comment-if-false 'step.("Post or update PR comment")["if"] = false' \
    journey_gate_failure_posts_comment "the step 'Post or update PR comment' runs"
  # always(): the comment would also follow a review that never completed.
  mutation find-comment-always \
    'c = step.("find-comment"); c["if"] = swap.(c["if"], %Q{(success() || steps.process.outputs.gate_failed == \x27true\x27)}, "always()")' \
    journey_comment_controls "no-comment-when-review-did-not-complete: the step 'find-comment' does not run"
  # continue-on-error on the gate: the job is green on findings at fail_on.
  mutation review-step-continue-on-error 'step.("process")["continue-on-error"] = true' \
    journey_gate_failure_posts_comment "the action ends in failure"
}

if [[ "$failed" -gt 0 ]]; then
  echo "$failed check(s) failed" >&2
  exit 1
fi
echo "all journeys passed with the stand-in CLI, and every mutation turns its journey red"
