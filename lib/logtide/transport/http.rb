# frozen_string_literal: true

require "net/http"
require "openssl"
require "uri"
require "json"
require "zlib"
require "stringio"
require "time"
require "timeout"
require_relative "../error"
require_relative "../version"
require_relative "encoder"

module Logtide
  module Transport
    # Raised when a batch cannot be delivered due to a network/transport problem.
    # These failures are retryable (spec 002 section 6).
    class NetworkError < Logtide::Error; end

    # The outcome of a single delivery attempt.
    Response = Struct.new(:status, :retry_after, keyword_init: true)

    # What a request can fail with before an answer arrives.
    # Stateless HTTP sender: one POST per batch to the ingest endpoint
    # (spec 002 sections 1-4). Buffering, batching and retries live in the
    # Batcher; this class just speaks HTTP and never raises for HTTP status codes.
    class HTTP
      GZIP_THRESHOLD = 1024 * 1024
      USER_AGENT = "logtide-ruby/#{Logtide::VERSION}".freeze

      NETWORK_ERRORS = [
        SystemCallError, SocketError, Timeout::Error, IOError, OpenSSL::SSL::SSLError,
        Net::ProtocolError, Net::HTTPBadResponse, Zlib::Error
      ].freeze

      def self.retry_after(value)
        return nil if value.nil? || value.empty?
        return value.to_i if value.match?(/\A\d+\z/)

        [(Time.httpdate(value) - Time.now).ceil, 0].max
      rescue ArgumentError
        nil
      end

      def initialize(url:, api_key:, timeout: 30)
        @uri = URI.parse(url)
        @api_key = api_key
        @timeout = timeout
      end

      def encode(entry)
        Encoder.log_entry(entry)
      end

      # Delivers the batch (entries, or their JSON) and returns a Response, or
      # raises NetworkError.
      def deliver(logs)
        entries = logs.map { |entry| entry.is_a?(String) ? entry : encode(entry) }
        response = Timeout.timeout(@timeout) { client.request(build_request("{\"logs\":[#{entries.join(",")}]}")) }
        Response.new(status: response.code.to_i, retry_after: HTTP.retry_after(response["retry-after"]))
      rescue *NETWORK_ERRORS => e
        raise NetworkError, e.message
      end

      private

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
        if body.bytesize > GZIP_THRESHOLD
          request["Content-Encoding"] = "gzip"
          request.body = gzip(body)
        else
          request.body = body
        end
        request
      end

      def gzip(data)
        io = StringIO.new
        writer = Zlib::GzipWriter.new(io)
        writer.write(data)
        writer.close
        io.string
      end
    end
  end
end
