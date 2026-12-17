# frozen_string_literal: true

require "securerandom"

module Logtide
  # W3C trace context: identifier generation and traceparent parsing/formatting
  # (spec 005 sections 1-2).
  module Tracing
    module_function

    def generate_trace_id
      loop do
        id = SecureRandom.hex(16)
        return id unless id.match?(/\A0+\z/)
      end
    end

    def generate_span_id
      loop do
        id = SecureRandom.hex(8)
        return id unless id.match?(/\A0+\z/)
      end
    end

    # Turns a foreign trace identifier (X-Trace-ID) into a valid W3C trace id, or
    # nil when it cannot be one: 32 hex digits (dashes of a UUID allowed), not
    # all zero. Anything else must never reach the OTLP wire.
    def normalize_trace_id(value)
      id = value.to_s.strip.delete("-").downcase
      id.match?(/\A[a-f0-9]{32}\z/) && !id.match?(/\A0+\z/) ? id : nil
    end

    # Parsing and building of the `traceparent` header (00-trace-span-flags).
    module Propagation
      Parsed = Struct.new(:trace_id, :parent_span_id, :sampled, keyword_init: true)

      TRACE_ID = /\A[a-f0-9]{32}\z/
      SPAN_ID = /\A[a-f0-9]{16}\z/

      module_function

      def parse_traceparent(header)
        return nil unless header

        version, trace_id, parent_span_id, flags = header.split("-")
        return nil unless version == "00"
        return nil unless valid_id?(trace_id, TRACE_ID)
        return nil unless valid_id?(parent_span_id, SPAN_ID)
        return nil unless flags&.match?(/\A[a-f0-9]{2}\z/)

        Parsed.new(
          trace_id: trace_id,
          parent_span_id: parent_span_id,
          sampled: Integer(flags, 16).allbits?(0x01)
        )
      end

      def format_traceparent(trace_id:, span_id:, sampled: true)
        "00-#{trace_id}-#{span_id}-#{sampled ? "01" : "00"}"
      end

      def valid_id?(value, pattern)
        return false unless value&.match?(pattern)

        !value.match?(/\A0+\z/)
      end
    end
  end
end
