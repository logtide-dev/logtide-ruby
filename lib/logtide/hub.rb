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
    # finished and the previous active span restored automatically.
    def start_span(name, **opts)
      return block_given? ? yield(nil) : nil unless @client

      span = @client.start_span(name, scope: current_scope, **opts)
      previous = current_scope.span
      current_scope.set_span(span)
      return span unless block_given?

      begin
        yield span
      ensure
        span.finish
        current_scope.set_span(previous)
      end
    end

    # Headers to inject into an outbound HTTP request so the trace continues
    # across services (spec 005 section 2). Empty when there is no trace context.
    # Never emits X-Trace-ID.
    def trace_propagation_headers
      scope = current_scope
      trace_id = scope.span&.trace_id || scope.trace_id
      span_id = scope.span&.span_id || scope.span_id
      return {} unless trace_id && span_id

      sampled = scope.span ? scope.span.sampled? : true
      { "traceparent" => Tracing::Propagation.format_traceparent(trace_id: trace_id, span_id: span_id, sampled: sampled) }
    end

    def flush(timeout = nil)
      @client&.flush(*[timeout].compact)
    end

    def close(timeout = nil)
      @client&.close(*[timeout].compact)
    end
  end
end
