# frozen_string_literal: true

require "time"

module Logtide
  # A single log entry in the LogTide wire format (spec 003).
  #
  # The wire format is strict: the backend keeps only the top-level fields
  # time|service|level|message|metadata|trace_id|span_id|session_id and silently
  # strips everything else, so all extra data is nested under metadata.
  class Event
    SDK_NAME = "logtide-ruby"
    # The longest top-level `hostname` the server takes.
    MAX_HOSTNAME = 255
    # Nesting beyond this is cut, like a cycle.
    MAX_DEPTH = 80

    # Reserved metadata keys the SDK populates from structured inputs (003 section 3).
    # `sdk` is handled separately: a caller-provided value wins, so it is never
    # namespaced.
    RESERVED_KEYS = %w[exception breadcrumbs tags user event_id release environment server_name].freeze

    attr_reader :service, :level, :message, :time, :metadata,
                :trace_id, :span_id, :session_id

    def initialize(service:, level:, message:, metadata: nil, time: nil,
                   tags: nil, user: nil, breadcrumbs: nil, exception: nil,
                   event_id: nil, release: nil, environment: nil, server_name: nil, hostname: nil,
                   trace_id: nil, span_id: nil, session_id: nil)
      @service = service
      @level = level.to_s
      @message = message
      @time = time || Time.now.utc
      @metadata = metadata || {}
      @reserved = {
        "tags" => tags, "user" => user, "breadcrumbs" => breadcrumbs,
        "exception" => exception, "event_id" => event_id, "release" => release,
        "environment" => environment, "server_name" => server_name
      }.compact
      @hostname = hostname
      @trace_id = trace_id
      @span_id = span_id
      @session_id = session_id
    end

    # Build the JSON-ready Hash sent on the wire.
    def to_wire
      wire = {
        "time" => format_time(@time),
        "service" => Text.readable(@service.to_s),
        "level" => @level,
        "message" => text_of(@message),
        "metadata" => build_metadata
      }
      add_hostname(wire) if @hostname
      wire["trace_id"] = @trace_id if @trace_id
      wire["span_id"] = @span_id if @span_id
      wire["session_id"] = @session_id if @session_id
      wire
    end

    private

    def build_metadata
      metadata = sanitize(@metadata)
      reserved = sanitize(@reserved)

      # The SDK owns the reserved keys; a colliding user value is namespaced
      # rather than dropped or allowed to overwrite the SDK value.
      reserved.each_key do |key|
        metadata["user_data_#{key}"] = metadata.delete(key) if metadata.key?(key)
      end
      metadata.merge!(reserved)

      # `sdk`: caller value wins, default stamp otherwise.
      metadata["sdk"] ||= { "name" => SDK_NAME, "version" => Logtide::VERSION }
      metadata
    end

    # At the top level for servers from 1.10, and in the metadata for older
    # ones, which strip it. A `hostname` in the entry's own metadata wins.
    def add_hostname(wire)
      name = (wire["metadata"]["hostname"] ||= @hostname)
      name = @hostname unless name.is_a?(String) && !name.empty?
      wire["hostname"] = name[0, MAX_HOSTNAME]
    end

    def text_of(message)
      Text.readable(message.is_a?(String) ? message : safe_to_s(message))
    end

    def format_time(time)
      time.utc.strftime("%Y-%m-%dT%H:%M:%S.%LZ")
    end

    # Produce a JSON-safe deep copy: stringify keys, break cycles, replace
    # binary/unserialisable values rather than raising (003 section 8, C17).
    def sanitize(value, seen = nil)
      case value
      when Hash
        seen = guard_cycle(value, seen) or return "[Circular]"
        value.each_with_object({}) { |(k, v), out| out[Text.of(k.to_s)] = sanitize(v, seen) }
      when Array
        seen = guard_cycle(value, seen) or return "[Circular]"
        value.map { |v| sanitize(v, seen) }
      when String
        Text.of(value)
      when Integer
        Text.integer(value)
      when Float, true, false, nil
        value
      when Symbol
        Text.of(value.to_s)
      when Time
        format_time(value)
      else
        Text.of(safe_to_s(value))
      end
    end

    def guard_cycle(value, seen)
      seen ||= {}.compare_by_identity
      return nil if seen.key?(value) || seen.size >= MAX_DEPTH

      seen.dup.tap { |copy| copy[value] = true }
    end

    def safe_to_s(obj)
      obj.to_s
    rescue StandardError
      obj.class.name
    end
  end
end
