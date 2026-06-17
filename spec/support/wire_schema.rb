# frozen_string_literal: true

require "json"
require "json_schemer"

# Validates wire entries against the canonical LogTide log-entry JSON Schema
# (spec section 006 requires every captured body to validate against it).
module WireSchema
  SCHEMA_PATH = File.join(__dir__, "schemas", "log-entry.schema.json")
  SCHEMER = JSONSchemer.schema(JSON.parse(File.read(SCHEMA_PATH)))

  module_function

  def valid?(entry)
    SCHEMER.valid?(entry)
  end

  def errors(entry)
    SCHEMER.validate(entry).map do |error|
      "#{error["data_pointer"].empty? ? "(root)" : error["data_pointer"]}: #{error["error"] || error["type"]}"
    end
  end
end

RSpec::Matchers.define :comply_with_wire_schema do
  match { |entry| WireSchema.valid?(entry) }

  failure_message do |entry|
    "expected entry to comply with the LogTide wire schema, but got:\n  #{WireSchema.errors(entry).join("\n  ")}"
  end
end
