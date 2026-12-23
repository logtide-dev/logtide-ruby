# frozen_string_literal: true

require_relative "logtide/version"
require_relative "logtide/text"
require_relative "logtide/error"
require_relative "logtide/dsn"
require_relative "logtide/configuration"
require_relative "logtide/circuit_breaker"
require_relative "logtide/retry_policy"
require_relative "logtide/metrics"
require_relative "logtide/transport/buffer"
require_relative "logtide/transport/http"
require_relative "logtide/transport/batcher"
require_relative "logtide/structured_exception"
require_relative "logtide/breadcrumb"
require_relative "logtide/tracing"
require_relative "logtide/tracing/span"
require_relative "logtide/tracing/sampling"
require_relative "logtide/tracing/context"
require_relative "logtide/tracing/otel_bridge"
require_relative "logtide/transport/otlp"
require_relative "logtide/scope"
require_relative "logtide/event"
require_relative "logtide/client"
require_relative "logtide/hub"
require_relative "logtide/logger_bridge"
require_relative "logtide/ai"
require_relative "logtide/rack/middleware"
require_relative "logtide/rails/railtie" if defined?(Rails::Railtie)

# LogTide SDK for Ruby. The module-level methods are the documented entry point
# (spec 004 section 1); they delegate to the current Hub.
module Logtide
  extend AI::Delegators

  class << self
    # Initialise the SDK and bind the global Hub. Returns the Hub.
    def init(**options)
      hub = Hub.new(Client.new(Configuration.new(**options)))
      @main_hub = hub
      register_shutdown
      hub
    end

    def main_hub
      @main_hub ||= Hub.new(nil)
    end

    def current_hub
      Thread.current[:logtide_hub] || main_hub
    end

    def current_hub=(hub)
      Thread.current[:logtide_hub] = hub
    end

    # Run a block with a per-request hub cloned from the main hub, then restore
    # the previous hub. Used by framework middleware for request isolation.
    def with_request_hub
      previous = Thread.current[:logtide_hub]
      self.current_hub = main_hub.clone
      yield current_hub
    ensure
      Thread.current[:logtide_hub] = previous
    end

    def capture_log(level, message, metadata = nil, **opts)
      current_hub.capture_log(level, message, metadata, **opts)
    end

    def debug(message, metadata = nil, **opts)
      capture_log("debug", message, metadata, **opts)
    end

    def info(message, metadata = nil, **opts)
      capture_log("info", message, metadata, **opts)
    end

    def warn(message, metadata = nil, **opts)
      capture_log("warn", message, metadata, **opts)
    end

    def error(message, metadata_or_exception = nil, **opts)
      if metadata_or_exception.is_a?(Exception)
        return capture_exception(metadata_or_exception, message: message, level: "error", **opts)
      end

      capture_log("error", message, metadata_or_exception, **opts)
    end

    def critical(message, metadata_or_exception = nil, **opts)
      if metadata_or_exception.is_a?(Exception)
        return capture_exception(metadata_or_exception, message: message, level: "critical", **opts)
      end

      capture_log("critical", message, metadata_or_exception, **opts)
    end

    def capture_exception(exception, **opts)
      current_hub.capture_exception(exception, **opts)
    end
    alias capture_error capture_exception

    def configure_scope(&)
      current_hub.configure_scope(&)
    end

    def with_scope(&)
      current_hub.with_scope(&)
    end

    def add_breadcrumb(breadcrumb)
      current_hub.add_breadcrumb(breadcrumb)
    end

    def start_span(name, ...)
      current_hub.start_span(name, ...)
    end

    def trace_propagation_headers
      current_hub.trace_propagation_headers
    end

    def set_user(user)
      configure_scope { |scope| scope.set_user(user) }
    end

    def set_tag(key, value)
      configure_scope { |scope| scope.set_tag(key, value) }
    end

    def flush(timeout = nil)
      current_hub.flush(timeout)
    end

    def close(timeout = nil)
      current_hub.close(timeout)
    end

    def get_metrics
      current_hub.client&.metrics
    end

    def get_span_metrics
      current_hub.client&.span_metrics
    end

    # Test/teardown seam: drop the bound hubs.
    def reset!
      Thread.current[:logtide_hub] = nil
      @main_hub = nil
    end

    private

    def register_shutdown
      return if @shutdown_registered

      @shutdown_registered = true
      at_exit { @main_hub&.close }
    end
  end
end
