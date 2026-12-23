# frozen_string_literal: true

# OpenTelemetry tracing preset for LogTide. One call configures the official
# OpenTelemetry SDK to export spans to a LogTide instance. Logs captured by this
# SDK inside an active OpenTelemetry span carry its trace_id and span_id.
#
#   require "logtide/opentelemetry"
#
#   provider = Logtide::Otel.configure_tracing(
#     dsn: ENV["LOGTIDE_DSN"], service: "checkout", environment: "production"
#   )
#
# OpenTelemetry is an optional dependency: add `opentelemetry-sdk` and
# `opentelemetry-exporter-otlp` to your Gemfile. The runtime of the logtide gem
# itself only uses the standard library.
begin
  require "opentelemetry/sdk"
  require "opentelemetry/exporter/otlp"
rescue LoadError => e
  raise LoadError,
        "logtide/opentelemetry needs the OpenTelemetry gems. Add " \
        "`gem \"opentelemetry-sdk\"` and `gem \"opentelemetry-exporter-otlp\"` to your Gemfile " \
        "(#{e.message})"
end

require "logtide"

module Logtide
  # OpenTelemetry integration. Named Otel (not OpenTelemetry) so it never
  # shadows the ::OpenTelemetry constant inside the Logtide namespace.
  module Otel
    # Root sampler for the parent-based sampler: keeps a trace when the last 14
    # hex digits of its trace id are at or above the threshold, and tags sampled
    # roots of a fractional rate with `ot=th:<threshold>` in the tracestate so
    # LogTide can scale counts.
    class TraceIdSampler
      def initialize(rate)
        @rate = rate
        @tracestate = Logtide::Tracing::Sampling.tracestate(rate)
        @description = format("LogtideTraceIdSampler{%.6f}", rate)
      end

      attr_reader :description

      def should_sample?(trace_id:, parent_context:, **)
        current = ::OpenTelemetry::Trace.current_span(parent_context).context.tracestate
        return result(::OpenTelemetry::SDK::Trace::Samplers::Decision::DROP, current) unless keep?(trace_id)

        result(::OpenTelemetry::SDK::Trace::Samplers::Decision::RECORD_AND_SAMPLE, with_threshold(current))
      end

      private

      def keep?(trace_id)
        Logtide::Tracing::Sampling.keep?(trace_id.unpack1("H*"), @rate)
      end

      def with_threshold(tracestate)
        return tracestate unless @tracestate

        tracestate.set_value("ot", @tracestate.delete_prefix("ot="))
      end

      def result(decision, tracestate)
        ::OpenTelemetry::SDK::Trace::Samplers::Result.new(decision: decision, tracestate: tracestate)
      end
    end

    class << self
      # Builds a TracerProvider with the LogTide resource identity, a
      # parent-based sampler (roots decided by trace id), and a batching OTLP/HTTP
      # exporter to `{api_url}/v1/otlp/traces` with the X-API-Key header. Installs
      # it as the global provider and registers the W3C trace context propagator
      # (unless `set_global: false`). Returns the provider; call
      # `provider.shutdown` on exit.
      #
      # Pass `dsn:` or both `api_url:` and `api_key:`.
      def configure_tracing(service:, dsn: nil, api_url: nil, api_key: nil, environment: nil,
                            release: nil, hostname: nil, traces_sample_rate: 1.0, set_global: true)
        api_url, api_key = resolve_endpoint(dsn, api_url, api_key)
        unless (0.0..1.0).cover?(traces_sample_rate)
          raise ArgumentError,
                "traces_sample_rate must be between 0.0 and 1.0"
        end

        attributes = identity(service, environment, release, hostname)
        provider = build_provider(attributes, traces_sample_rate, api_url, api_key)
        install_globally(provider) if set_global
        provider
      end

      private

      def resolve_endpoint(dsn, api_url, api_key)
        if dsn
          parsed = Logtide::DSN.parse(dsn)
          return [api_url || parsed.base_url, api_key || parsed.api_key]
        end
        raise ArgumentError, "either dsn or both api_url and api_key are required" unless api_url && api_key

        [api_url.to_s.delete_suffix("/").delete_suffix(Logtide::Configuration::INGEST_SUFFIX), api_key]
      end

      def identity(service, environment, release, hostname)
        {
          "service.name" => service.to_s,
          "deployment.environment" => environment&.to_s,
          "service.version" => release&.to_s,
          "host.name" => Logtide::Configuration.host_name(hostname)
        }.compact
      end

      def build_provider(attributes, rate, api_url, api_key)
        exporter = ::OpenTelemetry::Exporter::OTLP::Exporter.new(
          endpoint: "#{api_url}#{Logtide::Configuration::OTLP_TRACES_SUFFIX}",
          headers: { "X-API-Key" => api_key }
        )
        provider = ::OpenTelemetry::SDK::Trace::TracerProvider.new(
          resource: ::OpenTelemetry::SDK::Resources::Resource.create(attributes),
          sampler: parent_based(rate)
        )
        provider.add_span_processor(::OpenTelemetry::SDK::Trace::Export::BatchSpanProcessor.new(exporter))
        provider
      end

      def parent_based(rate)
        samplers = ::OpenTelemetry::SDK::Trace::Samplers
        samplers::ParentBased.new(TraceIdSampler.new(rate), samplers::ALWAYS_ON, samplers::ALWAYS_OFF,
                                  samplers::ALWAYS_ON, samplers::ALWAYS_OFF)
      end

      def install_globally(provider)
        ::OpenTelemetry.tracer_provider = provider
        ::OpenTelemetry.propagation = ::OpenTelemetry::Trace::Propagation::TraceContext.text_map_propagator
      end
    end
  end
end
