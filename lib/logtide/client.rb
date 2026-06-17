# frozen_string_literal: true

require "securerandom"
require_relative "event"
require_relative "scope"
require_relative "metrics"
require_relative "circuit_breaker"
require_relative "retry_policy"
require_relative "structured_exception"
require_relative "transport/http"
require_relative "transport/batcher"

module Logtide
  # Owns configuration and the transport, and runs the capture pipeline:
  # merge scope + global metadata, stamp the sdk, run event processors and
  # before_send, sample, then enqueue. Public capture methods are
  # fire-and-forget and never raise for transport problems (spec 001).
  class Client
    LEVELS = %w[debug info warn error critical].freeze

    attr_reader :configuration

    def initialize(configuration, batcher: nil, sampler: -> { rand })
      @configuration = configuration
      @metrics = Metrics.new
      @sampler = sampler
      @batcher = batcher || build_batcher
    end

    def capture_log(level, message, metadata = nil, scope: nil, hint: nil,
                    trace_id: nil, span_id: nil, time: nil)
      dispatch(
        level: normalize_level(level), message: message, metadata: metadata,
        scope: scope, hint: hint || {}, trace_id: trace_id, span_id: span_id, time: time
      )
    end

    def capture_exception(exception, message: nil, level: "error", metadata: nil,
                          scope: nil, hint: nil, trace_id: nil, span_id: nil, time: nil)
      structured = StructuredException.serialize(exception, include_stacktrace: @configuration.attach_stacktrace)
      hint = (hint || {}).merge(exception: exception)
      dispatch(
        level: normalize_level(level), message: message || exception.message.to_s,
        metadata: metadata, scope: scope, hint: hint, exception: structured,
        trace_id: trace_id, span_id: span_id, time: time
      )
    end

    def flush(timeout = @configuration.flush_timeout)
      @batcher.flush(timeout)
    end

    def close(timeout = @configuration.flush_timeout)
      @batcher.close(timeout)
    end

    def metrics
      @metrics.snapshot
    end

    def reset_metrics
      @metrics.reset
    end

    private

    def dispatch(level:, message:, metadata:, scope:, hint:, trace_id:, span_id:,
                 time:, exception: nil)
      event = build_event(
        level: level, message: message, metadata: metadata, scope: scope,
        exception: exception, trace_id: trace_id, span_id: span_id, time: time
      )
      wire = event.to_wire

      wire = run_processors(scope, wire, hint)
      return nil if wire.nil?

      wire = run_before_send(wire, hint)
      return nil if wire.nil?

      return nil unless sampled?

      @batcher.enqueue(wire)
      wire.dig("metadata", "event_id")
    end

    def build_event(level:, message:, metadata:, scope:, exception:, trace_id:, span_id:, time:)
      Event.new(
        service: @configuration.service,
        level: level,
        message: message,
        time: time,
        metadata: merged_metadata(scope, metadata),
        tags: scope_value(scope) { |s| s.tags unless s.tags.empty? },
        user: scope_value(scope, &:user),
        breadcrumbs: breadcrumbs_for(scope),
        exception: exception,
        event_id: SecureRandom.hex(16),
        release: @configuration.release,
        environment: @configuration.environment,
        server_name: @configuration.server_name,
        session_id: scope_value(scope, &:session_id),
        trace_id: trace_id || scope_value(scope, &:trace_id),
        span_id: span_id || scope_value(scope, &:span_id)
      )
    end

    # entry wins over scope, scope wins over global (spec 004 section 4).
    def merged_metadata(scope, metadata)
      merged = @configuration.global_metadata.dup
      merged.merge!(scope.extra) if scope
      merged.merge!(metadata) if metadata
      merged
    end

    def breadcrumbs_for(scope)
      return nil unless scope

      crumbs = scope.breadcrumbs.to_a
      crumbs.empty? ? nil : crumbs.map(&:to_h)
    end

    def scope_value(scope)
      return nil unless scope

      yield scope
    end

    def run_processors(scope, wire, hint)
      return wire unless scope

      scope.event_processors.reduce(wire) do |event, processor|
        return nil if event.nil?

        processor.call(event, hint)
      end
    end

    def run_before_send(wire, hint)
      hook = @configuration.before_send
      return wire unless hook

      hook.call(wire, hint)
    end

    def sampled?
      rate = @configuration.sample_rate
      return true if rate >= 1.0
      return false if rate <= 0

      @sampler.call < rate
    end

    def normalize_level(level)
      level = level.to_s
      LEVELS.include?(level) ? level : "info"
    end

    def build_batcher
      sender = Transport::HTTP.new(
        url: @configuration.ingest_url,
        api_key: @configuration.api_key,
        timeout: @configuration.flush_timeout
      )
      Transport::Batcher.new(
        sender: sender,
        metrics: @metrics,
        circuit_breaker: CircuitBreaker.new(
          threshold: @configuration.circuit_breaker_threshold,
          reset_timeout: @configuration.circuit_breaker_reset
        ),
        retry_policy: RetryPolicy.new(
          base: @configuration.retry_delay,
          max_backoff: @configuration.max_backoff,
          max_retries: @configuration.max_retries
        ),
        batch_size: @configuration.batch_size,
        max_buffer_size: @configuration.max_buffer_size,
        flush_interval: @configuration.flush_interval,
        flush_timeout: @configuration.flush_timeout,
        logger: debug_logger
      )
    end

    def debug_logger
      return nil unless @configuration.debug

      ->(message) { warn(message) }
    end
  end
end
