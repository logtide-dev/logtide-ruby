# frozen_string_literal: true

module Logtide
  module Rack
    # Rack middleware. Per request it clones the hub for isolation, reads the
    # inbound traceparent, starts a SERVER span, tags the scope, records request
    # and response breadcrumbs, emits a request log, and captures unhandled
    # exceptions before re-raising them (it never swallows errors).
    #
    # The span is named `{METHOD} {route}` once the route is known (after the app
    # ran) and just `{METHOD}` when it is not, so span names stay low cardinality.
    # The route comes from env["logtide.route"], Sinatra, or Rails. When an
    # OpenTelemetry span is already active the middleware does not start a second
    # server span: it names and annotates that one.
    class Middleware
      DEFAULT_SKIP_PATHS = %w[/health /healthz].freeze

      # Redacted by default so secrets never reach captured data.
      SENSITIVE_HEADERS = %w[
        authorization cookie set-cookie x-api-key x-auth-token proxy-authorization
      ].freeze

      # Per request tracing state: our server span (nil under OpenTelemetry), the
      # active OpenTelemetry span (nil without), and the mount prefix seen on entry.
      Trace = Struct.new(:span, :otel, :mount)
      private_constant :Trace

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
          mount = env["SCRIPT_NAME"].to_s
          otel = Tracing::OtelBridge.current_span
          trace = Trace.new(setup_scope(hub, env, otel), otel, mount)
          handle(hub, env, start, trace)
        end
      end

      private

      def handle(hub, env, start, trace)
        begin
          response = @app.call(env)
        rescue Exception => e # rubocop:disable Lint/RescueException
          closing(trace, :error) { on_error(hub, env, e, duration_ms(start), trace) }
          raise
        end
        closing(trace) { finish(hub, env, response[0], duration_ms(start), trace) }
        response
      end

      # Our own bookkeeping never changes the outcome of the request, and the
      # span ends even when it fails (finishing twice is a no-op).
      def closing(trace, status = nil)
        yield
      rescue StandardError
        nil
      ensure
        trace.span&.finish(status)
      end

      def setup_scope(hub, env, otel)
        method = request_method(env)
        path = env["PATH_INFO"].to_s
        hub.configure_scope { |scope| scope.set_tag("http.method", method) }
        hub.add_breadcrumb(breadcrumb("request", "#{method} #{path}", { "method" => method }))
        return nil if otel

        apply_trace_context(hub, env)
        hub.start_span(method, kind: :server, attributes: request_attributes(env, method, path))
      rescue StandardError
        nil
      end

      def request_attributes(env, method, path)
        attributes = { "http.method" => method, "http.target" => path }
        scheme = env["rack.url_scheme"]
        host = env["HTTP_HOST"] || env["SERVER_NAME"]
        attributes["http.scheme"] = scheme if scheme
        attributes["http.host"] = host if host
        attributes["logtide.legacy_trace_id"] = env["HTTP_X_TRACE_ID"] if legacy_trace_id_dropped?(env)
        attributes
      end

      def legacy_trace_id_dropped?(env)
        legacy = env["HTTP_X_TRACE_ID"]
        legacy && !Tracing::Propagation.parse_traceparent(env["HTTP_TRACEPARENT"]) &&
          Tracing.normalize_trace_id(legacy).nil?
      end

      # An inbound traceparent (id, sampled flag, tracestate) is the remote
      # parent. A legacy X-Trace-ID only supplies the trace id, and only when it
      # is a valid one; it never produces a parent span id.
      def apply_trace_context(hub, env)
        parsed = Tracing::Propagation.parse_traceparent(env["HTTP_TRACEPARENT"])
        if parsed
          tracestate = env["HTTP_TRACESTATE"].to_s.strip
          tracestate = nil if tracestate.empty?
          hub.configure_scope do |scope|
            scope.set_trace_context(parsed.trace_id, parsed.parent_span_id, sampled: parsed.sampled,
                                                                            tracestate: tracestate)
          end
        elsif (legacy = Tracing.normalize_trace_id(env["HTTP_X_TRACE_ID"]))
          # Treated as a trace id only: no parent span, decided like a root.
          hub.configure_scope { |scope| scope.set_trace_context(legacy, nil) }
        end
      end

      def finish(hub, env, status, duration, trace)
        route = resolve_route(env, trace.mount)
        hub.configure_scope do |scope|
          scope.set_tag("http.route", route) if route
          scope.set_tag("http.status_code", status.to_s)
          scope.set_tag("duration_ms", duration.to_s)
        end
        hub.add_breadcrumb(breadcrumb("response", "#{status} #{env["PATH_INFO"]}",
                                      { "status_code" => status, "duration_ms" => duration }))
        annotate(trace, env, route, status)
        if @capture_request_logs
          hub.capture_log("info", "#{request_method(env)} #{route || env["PATH_INFO"]}",
                          { "http.status_code" => status, "duration_ms" => duration })
        end
        trace.span&.finish(status.to_i >= 500 ? :error : :ok)
      end

      def on_error(hub, env, error, duration, trace)
        route = resolve_route(env, trace.mount)
        status = error_status(error)
        hub.configure_scope do |scope|
          scope.set_tag("http.route", route) if route
          scope.set_tag("http.status_code", status.to_s)
          scope.set_tag("duration_ms", duration.to_s)
        end
        annotate(trace, env, route, status)
        trace.span&.record_exception(error)
        hub.capture_exception(error)
        # an error Rails answers with a 4xx (record not found, no route) is no server error
        trace.span&.finish(status >= 500 ? :error : :ok)
      end

      # Names the server span and sets the route and status code. The route is
      # only known now, after the app ran.
      def annotate(trace, env, route, status)
        span = trace.span
        otel = trace.otel
        name = route ? "#{request_method(env)} #{route}" : request_method(env)
        if span
          span.set_name(name)
          span.set_attribute("http.route", route) if route
          span.set_attribute("http.status_code", status.to_i)
        elsif otel
          annotate_otel(otel, name, route, status)
        end
      end

      def annotate_otel(otel, name, route, status)
        otel.name = name
        otel.set_attribute("http.route", route) if route
        otel.set_attribute("http.status_code", status.to_i)
        otel.status = ::OpenTelemetry::Trace::Status.error("HTTP #{status}") if status.to_i >= 500
      rescue StandardError
        nil
      end

      # The status the framework will answer with for an escaping error: Rails maps
      # some errors (routing, record not found) to 4xx; anything else is a 500.
      def error_status(error)
        return 500 unless defined?(::ActionDispatch::ExceptionWrapper)

        ::ActionDispatch::ExceptionWrapper.status_code_for_exception(error.class.name).to_i
      rescue StandardError
        500
      end

      def breadcrumb(category, message, data)
        Breadcrumb.new(type: "http", category: category, message: message, data: data)
      end

      def request_method(env)
        env["REQUEST_METHOD"].to_s
      end

      # The route template, or nil when none is known. Plain Rack only knows the
      # raw path, which is not a route: frameworks supply the pattern via env
      # (logtide.route, Sinatra, Rails). Router mount prefixes are added when the
      # middleware sat inside the mounted app.
      def resolve_route(env, mount)
        pattern = env["logtide.route"] || sinatra_route(env) || rails_route(env)
        return nil if pattern.nil? || pattern.to_s.empty?

        pattern = pattern.to_s.sub("(.:format)", "")
        return pattern if mount.empty? || !pattern.start_with?("/") || pattern.start_with?("#{mount}/")

        "#{mount}#{pattern}"
      rescue StandardError
        nil
      end

      def sinatra_route(env)
        route = env["sinatra.route"]
        route&.sub(/\A[A-Z]+ /, "")
      end

      def rails_route(env)
        pattern = env["action_dispatch.route_uri_pattern"] || env["action_dispatch.route"]&.path
        pattern = pattern.spec.to_s if pattern.respond_to?(:spec)
        return pattern if pattern

        params = env["action_dispatch.request.path_parameters"]
        return nil unless params && params[:controller] && params[:action]

        "#{params[:controller]}##{params[:action]}"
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
