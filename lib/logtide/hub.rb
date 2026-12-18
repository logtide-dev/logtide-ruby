# frozen_string_literal: true

require_relative "scope"
require_relative "tracing"

module Logtide
  # Binds a Client to a stack of Scopes (spec 001 terminology, 004 section 4).
  # Captures merge the current scope; with_scope/clone provide isolation.
  class Hub
    def initialize(client, scope = Scope.new)
      @client = client
      @scope_stack = [scope]
    end

    attr_reader :client

    def current_scope
      @scope_stack.last
    end

    def push_scope
      @scope_stack.push(current_scope.clone)
      current_scope
    end

    def pop_scope
      @scope_stack.pop if @scope_stack.size > 1
    end

    def with_scope
      push_scope
      yield current_scope
    ensure
      pop_scope
    end

    def configure_scope
      yield current_scope
      self
    end

    def clone
      Hub.new(@client, current_scope.clone)
    end

    def capture_log(level, message, metadata = nil, **opts)
      return unless @client

      @client.capture_log(level, message, metadata, scope: current_scope, **opts)
    end

    def capture_exception(exception, **opts)
      return unless @client

      @client.capture_exception(exception, scope: current_scope, **opts)
    end

    def add_breadcrumb(breadcrumb)
      current_scope.add_breadcrumb(breadcrumb)
    end

    # Start a span and make it the active span. With a block, the span is
    # finished (and the previous active span restored) when the block ends; an
    # exception is recorded on the span and re-raised. Without a block the caller
    # finishes the span, which restores the previous active span.
    #
    # Options: kind (:internal, :server, :client, :producer, :consumer),
    # attributes (hash), links (array of {trace_id:, span_id:, attributes:}),
    # start_time (unix nanoseconds).
    def start_span(name, **opts)
      span = begin_span(name, **opts)
      return span unless block_given?

      begin
        yield span
      rescue Exception => e # rubocop:disable Lint/RescueException
        span.record_exception(e)
        raise
      ensure
        span.finish
      end
    end

    # Headers to inject into an outbound HTTP request so the trace continues
    # across services. Empty when there is no trace context. Uses the active
    # span (or active OpenTelemetry span) and its real sampled flag, and passes
    # the tracestate along. Never emits X-Trace-ID.
    def trace_propagation_headers
      context = propagation_context
      return {} unless context

      headers = { "traceparent" => Tracing::Propagation.format_traceparent(
        trace_id: context[:trace_id], span_id: context[:span_id], sampled: context[:sampled]
      ) }
      headers["tracestate"] = context[:tracestate] if context[:tracestate]
      headers
    end

    def flush(timeout = nil)
      @client&.flush(*[timeout].compact)
    end

    def close(timeout = nil)
      @client&.close(*[timeout].compact)
    end

    private

    # Creates the span, makes it active on the current scope and arranges for
    # the previous active span to come back when it finishes. Without a client
    # the span is an unsampled no-op so callers can use it freely.
    def begin_span(name, **opts)
      scope = current_scope
      span = if @client
               @client.start_span(name, scope: scope, **opts)
             else
               Tracing::Span.new(name: name, trace_id: Tracing.generate_trace_id,
                                 span_id: Tracing.generate_span_id, sampled: false)
             end
      previous = scope.span
      scope.set_span(span)
      span.on_finish { scope.set_span(previous) if scope.span.equal?(span) }
      span
    end

    def propagation_context
      scope = current_scope
      if scope.span
        span = scope.span
        return { trace_id: span.trace_id, span_id: span.span_id, sampled: span.sampled?, tracestate: span.tracestate }
      end

      otel = Tracing::OtelBridge.current_context
      return otel.to_h if otel
      return nil unless scope.trace_id && scope.span_id

      { trace_id: scope.trace_id, span_id: scope.span_id, sampled: scope.sampled != false,
        tracestate: scope.tracestate }
    end
  end
end
