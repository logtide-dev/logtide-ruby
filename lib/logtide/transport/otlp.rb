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

      def initialize(url:, api_key:, resource:, timeout: 30)
        @uri = URI.parse(url)
        @api_key = api_key
        @resource = resource
        @timeout = timeout
      end

      def encode(span)
        Encoder.json(span.respond_to?(:to_otlp) ? span.to_otlp : span)
      end

      # The bytes of a body besides its spans.
      def overhead
        envelope.sum(&:bytesize)
      end

      def deliver(spans)
        head, tail = envelope
        body = "#{head}#{spans.map { |span| span.is_a?(String) ? span : encode(span) }.join(",")}#{tail}"
        response = Timeout.timeout(@timeout) { client.request(build_request(body)) }
        Response.new(status: response.code.to_i, retry_after: HTTP.retry_after(response["retry-after"]))
      rescue *HTTP::NETWORK_ERRORS => e
        raise NetworkError, e.message
      end

      private

      # The JSON around the spans, split where they go.
      def envelope
        @envelope ||= begin
          scope = { "scope" => SCOPE, "spans" => [] }
          resource = { "attributes" => resource_attributes }
          json = Encoder.json("resourceSpans" => [{ "resource" => resource, "scopeSpans" => [scope] }])
          cut = json.rindex("[]") + 1
          [json[0...cut], json[cut..]]
        end
      end

      def resource_attributes
        [
          string_attribute("service.name", @resource[:service_name]),
          string_attribute("deployment.environment", @resource[:environment]),
          string_attribute("service.version", @resource[:service_version]),
          string_attribute("host.name", @resource[:host_name])
        ].compact
      end

      def string_attribute(key, value)
        return nil if value.nil?

        { "key" => key, "value" => { "stringValue" => Logtide::Text.readable(value.to_s) } }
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
