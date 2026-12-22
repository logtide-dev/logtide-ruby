# frozen_string_literal: true

require "rbconfig"

module Logtide
  # Serialises a Ruby exception into the StructuredException wire shape
  # (spec 003 section 4): type, message, language, stacktrace (outermost first),
  # the cause chain (capped at 10, cycle-safe) and an optional raw trace.
  module StructuredException
    LANGUAGE = "ruby"
    MAX_CAUSE_DEPTH = 10
    MAX_FRAMES = 100

    module_function

    def serialize(exception, include_stacktrace: true)
      build(exception, 0, {}.compare_by_identity, include_stacktrace)
    end

    def build(exception, depth, seen, include_stacktrace)
      seen[exception] = true
      result = {
        "type" => type_of(exception),
        "message" => message_of(exception),
        "language" => LANGUAGE
      }

      if include_stacktrace
        frames = stacktrace(exception)
        result["stacktrace"] = frames unless frames.empty?
        raw = raw_text(exception)
        result["raw"] = raw if raw
      end

      cause = safe_cause(exception)
      result["cause"] = build(cause, depth + 1, seen, include_stacktrace) if follow_cause?(cause, depth, seen)

      result
    end

    def type_of(exception)
      name = exception.class.name
      name.nil? || name.empty? ? "Exception" : Text.readable(name)
    end

    def message_of(exception)
      message = Text.readable(exception.message.to_s)
      message.empty? ? type_of(exception) : message
    end

    def stacktrace(exception)
      locations = exception.backtrace_locations
      return [] unless locations

      # Ruby backtraces are innermost-first; the wire format wants outermost
      # first, and truncation keeps the outermost frames (003 section 4).
      locations.reverse.first(MAX_FRAMES).map { |location| frame(location) }
    end

    def frame(location)
      path = location.absolute_path || location.path
      path &&= Text.readable(path)
      {
        "file" => path,
        "function" => location.label && Text.readable(location.label),
        "line" => location.lineno,
        "metadata" => { "in_app" => in_app?(path) }
      }
    end

    def in_app?(path)
      return false unless path

      !(path.include?("/gems/") || path.start_with?(RbConfig::CONFIG["rubylibdir"].to_s))
    end

    def raw_text(exception)
      backtrace = exception.backtrace
      return nil unless backtrace

      (["#{type_of(exception)}: #{message_of(exception)}"] + backtrace.map { |line| Text.readable(line) }).join("\n")
    end

    def follow_cause?(cause, depth, seen)
      cause && depth < MAX_CAUSE_DEPTH && !seen.key?(cause)
    end

    def safe_cause(exception)
      cause = exception.cause
      cause if cause.is_a?(Exception)
    rescue StandardError
      nil
    end
  end
end
