#!/usr/bin/env ruby
# frozen_string_literal: true

# A local reading of how a GitHub runner executes this composite action.
#
# It reads action.yml as a document and walks runs.steps in order. For each step it evaluates the
# `if:` expression, renders `env:` and `with:`, runs a `run:` script with bash, reads the step's
# GITHUB_OUTPUT, and records the outcome. A `uses:` step is not executed: its rendered `with:` is
# recorded and its outcome is the one the scenario names (success when it names none).
#
# What it models, because the contracts that use it depend on these rules:
#   - A condition without a status function is `success() && (<condition>)`.
#   - In a composite action, success() and failure() read the result of the action so far.
#   - `continue-on-error: true` keeps a failed step from failing the action, and
#     `steps.<id>.outcome` still says "failure".
#   - `==` and `!=` are GitHub's loose comparison: values of different types are compared as
#     numbers (null and '' are 0), strings without regard to case.
#   - `shell: bash` is `bash --noprofile --norc -e -o pipefail <script>`.
#   - A step's outputs are read from its GITHUB_OUTPUT also when the step fails.
#
# What it refuses: a construct it does not model stops the simulation with exit 2 (an unknown
# step key, another shell, an unknown function or operator, an input or step id the document does
# not declare, an expression inside `run:`, `env:` on a `uses:` step), so something this file
# cannot read is never read as a pass. An expression is checked whole before it is evaluated:
# the side of `||` or `&&` that a runner skips has to be readable too.
#
# The hosted runner is the authority. The journey jobs in .github/workflows/action-sanity.yml run
# scenarios like these on one. This file exists so that every scenario, and every mutation of
# action.yml, can be run without one.
#
# Usage: ruby scripts/composite_action_sim.rb <action.yml> <scenario.json> <output dir>
# Writes <output dir>/report.json. Exit 0 when the simulation completed, whatever the action's
# result was; exit 2 when it could not be completed.

require "fileutils"
require "json"
require "yaml"

class Unmodelled < StandardError; end

# GitHub Actions expressions, for the part of the language action.yml uses.
module Expression
  Token = Struct.new(:type, :value)
  STATUS_FUNCTIONS = %w[success failure always cancelled].freeze
  MODELLED_FUNCTIONS = (STATUS_FUNCTIONS + %w[format contains]).freeze
  OPERATORS = /\A(\|\||&&|==|!=|<=|>=|[!(),.\[\]<>])/
  JSON_NUMBER = /\A-?(0|[1-9]\d*)(\.\d+)?([eE][+-]?\d+)?\z/

  module_function

  def tokenize(source)
    tokens = []
    index = 0
    while index < source.length
      rest = source[index..]
      if rest.match?(/\A\s/)
        index += 1
      elsif rest.start_with?("'")
        text, consumed = read_string(rest, source)
        tokens << Token.new(:string, text)
        index += consumed
      elsif (match = rest.match(OPERATORS))
        tokens << Token.new(:op, match[1])
        index += match[1].length
      elsif (match = rest.match(/\A\d+(\.\d+)?/))
        tokens << Token.new(:number, match[0].include?(".") ? match[0].to_f : match[0].to_i)
        index += match[0].length
      elsif (match = rest.match(/\A[A-Za-z_][A-Za-z0-9_-]*/))
        tokens << Token.new(:name, match[0])
        index += match[0].length
      else
        raise Unmodelled, "unexpected character #{rest[0].inspect} in expression: #{source.strip}"
      end
    end
    tokens
  end

  # A single-quoted string; '' inside it is one quote. Returns the text and the characters read.
  def read_string(rest, source)
    text = +""
    index = 1
    loop do
      raise Unmodelled, "unterminated string in expression: #{source.strip}" if index >= rest.length

      if rest[index] == "'"
        return [text, index + 1] unless rest[index + 1] == "'"

        text << "'"
        index += 2
      else
        text << rest[index]
        index += 1
      end
    end
  end

  def parse(source)
    tokens = tokenize(source)
    raise Unmodelled, "empty expression" if tokens.empty?

    node, rest = parse_or(tokens)
    raise Unmodelled, "unexpected #{rest.first.value.inspect} in expression: #{source.strip}" unless rest.empty?

    node
  end

  def parse_or(tokens)
    left, tokens = parse_and(tokens)
    while op?(tokens, "||")
      right, tokens = parse_and(tokens[1..])
      left = [:or, left, right]
    end
    [left, tokens]
  end

  def parse_and(tokens)
    left, tokens = parse_equality(tokens)
    while op?(tokens, "&&")
      right, tokens = parse_equality(tokens[1..])
      left = [:and, left, right]
    end
    [left, tokens]
  end

  def parse_equality(tokens)
    left, tokens = parse_unary(tokens)
    while op?(tokens, "==") || op?(tokens, "!=")
      kind = tokens.first.value == "==" ? :eq : :ne
      right, tokens = parse_unary(tokens[1..])
      left = [kind, left, right]
    end
    raise Unmodelled, "operator #{tokens.first.value}" if %w[< <= > >=].any? { |sign| op?(tokens, sign) }

    [left, tokens]
  end

  def parse_unary(tokens)
    if op?(tokens, "!")
      node, tokens = parse_unary(tokens[1..])
      return [[:not, node], tokens]
    end
    parse_primary(tokens)
  end

  def parse_primary(tokens)
    token = tokens.first
    raise Unmodelled, "expression ends where a value is expected" if token.nil?

    if op?(tokens, "(")
      node, tokens = parse_or(tokens[1..])
      raise Unmodelled, "missing )" unless op?(tokens, ")")

      return [node, tokens[1..]]
    end
    return [[:literal, token.value], tokens[1..]] if %i[string number].include?(token.type)
    raise Unmodelled, "unexpected #{token.value.inspect}" unless token.type == :name

    tokens = tokens[1..]
    return parse_call(token.value, tokens[1..]) if op?(tokens, "(")
    return [[:literal, { "true" => true, "false" => false, "null" => nil }.fetch(token.value)], tokens] if
      %w[true false null].include?(token.value)

    node = [:context, token.value]
    while op?(tokens, ".")
      name = tokens[1]
      raise Unmodelled, "a property name must follow '.'" unless name && name.type == :name

      node = [:property, node, name.value]
      tokens = tokens[2..]
    end
    raise Unmodelled, "index access with []" if op?(tokens, "[")

    [node, tokens]
  end

  def parse_call(name, tokens)
    arguments = []
    until op?(tokens, ")")
      raise Unmodelled, "unterminated call to #{name}" if tokens.empty?

      argument, tokens = parse_or(tokens)
      arguments << argument
      tokens = tokens[1..] if op?(tokens, ",")
    end
    [[:call, name, arguments], tokens[1..]]
  end

  def op?(tokens, sign)
    token = tokens.first
    !token.nil? && token.type == :op && token.value == sign
  end

  def status_function?(node)
    case node[0]
    when :call then STATUS_FUNCTIONS.include?(node[1].downcase) || node[2].any? { |argument| status_function?(argument) }
    when :and, :or, :eq, :ne then status_function?(node[1]) || status_function?(node[2])
    when :not, :property then status_function?(node[1])
    else false
    end
  end

  # Everything an expression names has to be something this file can read, on both sides of ||
  # and &&. evaluate() stops at the side that decides, as a runner does; without this walk a
  # journey could pass on an expression whose other side this file cannot read.
  def validate(node, scope)
    case node[0]
    when :literal then nil
    when :context
      raise Unmodelled, "context #{node[1]}" unless scope.fetch("contexts").key?(node[1])
    when :property
      check_declared(node, scope)
      validate(node[1], scope)
    when :not then validate(node[1], scope)
    when :and, :or, :eq, :ne
      validate(node[1], scope)
      validate(node[2], scope)
    when :call
      raise Unmodelled, "function #{node[1]}()" unless MODELLED_FUNCTIONS.include?(node[1].downcase)

      node[2].each { |argument| validate(argument, scope) }
    else raise Unmodelled, "node #{node[0]}"
    end
  end

  # Stricter than a runner, which reads an undeclared input or an unknown step as null: here a
  # misspelt name stops the run instead of quietly evaluating to nothing.
  def check_declared(node, scope)
    base, name = node[1], node[2]
    if base == [:context, "inputs"] && !scope.fetch("inputs").include?(name)
      raise Unmodelled, "inputs.#{name} is not an input the action declares"
    end
    return unless base == [:context, "steps"] && !scope.fetch("step_ids").include?(name)

    raise Unmodelled, "steps.#{name} names no step of the action"
  end

  # scope: "contexts" (name => value), "status" (result of the action so far), "inputs" and
  # "step_ids" (what the document declares).
  def evaluate(node, scope)
    case node[0]
    when :literal then node[1]
    when :context
      scope.fetch("contexts").fetch(node[1]) { raise Unmodelled, "context #{node[1]}" }
    when :property then property(node, scope)
    when :not then !truthy?(evaluate(node[1], scope))
    when :and
      left = evaluate(node[1], scope)
      truthy?(left) ? evaluate(node[2], scope) : left
    when :or
      left = evaluate(node[1], scope)
      truthy?(left) ? left : evaluate(node[2], scope)
    when :eq then loose_equal?(evaluate(node[1], scope), evaluate(node[2], scope))
    when :ne then !loose_equal?(evaluate(node[1], scope), evaluate(node[2], scope))
    when :call then call(node[1].downcase, node[2].map { |argument| evaluate(argument, scope) }, scope)
    else raise Unmodelled, "node #{node[0]}"
    end
  end

  def property(node, scope)
    check_declared(node, scope)
    value = evaluate(node[1], scope)
    value.is_a?(Hash) ? value[node[2]] : nil
  end

  def call(name, arguments, scope)
    case name
    when "success" then scope.fetch("status") == "success"
    when "failure" then scope.fetch("status") == "failure"
    when "always" then true
    when "cancelled" then false
    when "format"
      template = render(arguments.first)
      template.gsub(/\{\{|\}\}|\{(\d+)\}/) do |found|
        next found[0] if %w[{{ }}].include?(found)

        position = Regexp.last_match(1).to_i + 1
        raise Unmodelled, "format() has no argument #{position - 1}" if position >= arguments.length

        render(arguments[position])
      end
    when "contains"
      # For text: is the second argument a part of the first, without regard to case. A runner
      # also searches arrays; this file does not.
      raise Unmodelled, "contains() takes two arguments" unless arguments.length == 2
      raise Unmodelled, "contains() on an array or object" if arguments.any? { |value| value.is_a?(Array) || value.is_a?(Hash) }

      render(arguments[0]).downcase.include?(render(arguments[1]).downcase)
    else raise Unmodelled, "function #{name}()"
    end
  end

  def truthy?(value)
    !(value.nil? || value == false || value == "" || (value.is_a?(Numeric) && (value.zero? || (value.is_a?(Float) && value.nan?))))
  end

  def number(value)
    case value
    when nil, false then 0
    when true then 1
    when Numeric then value
    when String
      text = value.strip
      return 0 if text.empty?

      text.match?(JSON_NUMBER) ? text.to_f : Float::NAN
    else Float::NAN
    end
  end

  def loose_equal?(left, right)
    return left.casecmp?(right) == true if left.is_a?(String) && right.is_a?(String)
    return true if left.nil? && right.nil?
    return left == right if [left, right].all? { |value| [true, false].include?(value) }

    left, right = number(left), number(right)
    return false if [left, right].any? { |value| value.is_a?(Float) && value.nan? }

    left == right
  end

  def render(value)
    case value
    when nil then ""
    when true then "true"
    when false then "false"
    when Float then value == value.to_i ? value.to_i.to_s : value.to_s
    when Hash, Array then raise Unmodelled, "an object rendered as text"
    else value.to_s
    end
  end

  # An `if:`: a bare expression, or one ${{ }} around the whole of it.
  def condition(source, scope)
    text = source.to_s.strip
    if (match = text.match(/\A\$\{\{(.*)\}\}\z/m)) && !match[1].include?("${{")
      text = match[1]
    end
    raise Unmodelled, "an if: that mixes text and ${{ }}: #{text}" if text.include?("${{")

    node = parse(text)
    validate(node, scope)
    node = [:and, [:call, "success", []], node] unless status_function?(node)
    truthy?(evaluate(node, scope))
  end

  # A string of an env: or with: block: every ${{ }} in it replaced by its value as text.
  def interpolate(value, scope)
    text = value.is_a?(String) ? value : render(value)
    out = +""
    index = 0
    while (start = text.index("${{", index))
      out << text[index...start]
      stop = start + 3
      in_string = false
      loop do
        raise Unmodelled, "unterminated ${{ in: #{text}" if stop >= text.length

        if text[stop] == "'"
          in_string = !in_string
        elsif !in_string && text[stop, 2] == "}}"
          break
        end
        stop += 1
      end
      node = parse(text[start + 3...stop])
      validate(node, scope)
      out << render(evaluate(node, scope))
      index = stop + 2
    end
    out << text[index..]
  end
end

module CompositeActionSim
  KNOWN_STEP_KEYS = %w[name id if shell env run uses with continue-on-error].freeze
  STEP_TIMEOUT_SECONDS = 180

  module_function

  def deep_merge(base, extra)
    base.merge(extra) do |_key, old, new|
      old.is_a?(Hash) && new.is_a?(Hash) ? deep_merge(old, new) : new
    end
  end

  # name=value lines, and name<<DELIMITER blocks. The last value written for a name wins.
  def read_outputs(path)
    outputs = {}
    lines = File.exist?(path) ? File.read(path, encoding: "UTF-8").lines(chomp: true) : []
    until lines.empty?
      line = lines.shift
      if (match = line.match(/\A([^=<]+)<<(.+)\z/))
        body = []
        body << lines.shift until lines.empty? || lines.first == match[2]
        raise Unmodelled, "unterminated multi-line output #{match[1]}" if lines.empty?

        lines.shift
        outputs[match[1]] = body.join("\n")
      elsif (match = line.match(/\A([^=]+)=(.*)\z/))
        outputs[match[1]] = match[2]
      elsif !line.empty?
        raise Unmodelled, "a GITHUB_OUTPUT line that is neither name=value nor name<<DELIMITER: #{line}"
      end
    end
    outputs
  end

  def find_bash(path_dirs)
    path_dirs.each do |dir|
      candidate = File.join(dir, "bash")
      return candidate if File.executable?(candidate) && !File.directory?(candidate)
    end
    raise Unmodelled, "no bash on the scenario PATH"
  end

  def run_script(script, env, workspace, log)
    # In a process group of its own, so that a step that runs out of time is stopped together with
    # what it started.
    pid = Process.spawn(env, find_bash(env.fetch("PATH").split(":")), "--noprofile", "--norc", "-e", "-o", "pipefail", script,
                        pgroup: true, chdir: workspace, unsetenv_others: true, in: File::NULL, out: log, err: %i[child out])
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + STEP_TIMEOUT_SECONDS
    loop do
      _, status = Process.wait2(pid, Process::WNOHANG)
      return status.success? ? "success" : "failure" if status

      if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        [-pid, pid].each do |target|
          Process.kill("KILL", target)
        rescue Errno::ESRCH, Errno::EPERM
          # Already gone, or a group that holds nothing but a process that has exited.
          nil
        end
        Process.wait(pid)
        raise Unmodelled, "a step ran longer than #{STEP_TIMEOUT_SECONDS}s"
      end
      sleep 0.02
    end
  end

  def files_under(path)
    return [] unless File.directory?(path)

    Dir.glob("**/*", File::FNM_DOTMATCH, base: path).select { |entry| File.file?(File.join(path, entry)) }.sort
  end

  def run(action_path, scenario_path, out_dir)
    action = YAML.safe_load_file(action_path, aliases: false)
    raise Unmodelled, "not a composite action" unless action.dig("runs", "using") == "composite"

    scenario = JSON.parse(File.read(scenario_path, encoding: "UTF-8"))
    steps = action.fetch("runs").fetch("steps")
    declared = action.fetch("inputs")
    undeclared = scenario.fetch("inputs", {}).keys - declared.keys
    raise Unmodelled, "the scenario sets inputs the action does not declare: #{undeclared.join(", ")}" unless undeclared.empty?

    inputs = declared.to_h { |name, spec| [name, scenario.fetch("inputs", {}).fetch(name, spec["default"]).to_s] }
    step_ids = steps.map { |step| step["id"] }.compact
    repeated = step_ids.find { |id| step_ids.count(id) > 1 }
    raise Unmodelled, "step id #{repeated} is used twice" if repeated

    workspace = scenario.fetch("workspace")
    temp = scenario.fetch("temp")
    # GITHUB_ACTION_PATH: where the action's own scripts are. A scenario names it when the document
    # under test is a copy outside the repository.
    action_dir = scenario.fetch("action_dir") { File.dirname(File.expand_path(action_path)) }
    path_dirs = scenario.fetch("path").dup
    %w[scripts logs files].each { |dir| FileUtils.mkdir_p(File.join(out_dir, dir)) }
    summary = File.join(out_dir, "summary.md")
    File.write(summary, "")

    github = deep_merge({
      "event_name" => "push", "repository" => "example/consumer", "ref" => "refs/heads/feature",
      "sha" => "0" * 40, "run_id" => "1", "run_attempt" => "1", "server_url" => "https://github.example", "workflow" => "ci",
      "job" => "review", "base_ref" => "", "workspace" => workspace, "action_path" => action_dir,
      "event" => { "repository" => { "default_branch" => "main" } }
    }, scenario.fetch("github", {}))
    runner = { "os" => "Linux", "temp" => temp }

    status = "success"
    results = {}
    records = []
    steps.each_with_index do |step, index|
      unknown = step.keys - KNOWN_STEP_KEYS
      raise Unmodelled, "step #{index} has keys this file does not model: #{unknown.join(", ")}" unless unknown.empty?
      raise Unmodelled, "step #{index} has neither run: nor uses:" unless step.key?("run") ^ step.key?("uses")
      raise Unmodelled, "step #{index}: continue-on-error is not a literal" unless [nil, true, false].include?(step["continue-on-error"])
      # A runner fills in ${{ }} inside a script before it runs it, and passes env: to an action.
      # This file does neither, so it does not run a document that asks for it.
      raise Unmodelled, "step #{index}: an expression inside run:" if step["run"].to_s.include?("${{")
      raise Unmodelled, "step #{index}: env: on a uses: step" if step.key?("uses") && step.key?("env")

      label = step["id"] || step["name"] || "step-#{index}"
      scope = {
        "contexts" => { "inputs" => inputs, "steps" => results, "github" => github.merge("action_status" => status), "runner" => runner },
        "status" => status, "inputs" => inputs.keys, "step_ids" => step_ids
      }
      runs = step.key?("if") ? Expression.condition(step["if"], scope) : status == "success"
      record = { "index" => index, "id" => step["id"], "name" => step["name"], "kind" => step.key?("run") ? "run" : "uses", "ran" => runs }
      outputs = {}
      if !runs
        outcome = "skipped"
      elsif step.key?("run")
        raise Unmodelled, "step #{label}: shell #{step["shell"].inspect}" unless step["shell"] == "bash"

        slug = format("%02d-%s", index, label.gsub(/[^A-Za-z0-9]+/, "-"))
        script = File.join(out_dir, "scripts", "#{slug}.sh")
        File.write(script, step["run"])
        files = %w[output summary path env].to_h { |kind| [kind, File.join(out_dir, "files", "#{slug}.#{kind}")] }
        files.each_value { |file| File.write(file, "") }
        env = {
          "PATH" => path_dirs.join(":"), "HOME" => scenario.fetch("home"), "GITHUB_ACTIONS" => "true", "CI" => "true",
          "GITHUB_OUTPUT" => files["output"], "GITHUB_STEP_SUMMARY" => files["summary"], "GITHUB_PATH" => files["path"],
          "GITHUB_ENV" => files["env"], "GITHUB_ACTION_PATH" => action_dir, "GITHUB_WORKSPACE" => workspace,
          "RUNNER_TEMP" => temp, "RUNNER_OS" => runner["os"]
        }
        env.merge!(scenario.fetch("env", {}))
        (step["env"] || {}).each { |name, value| env[name] = Expression.interpolate(value, scope) }
        record["log"] = File.join(out_dir, "logs", "#{slug}.log")
        outcome = run_script(script, env, workspace, record["log"])
        outputs = read_outputs(files["output"])
        File.write(summary, File.read(files["summary"]), mode: "a")
        File.read(files["path"]).lines(chomp: true).reject(&:empty?).each { |dir| path_dirs.unshift(dir) }
        raise Unmodelled, "step #{label} writes GITHUB_ENV" unless File.zero?(files["env"])
      else
        stub = scenario.fetch("uses", {}).fetch(label, {})
        outcome = stub.fetch("outcome", "success")
        outputs = stub.fetch("outputs", {})
        record["uses"] = step["uses"]
        record["with"] = (step["with"] || {}).to_h { |name, value| [name, Expression.interpolate(value, scope)] }
        # What an artifact upload would have taken, at the moment the step runs.
        record["files"] = files_under(record["with"]["path"].to_s) if step["uses"].start_with?("actions/upload-artifact@")
      end
      conclusion = outcome == "failure" && step["continue-on-error"] == true ? "success" : outcome
      status = "failure" if conclusion == "failure"
      record.merge!("outcome" => outcome, "conclusion" => conclusion, "outputs" => outputs)
      results[step["id"]] = { "outputs" => outputs, "outcome" => outcome, "conclusion" => conclusion } if step["id"]
      records << record
    end

    scope = {
      "contexts" => { "inputs" => inputs, "steps" => results, "github" => github.merge("action_status" => status), "runner" => runner },
      "status" => status, "inputs" => inputs.keys, "step_ids" => step_ids
    }
    action_outputs = action.fetch("outputs", {}).to_h { |name, spec| [name, Expression.interpolate(spec.fetch("value"), scope)] }
    report = { "completed" => true, "outcome" => status, "outputs" => action_outputs, "summary" => summary, "steps" => records }
    File.write(File.join(out_dir, "report.json"), JSON.pretty_generate(report) + "\n")
  end
end

if $PROGRAM_NAME == __FILE__
  if ARGV.length != 3
    warn "usage: composite_action_sim.rb <action.yml> <scenario.json> <output dir>"
    exit 2
  end
  begin
    CompositeActionSim.run(*ARGV)
  rescue Unmodelled, KeyError, Psych::Exception, JSON::ParserError, SystemCallError => error
    warn "composite_action_sim: cannot complete the simulation: #{error.message}"
    exit 2
  end
end
