#!/usr/bin/env bash
set -euo pipefail

# On a red run the reviewer still has the evidence.
#
# Two ways a run goes red are covered here, as journeys through the whole action:
#
#   1. The sandbox command fails (it exits non-zero, or the sandbox writes no bundle). The bundle,
#      when there is one, is still discovered, verified and linted, SARIF and the reports artifact
#      are still produced, and the job still ends red with the sandbox failure as the stated reason.
#      A sandbox that wrote no bundle is never a clean result.
#   2. The review step fails on `fail_on`. The pull request still gets its comment.
#
# And what a red run says must be true of that run: a bundle an earlier use of the action left behind is
# not this run's evidence, a discovery that did not finish is not "no bundle", a comment an earlier run
# left is brought up to date, and a code scanning upload that fails does not take the reports artifact
# with it.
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
  # Exit 4, which the CLI reserves for "would block". A dry run does not report what the policy would block, so
  # here it is the command's own exit code. The bundle is written first, as the CLI does.
  cli_variant exit4 'if [ "${1:-}" = "sandbox" ]; then "$REAL" "$@"; exit 4; fi'
  # The CLI's refusal paths: nothing is executed and no artifact is written.
  cli_variant no-bundle 'if [ "${1:-}" = "sandbox" ]; then echo "NOTE: --bundle not written: nothing was executed" >&2; exit 2; fi'
  # The same without a failing exit code: a bundle that is missing although the sandbox said it passed.
  cli_variant no-bundle-exit0 'if [ "${1:-}" = "sandbox" ]; then exit 0; fi'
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

# Two journeys need a finding the fixtures of a released CLI do not have: an error-level one, and one at info level
# with no warning beside it. With the stand-in they are a bundle with that finding. With a released CLI the finding
# is added to what its lint reports, with the exit code the CLI documents for a finding at the threshold (1), and
# at the CLI's default threshold (error) when the call names none. An error-level finding cannot come from a bundle
# at all there: the CLI's own lint rules are warning and info level, and the one error-level rule of its default
# pack asks for at least one event, which a bundle needs to verify.
# shellcheck disable=SC2016 # Script text for the variants.
ADDED_FINDING='if [ "${1:-} ${2:-}" = "evidence lint" ]; then
  fail_on=error; format=text; previous=""
  for argument in "$@"; do
    [ "$previous" = "--fail-on" ] && fail_on=$argument
    [ "$previous" = "--format" ] && format=$argument
    previous=$argument
  done
  out=$("$REAL" "$@"); code=$?
  if [ "$code" -gt 1 ]; then printf "%s\n" "$out"; exit "$code"; fi
  if [ "$format" = "json" ]; then
    printf "%s\n" "$out" | jq -c ".summary.COUNT += 1 | .findings += [{rule_id: \"VARIANT-1\", severity: \"SEVERITY\", message: \"a finding this variant adds\"}]" || exit 70
  else
    printf "%s\n" "$out"
  fi
  case " TRIPS " in *" $fail_on "*) exit 1 ;; esac
  exit "$code"
fi'
added_finding() { # <count in the summary: errors|infos> <severity, as the CLI spells it> <thresholds it trips>
  local text=$ADDED_FINDING
  text=${text/COUNT/$1}
  text=${text/SEVERITY/$2}
  text=${text/TRIPS/$3}
  printf '%s' "$text"
}
# shellcheck disable=SC2016 # Script text for the variant.
case "$CLI_KIND" in
  released)
    cli_variant error-finding "$(added_finding errors Error "error warn info")"
    cli_variant info-finding "$(added_finding infos Info "info")"
    ;;
  *)
    ERROR_BUNDLE='printf "error STANDIN-E1\n" > "$bundle"'
    cli_variant error-finding "${REPLACE_BUNDLE/WRITE_BUNDLE/$ERROR_BUNDLE}"
    ;;
esac

put_bundle() { # <warning|info|clean|unverifiable> <destination>
  mkdir -p "$(dirname "$2")"
  case "$CLI_KIND:$1" in
    *:unverifiable) printf 'not a bundle\n' > "$2" ;;
    released:warning) cp "$FIXTURES/warning.tar.gz" "$2" ;;
    released:clean) cp "$FIXTURES/clean.tar.gz" "$2" ;;
    stand-in:warning) printf 'warning STANDIN-W1\n' > "$2" ;;
    stand-in:info) printf 'info STANDIN-I1\n' > "$2" ;;
    stand-in:clean) : > "$2" ;;
    *) echo "FAIL: no bundle of kind $1" >&2; exit 2 ;;
  esac
}

# The oracle for finding counts: the CLI's own summary, as "<errors> <warnings>". The CLI is the one under test,
# or the variant of it that the journey ran.
lint_counts() { # <bundle> [cli dir]
  local dir=${2:-$CLI_DIR}
  env -i HOME="$WORK/home" PATH="$dir:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" "$dir/assay" \
    evidence lint --format json --fail-on none "$1" 2>/dev/null | jq -er '"\(.summary.errors) \(.summary.warnings)"'
}

# The same for info findings, as one number.
lint_infos() { # <bundle> [cli dir]
  local dir=${2:-$CLI_DIR}
  env -i HOME="$WORK/home" PATH="$dir:/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin" "$dir/assay" \
    evidence lint --format json --fail-on none "$1" 2>/dev/null | jq -er '.summary.infos | numbers'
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
# A `uses:` step is not executed; the fourth argument names the result of one, as {"<step>": {"outcome": ...,
# "outputs": {...}}}, where a journey needs another than success without outputs.
simulate() { # <cli dir> <inputs as JSON> [github context as JSON] [results of uses: steps as JSON]
  jq -n --arg ws "$J/ws" --arg tmp "$J/tmp" --arg home "$J/home" --arg action_dir "$REPO_ROOT" --arg cli "$1" \
    --arg version "v$CLI_VERSION" --argjson inputs "$2" --argjson github "${3:-"{}"}" --argjson uses "${4:-"{}"}" '{
      workspace: $ws, temp: $tmp, home: $home, action_dir: $action_dir,
      path: [$cli, "/usr/bin", "/bin", "/usr/local/bin", "/opt/homebrew/bin"],
      inputs: ({version: $version, sarif: "true", comment_diff: "true"} + $inputs),
      github: $github, uses: $uses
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
reader_check "contains() finds text in text, without regard to case, and nothing in a value that was never written" success \
  'cond.("contains(steps.s.outputs.flag, \x27RU\x27)") && !cond.("contains(steps.s.outputs.flag, \x27x\x27)") && !cond.("contains(steps.s.outputs.missing, \x27x\x27)")'
reader_check "if: false never runs" success '!cond.(false)'
reader_check "a function it does not model stops the reader" success 'refused.("hashFiles(\x27x\x27) == \x27\x27")'
reader_check "an input the action does not declare stops the reader" success 'refused.("inputs.typo == \x27\x27")'
reader_check "a step id the action does not have stops the reader" success 'refused.("steps.typo.outcome == \x27failure\x27")'
# A runner does not evaluate the right side of `true || x` or of `false && x`. The reader still has to be able to
# read it: a journey that passes must not depend on which side happened to be skipped.
reader_check "a function it does not model stops the reader also on the side a runner would skip" success \
  'refused.("success() || hashFiles(\x27x\x27)") && refused.("inputs.a != \x27\x27 && hashFiles(\x27x\x27)")'
reader_check "and so do an undeclared input and an unknown step id there" success \
  'refused.("always() || inputs.typo == \x27\x27") && refused.("always() || steps.typo.outcome == \x27failure\x27")'
reader_check "a condition it can read still stops at the side that decides (control)" success \
  'cond.("always() || steps.s.outputs.zero == \x271\x27") && !cond.("inputs.a != \x27\x27 && steps.s.outcome == \x27failure\x27")'

# The reader given a whole document of its own. Prints the reader's exit code: 0 when it read the document to the
# end, 2 when it stopped. With a time limit, a step may run that many seconds.
read_document() { # <name> <steps, as YAML under runs.steps> [time limit of a step in seconds]
  local dir="$WORK/reader-$1" code=0
  mkdir -p "$dir/ws" "$dir/tmp" "$dir/home"
  {
    printf 'name: reader check\ninputs: {}\nruns:\n  using: composite\n  steps:\n'
    printf '%s\n' "$2"
  } > "$dir/action.yml"
  jq -n --arg ws "$dir/ws" --arg tmp "$dir/tmp" --arg home "$dir/home" \
    '{workspace: $ws, temp: $tmp, home: $home, path: ["/usr/bin", "/bin"]}' > "$dir/scenario.json"
  if [[ -n "${3:-}" ]]; then
    ruby -r "$SIM" -e '
      CompositeActionSim.send(:remove_const, :STEP_TIMEOUT_SECONDS)
      CompositeActionSim.const_set(:STEP_TIMEOUT_SECONDS, Integer(ARGV.shift))
      begin
        CompositeActionSim.run(*ARGV)
      rescue Unmodelled => error
        warn error.message
        exit 2
      end' "$3" "$dir/action.yml" "$dir/scenario.json" "$dir/out" > "$dir/sim.log" 2>&1 || code=$?
  else
    ruby "$SIM" "$dir/action.yml" "$dir/scenario.json" "$dir/out" > "$dir/sim.log" 2>&1 || code=$?
  fi
  echo "$code"
}

check "reader: a document it can read is read to the end (control)" test "$(read_document plain '    - shell: bash
      run: echo ok')" = "0"
# A runner fills in ${{ }} inside a script before it runs it. The reader does not, so it must not run that script.
# shellcheck disable=SC2016 # The expression is text of the document.
check "reader: an expression inside run: stops the reader" test "$(read_document expression-in-run '    - shell: bash
      run: echo "${{ github.sha }}"')" = "2"
check "reader: env: on a uses: step, which the reader would drop, stops it" test "$(read_document env-on-uses '    - uses: actions/checkout@v6
      env:
        A: b')" = "2"

# A step that runs past its time limit is stopped together with what it started. A process left running would
# write into the workspace of a journey that was already reported as not runnable.
reader_stops_a_step_with_what_it_started() {
  local code child gone=no
  # shellcheck disable=SC2016 # The script is text of the document.
  code="$(read_document time-limit '    - shell: bash
      run: |
        sleep 20 &
        echo $! > "$GITHUB_WORKSPACE/child.pid"
        wait' 1)"
  check "reader: a step that runs past its time limit stops the reader" test "$code" = "2"
  child="$(cat "$WORK/reader-time-limit/ws/child.pid" 2>/dev/null || true)"
  if [[ ! "$child" =~ ^[0-9]+$ ]]; then
    fail "reader: the step did not start its child process, so nothing is shown about stopping it"
    return 0
  fi
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    if ! kill -0 "$child" 2>/dev/null; then
      gone=yes
      break
    fi
    sleep 0.2
  done
  check "reader: and the process the step started is stopped with it" test "$gone" = "yes"
  kill -KILL "$child" 2>/dev/null || true
}
reader_stops_a_step_with_what_it_started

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

# Exit 4 is a failed command like any other. The bundle is reviewed, and the run does not call it a violation of
# the sandbox policy: a dry run does not look for one.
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
  if log_says sandbox-verdict "unauthorized action"; then
    fail "$JOURNEY: the failing step calls exit 4 an unauthorized action"
  else
    pass "$JOURNEY: the failing step does not call exit 4 an unauthorized action"
  fi
  expect_action failure
}

# What a sandbox bundle holds of the command: "files=<file operations> programs=<names of the programs>".
sandbox_bundle_holds() { # <bundle>
  python3 -I - "$1" <<'PY'
import json, os, sys, tarfile

with tarfile.open(sys.argv[1]) as bundle:
    events = [json.loads(line) for line in bundle.extractfile("events.ndjson") if line.strip()]
data = lambda kind: [e["data"] for e in events if e["type"] == kind]
summary, = data("assay.sandbox.summary")
effects = [pack["observed_effects"] for pack in data("assay.coding_agent.evidence_pack.v0")]
files = max(len(data("assay.sandbox.fs")), summary["fs_count"], *(len(e["files_changed"]) for e in effects))
programs = {os.path.basename(e["argv0"]) for e in data("assay.sandbox.exec")}
programs |= {os.path.basename(path) for e in effects for path in e["commands_executed"]}
print(f"files={files} programs={','.join(sorted(programs))}")
PY
}

# The README says that the sandbox bundle names the shell the action starts, and nothing that the command did.
# Measured with a released CLI: the command writes a file and starts a program, and the bundle has neither. A CLI
# that records more turns this red, and then the texts change with it.
journey_sandbox_bundle_names_only_the_shell() {
  new_journey sandbox-bundle-names-only-the-shell
  simulate "$CLI_DIR" '{"sandbox-command": "date > written-by-the-command"}' "$PULL_REQUEST" || return 0
  check "$JOURNEY: the command ran a program that wrote a file (control)" test -s "$J/ws/written-by-the-command"
  check "$JOURNEY: the bundle names bash and no file" test \
    "$(sandbox_bundle_holds "$J/ws/$SANDBOX_BUNDLE_IN_WORKSPACE")" = "files=0 programs=bash"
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

# One gate decides, and it is `fail_on`. The sandbox bundle has an error-level finding: at `none` the job passes,
# at `error` the review step fails on its gate. A lint call that names no threshold gates on the CLI default,
# which is `error`, whatever `fail_on` says.
journey_one_gate_decides() {
  new_journey one-gate-decides-at-none
  simulate "$WORK/cli-error-finding" '{"sandbox-command": "true", "fail_on": "none"}' "$PULL_REQUEST" || return 0
  # The oracle reads the bundle where the sandbox wrote it, which is there whatever the action did next.
  local counts
  counts="$(lint_counts "$J/tmp/assay-coding-agent.tar.gz" "$WORK/cli-error-finding" || true)"
  if [[ ! "$counts" =~ ^[1-9][0-9]*\ [0-9]+$ ]]; then
    fail "$JOURNEY: this CLI variant reports '$counts' for the sandbox bundle, so no error-level finding is at stake"
    return 0
  fi
  pass "$JOURNEY: this CLI variant reports ${counts% *} error-level finding(s) on the sandbox bundle (control)"
  expect_outcome sandbox-governance success
  expect_outcome process success
  expect_output findings_error "${counts% *}"
  expect_action success

  new_journey one-gate-decides-at-error
  simulate "$WORK/cli-error-finding" '{"sandbox-command": "true", "fail_on": "error"}' "$PULL_REQUEST" || return 0
  expect_outcome sandbox-governance success
  expect_outcome process failure
  check "$JOURNEY: the review step failed on its gate" test "$(step_field process .outputs.gate_failed)" = "true"
  expect_output findings_error "${counts% *}"
  expect_outcome sandbox-verdict success
  expect_action failure
}

# ---------------------------------------------------------------------------------------------------------------
# What the run says is true of this run
# ---------------------------------------------------------------------------------------------------------------

# The sandbox wrote no bundle, and an earlier use of the action left its staged copy in the workspace, where the
# `bundles` pattern of this run matches it. That copy is not this run's evidence, under any label.
journey_earlier_workspace_copy_is_not_this_runs() {
  new_journey sandbox-no-bundle-earlier-workspace-copy
  put_bundle warning "$J/ws/$SANDBOX_BUNDLE_IN_WORKSPACE"
  # shellcheck disable=SC2016 # The script is run by the bash it is handed to.
  check "$JOURNEY: the pattern of this run matches the copy the earlier use left (control)" \
    bash -c 'cd "$1" && compgen -G ".assay/sandbox-command/*.tar.gz" > /dev/null' _ "$J/ws"
  simulate "$WORK/cli-no-bundle" \
    '{"sandbox-command": "true", "fail_on": "error", "bundles": ".assay/sandbox-command/*.tar.gz"}' "$PULL_REQUEST" || return 0
  expect_run sandbox-governance discover finalize-evidence "Write Job Summary" sandbox-verdict
  expect_no_run process upload-sarif "Upload reports artifact"
  check "$JOURNEY: the evidence index is empty: the earlier copy is not reviewed as this run's" test \
    "$(jq -c '[.bundles, .complete]' "$J/ws/.assay-reports/evidence-index.json" 2>/dev/null)" = "[[],true]"
  expect_output evidence_state absent
  expect_output verified false
  check "$JOURNEY: the job summary says there is no evidence to review" summary_says "### No Evidence To Review"
  if summary_says "| Verified |"; then
    fail "$JOURNEY: the job summary counts a verified bundle"
  else
    pass "$JOURNEY: the job summary counts no verified bundle"
  fi
  expect_outcome sandbox-verdict failure
  expect_action failure

  # Without a sandbox command in this run, a bundle at that path is one the pattern found. The index does not
  # call it the evidence of a sandbox command this run never ran.
  new_journey staged-path-without-a-sandbox-command
  put_bundle warning "$J/ws/$SANDBOX_BUNDLE_IN_WORKSPACE"
  simulate "$CLI_DIR" '{"fail_on": "error", "bundles": ".assay/sandbox-command/*.tar.gz"}' "$PULL_REQUEST" || return 0
  expect_no_run sandbox-governance sandbox-verdict
  check "$JOURNEY: the evidence index lists the bundle as discovered" test \
    "$(index_rows)" = "$SANDBOX_BUNDLE_IN_WORKSPACE discovered verified"
  expect_action success
}

# The sandbox wrote no bundle and the pattern finds another one. That bundle is reviewed, as a discovered bundle,
# and the job still fails on the sandbox command. The summary does not say that nothing was reviewed.
journey_sandbox_writes_no_bundle_beside_another_bundle() {
  new_journey sandbox-no-bundle-beside-another-bundle
  put_bundle warning "$J/ws/.assay/evidence/other.tar.gz"
  simulate "$WORK/cli-no-bundle" '{"sandbox-command": "true", "fail_on": "error", "bundles": ".assay/evidence/*.tar.gz"}' \
    "$PULL_REQUEST" || return 0
  expect_review_surfaces
  check "$JOURNEY: the evidence index holds the other bundle, as discovered" test \
    "$(index_rows)" = ".assay/evidence/other.tar.gz discovered verified"
  expect_output evidence_state verified
  check "$JOURNEY: the job summary says the sandbox command failed" summary_says "**Sandbox command failed:**"
  if summary_says "reviewed nothing" || summary_says "### No Evidence To Review"; then
    fail "$JOURNEY: the job summary says nothing was reviewed"
  else
    pass "$JOURNEY: the job summary does not say that nothing was reviewed"
  fi
  if summary_says "Passed"; then fail "$JOURNEY: the job summary says Passed"; else pass "$JOURNEY: the job summary never says Passed"; fi
  expect_outcome sandbox-verdict failure
  check "$JOURNEY: the failing step says the sandbox wrote no evidence bundle" log_says sandbox-verdict "wrote no evidence bundle"
  expect_action failure
}

# Every line of the summary that speaks of a review is the one that says nothing was reviewed.
summary_claims_no_review() {
  [[ "$(grep -ci 'review' "$J/out/summary.md")" == "$(grep -c 'This run reviewed nothing' "$J/out/summary.md")" ]] \
    && summary_says "This run reviewed nothing"
}

# The discover step fails before it says what it found (here on an evidence_mode it does not know). That is not
# "no bundle": the sandbox did write one. The summary says the discovery did not finish, and nothing else about
# what was or was not there.
journey_discovery_that_did_not_finish() {
  new_journey sandbox-fails-and-discovery-does-not-finish
  local oracle
  oracle="$(sandbox_oracle "$CLI_DIR" "exit 3")"
  check "$JOURNEY: the CLI writes the bundle for the failing command (control)" test "${oracle#* }" = "yes"
  simulate "$CLI_DIR" '{"sandbox-command": "exit 3", "fail_on": "error", "evidence_mode": "typo"}' "$PULL_REQUEST" || return 0
  expect_outcome discover failure
  check "$JOURNEY: the discover step did not say whether it found a bundle (control)" test \
    "$(step_field discover '.outputs.found')" = "null"
  expect_no_run process "Upload reports artifact"
  check "$JOURNEY: no evidence state is made up for a discovery that did not finish" test \
    "$(jq -r '.outputs.evidence_state' "$R")" = ""
  check "$JOURNEY: the job summary says the sandbox command failed" summary_says "**Sandbox command failed:**"
  check "$JOURNEY: the job summary says the discovery did not finish" summary_says "### Evidence Discovery Did Not Finish"
  if summary_says "no evidence bundle" || summary_says "### No Evidence To Review" || summary_says "To generate evidence bundles"; then
    fail "$JOURNEY: the job summary says no bundle was there, which nothing established"
  else
    pass "$JOURNEY: the job summary does not say that no bundle was there"
  fi
  check "$JOURNEY: the only thing the job summary says about a review is that there was none" summary_claims_no_review
  if summary_says "Passed"; then fail "$JOURNEY: the job summary says Passed"; else pass "$JOURNEY: the job summary never says Passed"; fi
  expect_run sandbox-verdict
  expect_outcome sandbox-verdict failure
  expect_action failure

  # The same without a sandbox command: not the hint for a repository that has no evidence yet.
  new_journey discovery-does-not-finish
  put_bundle warning "$J/ws/.assay/evidence/w.tar.gz"
  simulate "$CLI_DIR" '{"fail_on": "error", "evidence_mode": "typo"}' "$PULL_REQUEST" || return 0
  expect_outcome discover failure
  check "$JOURNEY: the job summary says the discovery did not finish" summary_says "### Evidence Discovery Did Not Finish"
  if summary_says "### No Evidence Bundles Found" || summary_says "To generate evidence bundles"; then
    fail "$JOURNEY: the job summary reads as a repository that has not set up evidence yet"
  else
    pass "$JOURNEY: the job summary does not read as a repository without evidence"
  fi
  expect_action failure

  # Control: a discovery that finished and found nothing still gets that hint.
  new_journey discovery-finds-nothing
  simulate "$CLI_DIR" '{"fail_on": "error"}' "$PULL_REQUEST" || return 0
  expect_outcome discover success
  check "$JOURNEY: the job summary gives the setup hint" summary_says "### No Evidence Bundles Found"
  if summary_says "Did Not Finish"; then
    fail "$JOURNEY: the job summary says the discovery did not finish"
  else
    pass "$JOURNEY: the job summary does not say the discovery did not finish"
  fi
  expect_action success
}

# The upload to code scanning fails (no security-events permission, code scanning switched off). The reports
# artifact is then the only place the reports are, so it is still uploaded: after a failed sandbox command, and
# without one.
journey_reports_artifact_after_a_failed_upload() {
  local upload_fails='{"upload-sarif": {"outcome": "failure"}}'
  new_journey sandbox-fails-and-sarif-upload-fails
  simulate "$CLI_DIR" '{"sandbox-command": "exit 3", "fail_on": "error"}' "$PULL_REQUEST" "$upload_fails" || return 0
  expect_outcome upload-sarif failure
  expect_run "Upload reports artifact"
  check "$JOURNEY: the reports artifact holds the SARIF report and the evidence index" test \
    "$(step_field "Upload reports artifact" '[.files[]? | select(. == "lint.sarif" or . == "evidence-index.json")] | length')" = "2"
  expect_run sandbox-verdict
  expect_outcome sandbox-verdict failure
  expect_action failure

  new_journey sarif-upload-fails
  put_bundle warning "$J/ws/.assay/evidence/w.tar.gz"
  simulate "$CLI_DIR" "$(jq -c '. + {fail_on: "error"}' <<<"$REVIEW")" "$PULL_REQUEST" "$upload_fails" || return 0
  expect_outcome process success
  expect_outcome upload-sarif failure
  expect_run "Upload reports artifact"
  expect_action failure

  # The same for the upload of the pack findings. The stand-in CLI has no packs, so this part needs a released CLI.
  [[ "$CLI_KIND" == "released" ]] || return 0
  new_journey pack-sarif-upload-fails
  put_bundle clean "$J/ws/.assay/evidence/c.tar.gz"
  cp "$FIXTURES/failing-pack.yaml" "$J/ws/failing-pack.yaml"
  simulate "$CLI_DIR" "$(jq -c '. + {fail_on: "none", pack: "./failing-pack.yaml"}' <<<"$REVIEW")" "$PULL_REQUEST" \
    '{"upload-pack-sarif": {"outcome": "failure"}}' || return 0
  expect_outcome pack-lint success
  expect_outcome upload-sarif success
  expect_outcome upload-pack-sarif failure
  expect_run "Upload reports artifact"
  check "$JOURNEY: the reports artifact holds the pack report that was not uploaded" test \
    "$(step_field "Upload reports artifact" '[.files[]? | select(. == "pack-code-scanning.sarif")] | length')" = "1"
  expect_action failure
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
  simulate "$CLI_DIR" "$(jq -c '. + {fail_on: "warn"}' <<<"$REVIEW")" \
    "$(jq -c '. + {run_id: "4242", run_attempt: "3"}' <<<"$PULL_REQUEST")" || return 0

  expect_outcome process failure
  check "$JOURNEY: the review step failed on its gate" test "$(step_field process .outputs.gate_failed)" = "true"
  expect_action failure
  expect_run find-comment "Post or update PR comment"
  local body
  body="$(step_field "Post or update PR comment" .with.body)"
  check "$JOURNEY: the comment carries the marker the next run finds it by" grep -Fq "<!-- assay-report -->" <<<"$body"
  check "$JOURNEY: the comment carries the CLI's warning count" grep -Fq "| Warnings | ${counts#* } |" <<<"$body"
  check "$JOURNEY: the comment carries the CLI's error count" grep -Fq "| Errors | ${counts% *} |" <<<"$body"
  check "$JOURNEY: the comment says the job failed on fail_on: warn" grep -Fq 'fail_on: warn' <<<"$body"
  # A rerun keeps the run id. The link names the attempt, so the comment shows which attempt wrote it.
  check "$JOURNEY: the comment links the attempt of the run that wrote it" grep -Fq "/actions/runs/4242/attempts/3)" <<<"$body"
  # The surfaces that already followed a failed gate still do.
  expect_run upload-sarif "Upload reports artifact"
  check "$JOURNEY: the job summary says Failed" summary_says "**Status:** Failed"
}

# A finding at info level fails the job at fail_on: info, with no error and no warning to count. The pull request
# still gets its comment, and the comment says what the job failed on.
journey_gate_failure_at_info_posts_comment() {
  local cli_dir=$CLI_DIR kind=info counts infos
  # No fixture of a released CLI has an info finding without a warning beside it: see the variants above.
  if [[ "$CLI_KIND" == "released" ]]; then
    cli_dir="$WORK/cli-info-finding"
    kind=clean
  fi
  new_journey gate-failure-at-info-posts-comment
  put_bundle "$kind" "$J/ws/.assay/evidence/i.tar.gz"
  counts="$(lint_counts "$J/ws/.assay/evidence/i.tar.gz" "$cli_dir" || true)"
  infos="$(lint_infos "$J/ws/.assay/evidence/i.tar.gz" "$cli_dir" || true)"
  if [[ "$counts" != "0 0" || ! "$infos" =~ ^[1-9][0-9]*$ ]]; then
    fail "$JOURNEY: the bundle gives '$counts' and '$infos' info finding(s) with this CLI, so nothing below discriminates"
    return 0
  fi
  pass "$JOURNEY: the CLI reports $infos info finding(s), no warning and no error on the bundle (control)"
  simulate "$cli_dir" "$(jq -c '. + {fail_on: "info"}' <<<"$REVIEW")" "$PULL_REQUEST" || return 0
  expect_outcome process failure
  check "$JOURNEY: the review step failed on its gate" test "$(step_field process .outputs.gate_failed)" = "true"
  expect_output findings_error 0
  expect_output findings_warn 0
  expect_action failure
  expect_run find-comment "Post or update PR comment"
  local body
  body="$(step_field "Post or update PR comment" .with.body)"
  check "$JOURNEY: the comment says the job failed on fail_on: info" grep -Fq 'fail_on: info' <<<"$body"
  check "$JOURNEY: the comment carries the CLI's count of info findings" grep -Fq "info: $infos" <<<"$body"

  # Control: the same bundle below the gate. The job passes, and a pull request without a comment gets none.
  new_journey no-comment-for-info-below-the-gate
  put_bundle "$kind" "$J/ws/.assay/evidence/i.tar.gz"
  simulate "$cli_dir" "$(jq -c '. + {fail_on: "warn"}' <<<"$REVIEW")" "$PULL_REQUEST" || return 0
  expect_action success
  expect_run find-comment
  expect_no_run "Post or update PR comment"
}

# A comment an earlier run left is brought up to date, also by a run that has nothing to report. Without that, a
# pull request that recovered keeps saying that its sandbox command failed.
journey_existing_comment_is_updated() {
  # The comment of an earlier run, with the link an earlier version of the action wrote.
  local existing='{"find-comment": {"outputs": {"comment-id": "999", "comment-body": "<!-- assay-report -->\n[Job Summary](https://github.example/example/consumer/actions/runs/7)."}}}' body
  new_journey comment-is-updated-after-recovery
  simulate "$WORK/cli-clean-bundle" '{"sandbox-command": "true", "fail_on": "error"}' "$PULL_REQUEST" "$existing" || return 0
  expect_output findings_error 0
  expect_output findings_warn 0
  expect_action success
  expect_run find-comment "Post or update PR comment"
  check "$JOURNEY: the step updates the comment the earlier run left" test \
    "$(step_field "Post or update PR comment" '.with["comment-id"]')" = "999"
  body="$(step_field "Post or update PR comment" .with.body)"
  check "$JOURNEY: the comment carries this run's counts" grep -Fq "| Warnings | 0 |" <<<"$body"
  if grep -Fq "Sandbox command failed" <<<"$body" || grep -Fq "Gate failed" <<<"$body"; then
    fail "$JOURNEY: the comment of a run that passed reports a failure"
  else
    pass "$JOURNEY: the comment of a run that passed reports no failure"
  fi

  # The same for a review without a sandbox command, after findings that are gone.
  new_journey comment-is-updated-when-findings-are-gone
  put_bundle clean "$J/ws/.assay/evidence/c.tar.gz"
  simulate "$CLI_DIR" "$(jq -c '. + {fail_on: "warn"}' <<<"$REVIEW")" "$PULL_REQUEST" "$existing" || return 0
  expect_action success
  expect_run "Post or update PR comment"
  check "$JOURNEY: the step updates the comment the earlier run left" test \
    "$(step_field "Post or update PR comment" '.with["comment-id"]')" = "999"

  # Where an earlier comment is not touched: a review that did not complete has no counts to put in it.
  new_journey comment-is-not-updated-when-review-did-not-complete
  put_bundle unverifiable "$J/ws/.assay/evidence/u.tar.gz"
  simulate "$CLI_DIR" "$(jq -c '. + {fail_on: "warn"}' <<<"$REVIEW")" "$PULL_REQUEST" "$existing" || return 0
  expect_outcome process failure
  expect_no_run find-comment "Post or update PR comment"
}

# One comment is shared by every job of a run that uses the action. A job with nothing to report does not
# overwrite what another job of the same run wrote: that may be the report of a failure. The comment the second
# job finds here is the one the action itself wrote in the first, so the two agree on what "this run" looks like.
journey_comment_of_the_same_run_is_left_alone() {
  local this_run later_attempt written
  this_run="$(jq -c '. + {run_id: "4242", run_attempt: "3"}' <<<"$PULL_REQUEST")"
  later_attempt="$(jq -c '. + {run_id: "4242", run_attempt: "4"}' <<<"$PULL_REQUEST")"

  new_journey same-run-first-job-fails-its-gate
  put_bundle warning "$J/ws/.assay/evidence/w.tar.gz"
  simulate "$CLI_DIR" "$(jq -c '. + {fail_on: "warn"}' <<<"$REVIEW")" "$this_run" || return 0
  expect_action failure
  expect_run "Post or update PR comment"
  written="$(jq -c '{"find-comment": {outputs: {"comment-id": "999",
    "comment-body": (.steps[] | select(.name == "Post or update PR comment") | .with.body)}}}' "$R")"
  check "$JOURNEY: the comment it wrote reports the failed gate (control)" grep -Fq "Gate failed" <<<"$written"

  new_journey same-run-clean-job-leaves-the-comment
  put_bundle clean "$J/ws/.assay/evidence/c.tar.gz"
  simulate "$CLI_DIR" "$(jq -c '. + {fail_on: "warn"}' <<<"$REVIEW")" "$this_run" "$written" || return 0
  expect_action success
  expect_run find-comment
  expect_no_run "Post or update PR comment"

  # A job of the same run that has something to report still writes, as it did before.
  new_journey same-run-job-with-a-warning-writes
  put_bundle warning "$J/ws/.assay/evidence/w.tar.gz"
  simulate "$CLI_DIR" "$(jq -c '. + {fail_on: "error"}' <<<"$REVIEW")" "$this_run" "$written" || return 0
  expect_action success
  expect_run "Post or update PR comment"

  # A later attempt of the same run is a later run: its clean job brings the comment up to date.
  new_journey later-attempt-clean-job-updates-the-comment
  put_bundle clean "$J/ws/.assay/evidence/c.tar.gz"
  simulate "$CLI_DIR" "$(jq -c '. + {fail_on: "warn"}' <<<"$REVIEW")" "$later_attempt" "$written" || return 0
  expect_action success
  expect_run "Post or update PR comment"
  check "$JOURNEY: the step updates the comment the earlier attempt left" test \
    "$(step_field "Post or update PR comment" '.with["comment-id"]')" = "999"
  if grep -Fq "Gate failed" <<<"$(step_field "Post or update PR comment" .with.body)"; then
    fail "$JOURNEY: the comment of an attempt that passed reports a failed gate"
  else
    pass "$JOURNEY: the comment of an attempt that passed reports no failed gate"
  fi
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
  journey_earlier_workspace_copy_is_not_this_runs
  journey_sandbox_writes_no_bundle_beside_another_bundle
  journey_discovery_that_did_not_finish
  journey_reports_artifact_after_a_failed_upload
  journey_gate_failure_posts_comment
  journey_gate_failure_at_info_posts_comment
  journey_existing_comment_is_updated
  journey_comment_of_the_same_run_is_left_alone
  journey_comment_controls
)
# The stand-in's bundle is a list of findings: only a released CLI has something to measure here.
if [[ "$CLI_KIND" == "released" ]]; then JOURNEYS+=(journey_sandbox_bundle_names_only_the_shell); fi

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
  # Exit 4 is explained as a violation of the policy again, which a dry run does not look for.
  mutation exit-4-is-called-an-unauthorized-action \
    's = step.("sandbox-governance"); s["run"] = swap.(s["run"], %q{exited $SANDBOX_EXIT. The sandbox}, %q{exited $SANDBOX_EXIT. It allowed and logged an unauthorized action. The sandbox})' \
    journey_sandbox_exits_4 "the failing step calls exit 4 an unauthorized action"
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
  # A gate that failed at fail_on: info has no error and no warning: without the gate itself as a reason, no comment.
  mutation no-comment-for-a-gate-failure-at-info \
    'c = step.("Post or update PR comment"); c["if"] = swap.(c["if"], %Q{steps.process.outputs.findings_warn != \x270\x27 || steps.process.outputs.gate_failed == \x27true\x27}, %Q{steps.process.outputs.findings_warn != \x270\x27})' \
    journey_gate_failure_at_info_posts_comment "gate-failure-at-info-posts-comment: the step 'Post or update PR comment' runs"
  mutation comment-does-not-say-what-the-gate-failed-on \
    'c = step.("Post or update PR comment"); c["with"]["body"] = c["with"]["body"].lines.reject { |line| line.include?("Gate failed") }.join' \
    journey_gate_failure_at_info_posts_comment "the comment says the job failed on fail_on: info"
  # A rerun keeps the run id: a link without the attempt does not say which attempt wrote the comment.
  mutation comment-links-the-run-without-the-attempt \
    'c = step.("Post or update PR comment"); c["with"]["body"] = swap.(c["with"]["body"], "/attempts/${{ github.run_attempt }}", "")' \
    journey_gate_failure_posts_comment "the comment links the attempt of the run that wrote it"

  # --- a comment an earlier run left ---
  # It is left as it is by a run that has nothing to report: the pull request keeps the older run's result.
  mutation earlier-comment-is-not-updated \
    'c = step.("Post or update PR comment"); c["if"] = swap.(c["if"], %Q{steps.find-comment.outputs.comment-id != \x27\x27}, "false")' \
    journey_existing_comment_is_updated "comment-is-updated-after-recovery: the step 'Post or update PR comment' runs"
  # The other way round: a comment on every run, also a clean one on a pull request that has none.
  mutation comment-is-always-written \
    'c = step.("Post or update PR comment"); c["if"] = swap.(c["if"], %Q{(steps.find-comment.outputs.comment-id != \x27\x27 && }, "(true || ")' \
    journey_comment_controls "no-comment-without-findings: the step 'Post or update PR comment' does not run"
  # A job with nothing to report overwrites the comment another job of the same run wrote.
  mutation clean-job-overwrites-the-comment-of-its-own-run \
    'c = step.("Post or update PR comment"); c["if"] = swap.(c["if"], %Q{ && !contains(steps.find-comment.outputs.comment-body, format(\x27/actions/runs/{0}/attempts/{1})\x27, github.run_id, github.run_attempt))}, "")' \
    journey_comment_of_the_same_run_is_left_alone "same-run-clean-job-leaves-the-comment: the step 'Post or update PR comment' does not run"
  # The link in the comment and the link the condition looks for drift apart: every comment reads as an earlier run's.
  mutation comment-link-and-condition-disagree \
    'c = step.("Post or update PR comment"); c["with"]["body"] = swap.(c["with"]["body"], "/attempts/${{ github.run_attempt }})", "/attempt/${{ github.run_attempt }})")' \
    journey_comment_of_the_same_run_is_left_alone "same-run-clean-job-leaves-the-comment: the step 'Post or update PR comment' does not run"

  # --- what the run says is true of this run ---
  # The copy an earlier use staged in the workspace stays, and the pattern of this run finds it.
  mutation earlier-workspace-copy-is-kept \
    's = step.("sandbox-governance"); s["run"] = s["run"].lines.reject { |line| line.include?("unstage-sandbox") }.join' \
    journey_earlier_workspace_copy_is_not_this_runs "the evidence index is empty"
  # A discovery that did not say what it found is read as one that found nothing.
  mutation unfinished-discovery-reads-as-no-bundle \
    's = step.("Write Job Summary"); s["env"]["FOUND"] = %Q{${{ steps.discover.outputs.found || \x27false\x27 }}}' \
    journey_discovery_that_did_not_finish "sandbox-fails-and-discovery-does-not-finish: the job summary says the discovery did not finish"
  # The sandbox step says again what the steps after it will do with the bundle, which it cannot know.
  mutation sandbox-step-promises-a-review \
    's = step.("sandbox-governance"); s["run"] = swap.(s["run"], "The sandbox wrote an evidence bundle.", "The sandbox wrote an evidence bundle, which this run reviews.")' \
    journey_discovery_that_did_not_finish "the only thing the job summary says about a review is that there was none"
  # A failed upload to code scanning takes the reports artifact with it again.
  mutation reports-artifact-needs-the-sarif-upload \
    'a = step.("Upload reports artifact"); a["if"] = swap.(a["if"], %Q{ || steps.upload-sarif.outcome == \x27failure\x27}, "")' \
    journey_reports_artifact_after_a_failed_upload "sandbox-fails-and-sarif-upload-fails: the step 'Upload reports artifact' runs"

  # --- one gate, and it is fail_on ---
  mutation review-does-not-gate \
    's = step.("process"); s["run"] = swap.(s["run"], %q{--format json --fail-on "$FAIL_ON"}, %q{--format json --fail-on none})' \
    journey_one_gate_decides "one-gate-decides-at-error: the action ends in failure"
  mutation review-gates-at-error-whatever-fail-on-says \
    's = step.("process"); s["run"] = swap.(s["run"], %q{--format json --fail-on "$FAIL_ON"}, %q{--format json --fail-on error})' \
    journey_one_gate_decides "one-gate-decides-at-none: the action ends in success"
}

if [[ "$failed" -gt 0 ]]; then
  echo "$failed check(s) failed" >&2
  exit 1
fi
echo "all journeys passed with the stand-in CLI, and every mutation turns its journey red"
