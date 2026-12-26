#!/usr/bin/env ruby
# frozen_string_literal: true

# contract.rb — fails when this checkout would break the app repos pinned to the released major tag.
#
#   ruby scripts/contract.rb            compare the working tree with BASE_TAG
#   ruby scripts/contract.rb v1.0.0     compare it with another tag or commit
#   ruby scripts/contract.rb --annotate print the results as GitHub annotations, for CI
#
# It compares what callers see: the on.workflow_call block of every reusable-*.yml, and the parameters and
# outputs of every Bicep module (as compiled by `az bicep build`). Exit code: 0 no break, 1 a break, 2 couldn't check.
# It needs git, az and Ruby 2.6 or later (macOS and GitHub's Ubuntu runners have it); no gems.

require "date"
require "json"
require "open3"
require "tmpdir"
require "yaml"

# The release that callers pin. A real v2 changes this line, on purpose, in its own pull request.
BASE_TAG = "v1"

WORKFLOWS = ".github/workflows/reusable-*.{yml,yaml}"
MODULES = "bicep/modules/**/*.bicep"

NO_REMOVAL = "within #{BASE_TAG}, nothing is removed or renamed"
NO_TYPE_CHANGE = "within #{BASE_TAG}, a type never changes"
NO_NARROWING = "within #{BASE_TAG}, a value that was allowed stays allowed"
ONLY_OPTIONAL = "within #{BASE_TAG}, anything new is optional"
STAYS_OPTIONAL = "within #{BASE_TAG}, what is optional stays optional"
SAME_MEANING = "a new default may change the meaning for callers that don't set it, so a person has to judge it"

class CannotCheck < StandardError; end

# One input, secret, parameter or output. `schema` is an ARM parameter schema; a workflow input only has a type.
Item = Struct.new(:required, :default, :schema)

def run(*command, **options)
  out, err, status = Open3.capture3(*command, **options)
  raise CannotCheck, "`#{command.first(3).join(' ')}` failed:\n#{err}" unless status.success?

  out
rescue Errno::ENOENT
  raise CannotCheck, "#{command.first} is not installed"
end

# --- Reading: each reader returns { "input" => { name => Item }, ... }, or nil when callers can't use the file.

def read_workflow(path)
  document = YAML.safe_load(File.read(path), permitted_classes: [Date, Time], aliases: true) || {}
  triggers = document.key?("on") ? document["on"] : document[true] # YAML 1.1 reads the key `on` as true
  triggers = Array(triggers).map { |name| [name, nil] }.to_h unless triggers.is_a?(Hash)
  return nil unless triggers.key?("workflow_call")

  call = triggers["workflow_call"] || {}
  {
    "input" => items(call["inputs"]) { |i| Item.new(i["required"] == true, workflow_default(i), { "type" => i["type"] }) },
    "secret" => items(call["secrets"]) { |s| Item.new(s["required"] == true, nil, {}) },
    "output" => items(call["outputs"]) { |_| Item.new(false, nil, {}) },
  }
rescue Psych::Exception => e
  raise CannotCheck, "#{path} is not valid YAML: #{e.message}"
end

# GitHub fills in an empty value when an optional input has no default, so writing that value out is no change.
def workflow_default(input)
  empty = { "string" => "", "boolean" => false, "number" => 0 }[input["type"]]
  value = input["default"].nil? ? empty : input["default"]
  input["type"] == "string" ? value.to_s : value
end

def read_module(path)
  template = JSON.parse(run("az", "bicep", "build", "--file", path, "--stdout"))
  types = template["definitions"] || {}
  {
    "parameter" => items(template["parameters"]) do |p|
      schema = resolve(p, types)
      Item.new(!schema.key?("defaultValue") && !schema["nullable"], schema["defaultValue"], schema)
    end,
    "output" => items(template["outputs"]) { |o| Item.new(false, nil, resolve(o, types)) },
  }
end

def items(entries)
  (entries || {}).map { |name, entry| [name.to_s, yield(entry || {})] }.to_h
end

# Replaces each reference to a user-defined type with the type itself. A type that contains itself stays a reference.
def resolve(node, types, inside = [])
  case node
  when Array then node.map { |child| resolve(child, types, inside) }
  when Hash
    name = node["$ref"].is_a?(String) && node["$ref"].split("/").last
    return node.transform_values { |child| resolve(child, types, inside) } if !name || inside.include?(name)

    own = node.reject { |key, _| key == "$ref" }
    resolve(types.fetch(name), types, inside + [name]).merge(resolve(own, types, inside))
  else node
  end
end

# --- Comparing: each returns a list of [level, what changed, rule].

def compare(kind, old, new)
  return [[:fail, "was removed or renamed", NO_REMOVAL]] unless new
  return new.required ? [[:fail, "is new and callers must supply it", ONLY_OPTIONAL]] : [] unless old
  return output_breaks(old.schema, new.schema) if kind == "output"

  found = narrowing(old.schema, new.schema)
  if !old.required && new.required
    found << [:fail, "was optional and is now required", STAYS_OPTIONAL]
  elsif !old.required && old.default != new.default && old.schema["type"] == new.schema["type"]
    found << [:warn, "has a new default: #{old.default.inspect} is now #{new.default.inspect}", SAME_MEANING]
  end
  found
end

# What a caller may pass in: everything the old schema accepted, the new one must accept too.
def narrowing(old, new, at = "")
  return [[:fail, "#{at}changed type from #{old['type']} to #{new['type']}", NO_TYPE_CHANGE]] if old["type"] != new["type"]

  found = limits(old, new).map { |what| [:fail, "#{at}#{what}", NO_NARROWING] }

  if new["items"].is_a?(Hash)
    if old["items"].is_a?(Hash)
      found += narrowing(old["items"], new["items"], "#{at}items: ")
    else
      found << [:fail, "#{at}now limits the type of its items", NO_NARROWING]
    end
  end

  before = old["properties"] || {}
  after = new["properties"] || {}
  (before.keys | after.keys).each do |name|
    here = "#{at}property '#{name}' "
    if !after.key?(name)
      found << [:fail, "#{here}was removed or renamed", NO_REMOVAL]
    elsif !before.key?(name)
      found << [:fail, "#{here}is new and callers must supply it", ONLY_OPTIONAL] unless after[name]["nullable"]
    else
      found << [:fail, "#{here}was optional and is now required", STAYS_OPTIONAL] if before[name]["nullable"] && !after[name]["nullable"]
      found += narrowing(before[name], after[name], here)
    end
  end

  # Tuples, tagged unions and the like: no guessing, a person looks.
  %w[prefixItems additionalProperties discriminator $ref].each do |key|
    found << [:fail, "#{at}changed its #{key}, which this check can't compare", NO_TYPE_CHANGE] if old[key] != new[key]
  end
  found
end

def limits(old, new)
  found = []
  if new["allowedValues"]
    gone = (old["allowedValues"] || []) - new["allowedValues"]
    found << "now allows only #{new['allowedValues'].inspect}" unless old["allowedValues"]
    found << "no longer allows #{gone.map(&:inspect).join(', ')}" if gone.any?
  end
  %w[minValue minLength].each do |key|
    floor = old[key] || (key == "minLength" ? 0 : -Float::INFINITY)
    found << "has a higher #{key}: #{new[key]}" if new[key] && new[key] > floor
  end
  %w[maxValue maxLength].each do |key|
    found << "has a lower #{key}: #{new[key]}" if new[key] && new[key] < (old[key] || Float::INFINITY)
  end
  found
end

# What a caller reads back: everything the old output promised, the new one must still provide.
def output_breaks(old, new, at = "")
  return [[:fail, "#{at}changed type from #{old['type']} to #{new['type']}", NO_TYPE_CHANGE]] if old["type"] != new["type"]

  found = []
  found << [:fail, "#{at}can now be null", NO_TYPE_CHANGE] if new["nullable"] && !old["nullable"]
  found += output_breaks(old["items"], new["items"] || {}, "#{at}items: ") if old["items"].is_a?(Hash)
  (old["properties"] || {}).each do |name, property|
    now = (new["properties"] || {})[name]
    here = "#{at}property '#{name}' "
    found += now ? output_breaks(property, now, here) : [[:fail, "#{here}was removed or renamed", NO_REMOVAL]]
  end
  found
end

# --- Running

def report(level, file, what, rule, annotate)
  text = "#{file}: #{what}. Rule: #{rule}."
  if annotate
    escaped = text.gsub("%", "%25").gsub("\r", "%0D").gsub("\n", "%0A")
    puts "::#{level == :fail ? 'error' : 'warning'} file=#{file},title=contract::#{escaped}"
  else
    puts "#{level.to_s.upcase}  #{text}"
  end
end

def check(base_dir, head_dir, annotate)
  counts = Hash.new(0)
  tell = lambda do |level, file, what, rule|
    counts[level] += 1
    report(level, file, what, rule, annotate)
  end

  { WORKFLOWS => method(:read_workflow), MODULES => method(:read_module) }.each do |pattern, reader|
    Dir.glob(pattern, base: base_dir).sort.each do |file|
      old = reader.call(File.join(base_dir, file))
      next unless old

      counts[:files] += 1
      unless File.exist?(File.join(head_dir, file))
        tell.call(:fail, file, "the file was removed or renamed", NO_REMOVAL)
        next
      end
      new = reader.call(File.join(head_dir, file))
      unless new
        tell.call(:fail, file, "the on.workflow_call trigger was removed", NO_REMOVAL)
        next
      end
      old.each_key do |kind|
        (old[kind].keys | new[kind].keys).each do |name|
          compare(kind, old[kind][name], new[kind][name]).each do |level, what, rule|
            tell.call(level, file, "#{kind} '#{name}' #{what}", rule)
          end
        end
      end
    end
  end
  counts
end

def main(base, annotate)
  root = run("git", "rev-parse", "--show-toplevel").chomp
  commit, _, found = Open3.capture3("git", "rev-parse", "--verify", "--quiet", "--end-of-options", "#{base}^{commit}")
  raise CannotCheck, "there is no #{base} here; run `git fetch --tags` first" unless found.success?

  Dir.mktmpdir("contract") do |base_dir|
    archive = run("git", "-C", root, "archive", "--format=tar", commit.chomp, binmode: true)
    run("tar", "-x", "-C", base_dir, stdin_data: archive, binmode: true)
    counts = check(base_dir, root, annotate)
    raise CannotCheck, "#{base} has no reusable workflow or Bicep module to compare with" if counts[:files].zero?

    puts "contract: #{counts[:files]} files in #{base} compared, #{counts[:fail]} breaks, #{counts[:warn]} warnings"
    counts[:fail].zero? ? 0 : 1
  end
rescue CannotCheck => e
  warn "contract: couldn't check. #{e.message}"
  2
end

annotate = !ARGV.delete("--annotate").nil?
exit main(ARGV.fetch(0, BASE_TAG), annotate)
