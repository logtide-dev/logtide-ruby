# frozen_string_literal: true

require "securerandom"
require_relative "event"
require_relative "scope"
require_relative "metrics"
require_relative "circuit_breaker"
require_relative "retry_policy"
require_relative "structured_exception"
require_relative "tracing"
require_relative "tracing/span"
require_relative "tracing/sampling"
require_relative "tracing/context"
require_relative "tracing/otel_bridge"
require_relative "transport/http"
require_relative "transport/otlp"
require_relative "transport/batcher"

module Logtide
  # Owns configuration and the transport, and runs the capture pipeline:
  # merge scope + global metadata, stamp the sdk, run event processors and
  # before_send, sample, then enqueue. Public capture methods are
  # fire-and-forget and never raise for transport problems (spec 001).
  class Client
    LEVELS = %w[debug info warn error critical].freeze

    attr_reader :configuration

    def initialize(configuration, batcher: nil, span_batcher: nil, sampler: -> { rand })
      @configuration = configuration
      @metrics = Metrics.new
      @sampler = sampler
      @span_metrics = Metrics.new
      @batcher = batcher || build_batcher
      @span_batcher = span_batcher || build_span_batcher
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
    rescue StandardError, SystemStackError => e
      not_captured(e)
    end

    # Start a span (the caller finishes it; Hub#start_span also activates it).
    # The parent is the scope's active span, else the scope's remote trace
    # context, else the span is a root. Sampling is decided once per trace: only
    # a root (or a remote context without a flag) is decided here, by trace id;
    # everything else follows its parent.
    def start_span(name, scope: nil, kind: :internal, attributes: nil, links: nil, start_time: nil)
      context = Tracing::Context.resolve(scope, @configuration.traces_sample_rate)

      Tracing::Span.new(
        name: name, trace_id: context[:trace_id], span_id: Tracing.generate_span_id,
        parent_span_id: context[:parent_span_id], kind: kind, sampled: context[:sampled],
        tracestate: context[:tracestate], attributes: attributes, links: links, start_time: start_time,
        reporter: ->(span) { export_span(span) }
      )
    end

    # True when everything buffered was accepted by the server.
    # rubocop:disable-next Naming/PredicateMethod
    def flush(timeout = @configuration.flush_timeout)
      drain(timeout, &:flush).all?
    end

    def close(timeout = @configuration.flush_timeout)
      AI::Call.finish_open(self) if defined?(AI::Call)
      drain(timeout, stop: true, &:close)
    end

    def metrics
      @metrics.snapshot
    end

    # The same counters for spans.
    def span_metrics
      @span_metrics.snapshot
    end

    def reset_metrics
      @metrics.reset
      @span_metrics.reset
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
    rescue StandardError, SystemStackError => e
      not_captured(e)
    end

    # Capture never raises into the application.
    def not_captured(error)
      @metrics.increment(:logs_dropped)
      debug_logger&.call("[logtide] entry dropped: #{error.class}")
      nil
    rescue ThreadError # capture from a signal handler
      nil
    end

    # Logs and spans are sent side by side, under one deadline. One result each.
    def drain(timeout, stop: false, &each_one)
      batchers = [@batcher, @span_batcher]
      return batchers.map(&each_one) unless batchers.all?(Transport::Batcher)

      flushes = batchers.map { |batcher| batcher.begin_flush(timeout) }
      results = batchers.zip(flushes).map { |batcher, flush| batcher.await(flush) }
      batchers.zip(flushes).each { |batcher, flush| batcher.shutdown(flush.deadline) } if stop
      results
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
        server_name: @configuration.hostname,
        hostname: @configuration.hostname,
        session_id: scope_value(scope, &:session_id),
        trace_id: trace_id || resolve_trace_id(scope),
        span_id: span_id || resolve_span_id(scope)
      )
    end

    # Resolution order: explicit per-entry > active span > active OpenTelemetry
    # span > scope trace context. Trace and span id always come from the same source.
    def resolve_trace_id(scope)
      active_ids(scope)&.first
    end

    def resolve_span_id(scope)
      active_ids(scope)&.last
    end

    def active_ids(scope)
      span = scope&.span
      return [span.trace_id, span.span_id] if span

      otel = Tracing::OtelBridge.current_context
      return [otel.trace_id, otel.span_id] if otel

      [scope.trace_id, scope.span_id] if scope&.trace_id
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
      sample_at?(@configuration.sample_rate)
    end

    def sample_at?(rate)
      return true if rate >= 1.0
      return false if rate <= 0

      @sampler.call < rate
    end

    def export_span(span)
      @span_batcher.enqueue(span)
    end

    def normalize_level(level)
      level = level.to_s
      LEVELS.include?(level) ? level : "info"
    end

    def build_batcher
      sender = Transport::HTTP.new(
        url: @configuration.ingest_url,
        api_key: @configuration.api_key,
        timeout: @configuration.request_timeout
      )
      build_transport_batcher(sender: sender, metrics: @metrics)
    end

    def build_span_batcher
      sender = Transport::Otlp.new(
        url: @configuration.otlp_traces_url,
        api_key: @configuration.api_key,
        timeout: @configuration.request_timeout,
        resource: {
          service_name: @configuration.service,
          environment: @configuration.environment,
          service_version: @configuration.release,
          host_name: @configuration.hostname
        }
      )
      build_transport_batcher(sender: sender, metrics: @span_metrics)
    end

    def build_transport_batcher(sender:, metrics:)
      # logs and spans share the key, and its one warning
      @auth_notice ||= Transport::AuthNotice.new
      Transport::Batcher.build(@configuration, sender: sender, metrics: metrics, logger: debug_logger,
                                               auth_notice: @auth_notice)
    end

    def debug_logger
      return nil unless @configuration.debug

      ->(message) { warn(message) }
    end
  end
end
