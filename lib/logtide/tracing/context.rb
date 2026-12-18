# frozen_string_literal: true

require_relative "sampling"

module Logtide
  module Tracing
    # Works out where a new span sits: trace id, parent span id, the sampling
    # decision and the tracestate. Sampling is decided once per trace: a root
    # (or a remote context without a flag) is decided here by trace id, anything
    # else follows its parent.
    module Context
      module_function

      def resolve(scope, rate)
        parent = scope&.span
        return from_span(parent) if parent
        return root(rate, nil, nil, Tracing.generate_trace_id) unless scope&.trace_id

        remote(scope, rate)
      end

      def from_span(parent)
        { trace_id: parent.trace_id, parent_span_id: parent.span_id,
          sampled: parent.sampled?, tracestate: parent.tracestate }
      end

      def remote(scope, rate)
        return root(rate, scope.span_id, scope.tracestate, scope.trace_id) if scope.sampled.nil?

        { trace_id: scope.trace_id, parent_span_id: scope.span_id,
          sampled: scope.sampled, tracestate: scope.tracestate }
      end

      # Sampled roots of a fractional rate carry the threshold so the backend can
      # scale counts.
      def root(rate, parent_span_id, tracestate, trace_id)
        sampled = Sampling.keep?(trace_id, rate)
        { trace_id: trace_id, parent_span_id: parent_span_id, sampled: sampled,
          tracestate: sampled ? Sampling.tracestate(rate) || tracestate : nil }
      end
    end
  end
end
