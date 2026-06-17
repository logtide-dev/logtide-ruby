# frozen_string_literal: true

module Logtide
  module Rack
    # Rack middleware (spec 004 section 6). Per request it clones the hub for
    # isolation, reads the inbound traceparent, tags the scope, records request
    # and response breadcrumbs, emits a request log, and captures unhandled
    # exceptions before re-raising them (it never swallows errors).
    class Middleware
      DEFAULT_SKIP_PATHS = %w[/health /healthz].freeze

      # Redacted by default so secrets never reach captured data (spec 004 section 6).
      SENSITIVE_HEADERS = %w[
        authorization cookie set-cookie x-api-key x-auth-token proxy-authorization
      ].freeze

      def initialize(app, skip_paths: DEFAULT_SKIP_PATHS, capture_request_logs: true)
        @app = app
        @skip_paths = skip_paths
        @capture_request_logs = capture_request_logs
      end

      def call(env)
        path = env["PATH_INFO"].to_s
        return @app.call(env) if @skip_paths.include?(path)

        Logtide.with_request_hub do |hub|
          start = monotonic
          setup_scope(hub, env)
          handle(hub, env, start)
        end
      end

      private

      def handle(hub, env, start)
        status, headers, body = @app.call(env)
        finish(hub, env, status, duration_ms(start))
        [status, headers, body]
      rescue Exception => e # rubocop:disable Lint/RescueException
        on_error(hub, e, duration_ms(start))
        raise
      end

      def setup_scope(hub, env)
        method = request_method(env)
        path = env["PATH_INFO"].to_s
        hub.configure_scope do |scope|
          apply_trace_context(scope, env)
          scope.set_tag("http.method", method)
          scope.set_tag("http.route", route(env))
        end
        hub.add_breadcrumb(breadcrumb("request", "#{method} #{path}", { "method" => method }))
      end

      def apply_trace_context(scope, env)
        parsed = Tracing::Propagation.parse_traceparent(env["HTTP_TRACEPARENT"])
        if parsed
          scope.set_trace_context(parsed.trace_id, Tracing.generate_span_id)
        elsif (legacy = env["HTTP_X_TRACE_ID"])
          scope.set_trace_context(legacy, Tracing.generate_span_id)
        else
          scope.set_trace_context(Tracing.generate_trace_id, Tracing.generate_span_id)
        end
      end

      def finish(hub, env, status, duration)
        hub.configure_scope do |scope|
          scope.set_tag("http.status_code", status.to_s)
          scope.set_tag("duration_ms", duration.to_s)
        end
        hub.add_breadcrumb(breadcrumb("response", "#{status} #{env["PATH_INFO"]}",
                                      { "status_code" => status, "duration_ms" => duration }))
        return unless @capture_request_logs

        hub.capture_log("info", "#{request_method(env)} #{route(env)}",
                        { "http.status_code" => status, "duration_ms" => duration })
      end

      def on_error(hub, error, duration)
        hub.configure_scope do |scope|
          scope.set_tag("http.status_code", "500")
          scope.set_tag("duration_ms", duration.to_s)
        end
        hub.capture_exception(error)
      end

      def breadcrumb(category, message, data)
        Breadcrumb.new(type: "http", category: category, message: message, data: data)
      end

      def request_method(env)
        env["REQUEST_METHOD"].to_s
      end

      # Plain Rack only knows the raw path; framework integrations supply the
      # route pattern via env (e.g. Rails sets the matched route).
      def route(env)
        env["logtide.route"] || env["sinatra.route"] || env["PATH_INFO"].to_s
      end

      def duration_ms(start)
        ((monotonic - start) * 1000).round
      end

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
