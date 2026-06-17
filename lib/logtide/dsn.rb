# frozen_string_literal: true

require "uri"
require_relative "error"

module Logtide
  # A parsed DSN: scheme://apiKey@host[:port][/base-path] (spec 002 section 3).
  # The base path prefix is preserved; the ingest/OTLP suffixes are appended by
  # the configuration, never carried here.
  class DSN
    INGEST_SUFFIX = "/api/v1/ingest"

    attr_reader :api_key, :base_url

    def self.parse(dsn)
      new(dsn)
    end

    def initialize(dsn)
      uri = parse_uri(dsn)
      validate!(uri)
      @api_key = uri.userinfo
      @base_url = build_base_url(uri)
    end

    private

    def parse_uri(dsn)
      URI.parse(dsn.to_s)
    rescue URI::InvalidURIError => e
      raise ConfigurationError, "invalid DSN: #{e.message}"
    end

    def validate!(uri)
      raise ConfigurationError, "invalid DSN: scheme must be http or https" unless %w[http https].include?(uri.scheme)
      raise ConfigurationError, "invalid DSN: missing host" if uri.host.nil? || uri.host.empty?
      raise ConfigurationError, "invalid DSN: missing api key" if uri.userinfo.nil? || uri.userinfo.empty?
    end

    def build_base_url(uri)
      authority = uri.host
      authority = "#{authority}:#{uri.port}" if uri.port && !default_port?(uri)
      path = normalize_path(uri.path)
      "#{uri.scheme}://#{authority}#{path}"
    end

    def default_port?(uri)
      (uri.scheme == "https" && uri.port == 443) || (uri.scheme == "http" && uri.port == 80)
    end

    def normalize_path(path)
      path = path.to_s.delete_suffix("/")
      path.delete_suffix(INGEST_SUFFIX)
    end
  end
end
