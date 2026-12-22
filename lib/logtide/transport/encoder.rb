# frozen_string_literal: true

require "json"

module Logtide
  module Transport
    # Turns one entry into JSON on its own, so that a bad one cannot cost the
    # batch it is in.
    module Encoder
      MAX_DEPTH = 90
      MAX_ENTRY_BYTES = 100 * 1024
      TRIM_TO = [8192, 1024, 128].freeze

      module_function

      # nil when the entry cannot be serialised at all.
      def json(entry)
        JSON.generate(entry)
      rescue StandardError, SystemStackError
        begin
          JSON.generate(clean(entry))
        rescue StandardError, SystemStackError
          nil
        end
      end

      # A log entry over ~100 KiB has its long metadata values cut, and says so.
      def log_entry(entry)
        data = json(entry)
        return data unless data && data.bytesize > MAX_ENTRY_BYTES

        parsed = JSON.parse(data)
        metadata = parsed["metadata"]
        return data unless metadata.is_a?(Hash)

        TRIM_TO.each do |length|
          parsed["metadata"] = trim(metadata, length).merge("_truncated" => true)
          data = JSON.generate(parsed)
          break if data.bytesize <= MAX_ENTRY_BYTES
        end
        data
      end

      def trim(value, length)
        case value
        when String then value.length > length ? value[0, length] : value
        when Array then value.first(length).map { |item| trim(item, length) }
        when Hash then value.transform_values { |item| trim(item, length) }
        else value
        end
      end

      def clean(value, seen = {}.compare_by_identity)
        case value
        when Hash, Array then container(value, seen)
        when String then text(value)
        when Float then value.finite? ? value : value.to_s
        when Integer, true, false, nil then value
        else readable(value)
        end
      end

      def container(value, seen)
        return "[circular]" if seen.key?(value)
        return "[unreadable]" if seen.size >= MAX_DEPTH

        seen[value] = true
        begin
          return value.map { |item| clean(item, seen) } if value.is_a?(Array)

          value.to_h { |key, item| [text(key.to_s), clean(item, seen)] }
        ensure
          seen.delete(value)
        end
      end

      def text(string)
        utf8 = string.encoding == Encoding::UTF_8 ? string : string.dup.force_encoding(Encoding::UTF_8)
        utf8.scrub
      end

      def readable(value)
        text(value.to_s)
      rescue StandardError
        "[unreadable]"
      end
    end
  end
end
