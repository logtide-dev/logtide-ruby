# frozen_string_literal: true

require "net/http"
require "uri"
require "json"
require "time"
require "timeout"
require_relative "http"

module Logtide
  module Transport
    # Exports spans as OTLP/JSON to /v1/otlp/traces (spec 005 section 3).
    # Shares the retryable/network-error contract with the log transport.
    class Otlp
      USER_AGENT = "logtide-ruby/#{Logtide::VERSION}".freeze
      SCOPE = { "name" => "logtide", "version" => Logtide::VERSION }.freeze

      def initialize(url:, api_key:, resource:, timeout: 10)
        @uri = URI.parse(url)
        @api_key = api_key
        @resource = resource
        @timeout = timeout
      end

      def deliver(spans)
        body = JSON.generate(payload(spans))
        response = client.request(build_request(body))
        Response.new(status: response.code.to_i, retry_after: nil)
      rescue *HTTP::NETWORK_ERRORS => e
        raise NetworkError, e.message
      end

      private

      def payload(spans)
        {
          "resourceSpans" => [
            {
              "resource" => { "attributes" => resource_attributes },
              "scopeSpans" => [{ "scope" => SCOPE, "spans" => spans.map(&:to_otlp) }]
            }
          ]
        }
      end

      def resource_attributes
        [
          string_attribute("service.name", @resource[:service_name]),
          string_attribute("deployment.environment", @resource[:environment]),
          string_attribute("service.version", @resource[:service_version])
        ].compact
      end

      def string_attribute(key, value)
        return nil if value.nil?

        { "key" => key, "value" => { "stringValue" => value.to_s } }
      end

      def client
        http = Net::HTTP.new(@uri.host, @uri.port)
        http.use_ssl = @uri.scheme == "https"
        http.open_timeout = @timeout
        http.read_timeout = @timeout
        http.write_timeout = @timeout if http.respond_to?(:write_timeout=)
        http
      end

      def build_request(body)
        request = Net::HTTP::Post.new(@uri.request_uri)
        request["X-API-Key"] = @api_key
        request["Content-Type"] = "application/json"
        request["User-Agent"] = USER_AGENT
        request.body = body
        request
      end
    end
  end
end
