# frozen_string_literal: true

module Logtide
  module Tracing
    # Read-only view of the active OpenTelemetry span, when the OpenTelemetry API
    # is loaded. Lets logs correlate with spans created by OpenTelemetry and lets
    # the middleware reuse the OpenTelemetry server span. The runtime never
    # requires OpenTelemetry itself.
    module OtelBridge
      Context = Struct.new(:trace_id, :span_id, :sampled, :tracestate, keyword_init: true)

      module_function

      def available?
        defined?(::OpenTelemetry::Trace) ? true : false
      end

      # The active OpenTelemetry span when it has a valid context, else nil.
      def current_span
        return nil unless available?

        span = ::OpenTelemetry::Trace.current_span
        span.context.valid? ? span : nil
      rescue StandardError
        nil
      end

      def current_context
        span = current_span
        return nil unless span

        context = span.context
        state = context.tracestate.to_s
        Context.new(
          trace_id: context.hex_trace_id, span_id: context.hex_span_id,
          sampled: context.trace_flags.sampled?, tracestate: state.empty? ? nil : state
        )
      rescue StandardError
        nil
      end
    end
  end
end
