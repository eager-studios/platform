#!/usr/bin/env ruby
# frozen_string_literal: true

# contract_test.rb — tests contract.rb: `ruby scripts/contract_test.rb`.
#
# Each case makes a throwaway git repo whose `v1` tag holds the fixtures below, changes one thing in the working
# tree, runs contract.rb there as CI does, and checks the exit code and the message. The fixtures are made up.

require "etc"
require "fileutils"
require "open3"
require "tmpdir"

SCRIPT = File.expand_path("contract.rb", __dir__)
WORKFLOW = ".github/workflows/reusable-demo.yml"
MODULE = "bicep/modules/demo.bicep"

WORKFLOW_V1 = <<~YAML
  name: demo
  on:
    workflow_call:
      inputs:
        project:
          type: string
          required: true
        node-version:
          type: string
          default: "26"
        label:
          type: string
        deploy:
          type: boolean
          default: false
      secrets:
        token:
          required: false
      outputs:
        changed:
          value: ${{ jobs.build.outputs.changed }}
  jobs:
    build:
      runs-on: ubuntu-latest
      outputs:
        changed: "true"
      steps:
        - run: echo hello
YAML

MODULE_V1 = <<~BICEP
  type settings = {
    size: int
    note: string?
  }
  param name string
  param region string = 'east'
  param comment string?
  @allowed([ 'small', 'large' ])
  param tier string = 'small'
  @maxValue(10)
  param instances int = 1
  param options settings = { size: 1 }
  output label string = '${name}-${region}-${tier}-${instances}-${options.size}'
  output note string = comment ?? ''
BICEP

# [expected level, table row, what the case does, file, text to replace, replacement, expected message]
# No text to replace: the replacement is the whole new file, or nil to delete the file.
W = WORKFLOW
M = MODULE
CASES = [
  [:fail, "removed or renamed", "workflow file deleted", W, nil, nil, /demo\.yml: the file was removed/],
  [:fail, "removed or renamed", "workflow_call trigger removed", W, nil, "on: push\njobs: {}\n", /workflow_call trigger was removed/],
  [:fail, "removed or renamed", "input renamed", W, "node-version:", "node:", /input 'node-version' was removed or renamed/],
  [:fail, "removed or renamed", "secret renamed", W, "token:", "key:", /secret 'token' was removed or renamed/],
  [:fail, "removed or renamed", "workflow output renamed", W, "changed:\n        value", "touched:\n        value", /output 'changed' was removed or renamed/],
  [:fail, "removed or renamed", "module file deleted", M, nil, nil, /demo\.bicep: the file was removed/],
  [:fail, "removed or renamed", "parameter renamed", M, "param comment string?\n", "param remark string?\n", /parameter 'comment' was removed or renamed/, ["comment ??", "remark ??"]],
  [:fail, "removed or renamed", "module output removed", M, "output note string = comment ?? ''\n", "", /output 'note' was removed or renamed/],
  [:fail, "removed or renamed", "property of an object parameter removed", M, "  note: string?\n", "", /parameter 'options' property 'note' was removed/],

  [:fail, "type changed or narrowed", "input type changed", W, "type: boolean\n        default: false", "type: string\n        default: \"false\"", /input 'deploy' changed type from boolean to string/],
  [:fail, "type changed or narrowed", "parameter type changed", M, "param region string = 'east'", "param region int = 1", /parameter 'region' changed type from string to int/],
  [:fail, "type changed or narrowed", "module output type changed", M, "output note string = comment ?? ''", "output note int = 1", /output 'note' changed type from string to int/],
  [:fail, "type changed or narrowed", "allowed value removed", M, "'small', 'large'", "'small'", /parameter 'tier' no longer allows "large"/],
  [:fail, "type changed or narrowed", "allowed list added", M, "param region", "@allowed([ 'east' ])\nparam region", /parameter 'region' now allows only \["east"\]/],
  [:fail, "type changed or narrowed", "maximum lowered", M, "@maxValue(10)", "@maxValue(5)", /parameter 'instances' has a lower maxValue: 5/],
  [:fail, "type changed or narrowed", "property of an object parameter retyped", M, "size: int", "size: string", /parameter 'options' property 'size' changed type/, ["size: 1", "size: '1'"]],

  [:fail, "new and must be supplied", "required input added", W, "      deploy:", "      extra:\n        type: string\n        required: true\n      deploy:", /input 'extra' is new and callers must supply it/],
  [:fail, "new and must be supplied", "required secret added", W, "      token:", "      extra:\n        required: true\n      token:", /secret 'extra' is new and callers must supply it/],
  [:fail, "new and must be supplied", "required parameter added", M, "param name string", "param name string\nparam extra string", /parameter 'extra' is new and callers must supply it/],

  [:fail, "optional made required", "input made required", W, "label:\n        type: string", "label:\n        type: string\n        required: true", /input 'label' was optional and is now required/],
  [:fail, "optional made required", "secret made required", W, "required: false", "required: true", /secret 'token' was optional and is now required/],
  [:fail, "optional made required", "parameter loses its default", M, "param region string = 'east'", "param region string", /parameter 'region' was optional and is now required/],
  [:fail, "optional made required", "nullable parameter made required", M, "param comment string?", "param comment string", /parameter 'comment' was optional and is now required/],

  [:warn, "default changed", "input default changed", W, 'default: "26"', 'default: "28"', /input 'node-version' has a new default: "26" is now "28"/],
  [:warn, "default changed", "parameter default changed", M, "= 'east'", "= 'west'", /parameter 'region' has a new default: "east" is now "west"/],

  [:pass, "optional or output or file added", "nothing changed (workflow)", W, "", "", nil],
  [:pass, "optional or output or file added", "nothing changed (module)", M, "", "", nil],
  [:pass, "optional or output or file added", "optional input and secret added", W, "      token:", "      extra:\n        required: false\n      token:", nil, ["      deploy:", "      extra:\n        type: string\n      deploy:"]],
  [:pass, "optional or output or file added", "workflow output added", W, "    outputs:\n      changed:\n", "    outputs:\n      extra:\n        value: hi\n      changed:\n", nil],
  [:pass, "optional or output or file added", "empty default written out", W, "label:\n        type: string", "label:\n        type: string\n        default: \"\"", nil],
  [:pass, "optional or output or file added", "optional parameters and an output added", M, "param name string", "param name string\nparam extra string = 'x'\nparam other string?\noutput more string = '${extra}${other}'", nil],
  [:pass, "optional or output or file added", "required parameter given a default", M, "param name string", "param name string = 'demo'", nil],
  [:pass, "optional or output or file added", "allowed value added", M, "'small', 'large'", "'small', 'medium', 'large'", nil],
  [:pass, "optional or output or file added", "optional property added to an object parameter", M, "  note: string?", "  note: string?\n  extra: string?", nil],
  [:pass, "optional or output or file added", "new workflow file with a required input", ".github/workflows/reusable-new.yml", nil, WORKFLOW_V1, nil],
].freeze

def git(dir, *args)
  out, status = Open3.capture2e("git", "-C", dir, "-c", "user.name=test", "-c", "user.email=test@example.invalid",
                                "-c", "commit.gpgsign=false", "-c", "tag.gpgsign=false", "-c", "core.hooksPath=/dev/null", *args)
  raise "git #{args.first} failed: #{out}" unless status.success?
end

# Only the fixture that the case needs, so that workflow cases don't wait for the Bicep compiler.
def make_repo(dir, file)
  fixture, content = file == MODULE ? [MODULE, MODULE_V1] : [WORKFLOW, WORKFLOW_V1]
  FileUtils.mkdir_p(File.dirname(File.join(dir, fixture)))
  File.write(File.join(dir, fixture), content)
  git(dir, "init", "--quiet")
  git(dir, "add", ".")
  git(dir, "commit", "--quiet", "-m", "v1")
  git(dir, "tag", "v1")
end

def change(path, edits)
  text = File.read(path)
  edits.each do |from, to|
    raise "the fixture has no #{from.inspect}" unless text.include?(from)

    text = text.sub(from) { to }
  end
  File.write(path, text)
end

# The environment stays as it is: the Azure CLI picks its copy of Bicep by it (see the first compile below).
def contract(dir, *args)
  out, status = Open3.capture2e("ruby", SCRIPT, *args, chdir: dir)
  [out, status.exitstatus]
end

def run_case((level, _row, _name, file, from, to, message, *more))
  Dir.mktmpdir("contract-test") do |dir|
    make_repo(dir, file)
    path = File.join(dir, file)
    if from then change(path, [[from, to], *more])
    elsif to then File.write(path, to)
    else File.delete(path)
    end

    out, code = contract(dir)
    # A break inside an object may come with a warning about that object's default; a pass has no messages at all.
    lines = out.lines.grep(level == :pass ? /^(FAIL|WARN)/ : /^#{level.to_s.upcase}/)
    expected = { fail: [1, 1], warn: [0, 1], pass: [0, 0] }.fetch(level) # exit code, number of messages
    ok = [code, lines.size] == expected
    ok &&= lines.first.include?(file) && lines.first.include?("Rule: ") && lines.first.match?(message) if message
    [ok, ok ? lines.first.to_s.chomp : "exit #{code}\n#{out}"]
  end
end

# How the script behaves around a comparison.
def other_cases
  Dir.mktmpdir("contract-test") do |dir|
    make_repo(dir, WORKFLOW)
    missing = contract(dir, "v9")
    change(File.join(dir, WORKFLOW), [["node-version:", "node:"]])
    annotated = contract(dir, "--annotate")
    File.write(File.join(dir, WORKFLOW), "on: [")
    broken = contract(dir)
    [
      ["a missing tag is an error, not a pass", missing[1] == 2 && missing[0].include?("git fetch --tags"), missing[0]],
      ["with --annotate a break is an annotation on the file", annotated[1] == 1 && annotated[0].start_with?("::error file=#{WORKFLOW},"), annotated[0]],
      ["a file that can't be read is an error, not a pass", broken[1] == 2 && broken[0].include?("not valid YAML"), broken[0]],
    ]
  end
end

# With no Bicep yet, the first `az bicep build` installs it, and parallel cases would install it over each other. So
# compile once first, in the same environment as the cases: with GITHUB_ACTIONS set, the CLI uses the Bicep on the PATH
# and installs nothing; without it, the CLI installs its own.
Dir.mktmpdir("contract-test") do |dir|
  file = File.join(dir, "demo.bicep")
  File.write(file, MODULE_V1)
  out, status = Open3.capture2e("az", "bicep", "build", "--file", file, "--stdout")
  abort "the fixture module doesn't compile:\n#{out}" unless status.success?
end

results = Array.new(CASES.size)
queue = Queue.new
CASES.each_index { |index| queue << index }
queue.close
workers = Array.new([Etc.nprocessors, 4].min) do
  Thread.new do
    while (index = queue.pop)
      results[index] = begin
        run_case(CASES[index])
      rescue StandardError => e
        [false, e.message]
      end
    end
  end
end
extra = other_cases
workers.each(&:join)

row = nil
CASES.zip(results).each do |(level, this_row, name), (ok, detail)|
  puts "", "#{level.to_s.upcase}: #{this_row}" if this_row != row
  row = this_row
  puts "  #{ok ? 'ok    ' : 'NOT OK'}  #{name}"
  puts "            #{detail.gsub("\n", "\n            ")}" unless detail.empty?
end
puts "", "Around the comparison"
extra.each do |name, ok, detail|
  puts "  #{ok ? 'ok    ' : 'NOT OK'}  #{name}"
  puts "            #{detail}" unless ok
end

failed = results.count { |ok, _| !ok } + extra.count { |_, ok, _| !ok }
puts "", "#{results.size + extra.size} cases, #{failed} failed"
exit failed.zero? ? 0 : 1
