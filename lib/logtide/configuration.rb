# frozen_string_literal: true

require "socket"
require_relative "error"
require_relative "dsn"

module Logtide
  # Holds the SDK configuration and the exact spec defaults (004 section 2).
  #
  # Durations are expressed in seconds (Ruby has no duration type; seconds with
  # an optional fractional part is the idiomatic choice and matches sleep,
  # Net::HTTP timeouts, etc.).
  class Configuration
    INGEST_SUFFIX = "/api/v1/ingest"
    OTLP_TRACES_SUFFIX = "/v1/otlp/traces"

    attr_reader :api_url, :api_key, :service, :environment, :release, :hostname,
                :batch_size, :flush_interval, :max_buffer_size, :max_retries,
                :max_buffer_bytes, :max_batch_bytes, :request_timeout,
                :retry_delay, :max_backoff, :circuit_breaker_threshold,
                :circuit_breaker_reset, :flush_timeout, :max_breadcrumbs,
                :sample_rate, :traces_sample_rate, :global_metadata,
                :attach_stacktrace, :send_default_pii, :debug,
                :before_send, :before_breadcrumb

    # rubocop:disable-next Metrics/MethodLength
    def initialize(dsn: nil, api_url: nil, api_key: nil, service: nil,
                   environment: nil, release: nil, hostname: nil, server_name: nil,
                   batch_size: 100, flush_interval: 5, max_buffer_size: 20_000,
                   max_buffer_bytes: 16 * 1024 * 1024, max_batch_bytes: 5 * 1024 * 1024,
                   max_retries: 30, retry_delay: 1, max_backoff: 10, request_timeout: 30,
                   circuit_breaker_threshold: 5, circuit_breaker_reset: 10,
                   flush_timeout: 10, max_breadcrumbs: 100,
                   sample_rate: 1.0, traces_sample_rate: 1.0,
                   global_metadata: nil, attach_stacktrace: true,
                   send_default_pii: false, debug: false,
                   before_send: nil, before_breadcrumb: nil)
      resolve_endpoint(dsn, api_url, api_key)
      @service = require_service(service)
      @environment = environment
      @release = release
      @hostname = self.class.host_name(hostname.nil? ? server_name : hostname)

      @batch_size = batch_size.clamp(1, 1000)
      @max_buffer_bytes = max_buffer_bytes
      @max_batch_bytes = max_batch_bytes
      @request_timeout = request_timeout
      @flush_interval = flush_interval
      @max_buffer_size = max_buffer_size
      @max_retries = max_retries
      @retry_delay = retry_delay
      @max_backoff = max_backoff
      @circuit_breaker_threshold = circuit_breaker_threshold
      @circuit_breaker_reset = circuit_breaker_reset
      @flush_timeout = flush_timeout
      @max_breadcrumbs = max_breadcrumbs
      @sample_rate = sample_rate
      @traces_sample_rate = traces_sample_rate
      @global_metadata = global_metadata || {}
      @attach_stacktrace = attach_stacktrace
      @send_default_pii = send_default_pii
      @debug = debug
      @before_send = before_send
      @before_breadcrumb = before_breadcrumb
    end

    # The given name, else the system's; nil for an empty one, to send none.
    def self.host_name(given)
      name = Text.utf8((given.nil? ? Socket.gethostname : given).to_s)
      name unless name.nil? || name.empty?
    rescue SystemCallError, SocketError
      nil
    end

    # The former name of `hostname`.
    def server_name
      hostname
    end

    def ingest_url
      "#{@api_url}#{INGEST_SUFFIX}"
    end

    def otlp_traces_url
      "#{@api_url}#{OTLP_TRACES_SUFFIX}"
    end

    private

    def resolve_endpoint(dsn, api_url, api_key)
      if dsn
        parsed = DSN.parse(dsn)
        @api_url = parsed.base_url
        @api_key = parsed.api_key
      elsif api_url && api_key
        @api_url = normalize_base_url(api_url)
        @api_key = api_key
      else
        raise ConfigurationError, "either dsn or both api_url and api_key are required"
      end
    end

    def normalize_base_url(url)
      url.to_s.delete_suffix("/").delete_suffix(INGEST_SUFFIX)
    end

    def require_service(service)
      raise ConfigurationError, "service is required" if service.nil? || service.to_s.empty?

      service.to_s
    end
  end
end
