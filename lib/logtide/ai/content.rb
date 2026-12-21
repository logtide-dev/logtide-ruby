# frozen_string_literal: true

require "json"

module Logtide
  module AI
    # Message content as OpenTelemetry GenAI JSON. Files are replaced by their
    # type and size, URLs are removed at any depth, and each attribute is kept
    # under a length limit. Nothing here runs unless content capture is on.
    module Content
      MAX_LENGTH = 10_240
      MAX_DEPTH = 32
      WHOLE_DATA_URL = %r{\Adata:[^,\s]*;base64,[\w+/=-]*\z}
      BASE64 = %r{\A[A-Za-z0-9+/_-]{256,}={0,2}\z}
      # `type` of parts that stand for an image, a file or a link, in any spelling.
      FILE_PARTS = %w[blob uri url base64 file image document audio video image_url input_image input_file
                      input_audio resource resource_link].freeze
      # Where such a part carries its bytes or its link.
      BYTE_KEYS = %w[data file_data content blob].freeze
      LINK_KEYS = %w[uri url file_url image_url file_uri file_id source file input_audio resource].freeze
      CUT = "...[truncated]"

      module_function

      def text_parts(content)
        content.is_a?(String) && !content.empty? ? [{ "type" => "text", "content" => content }] : []
      end

      def tool_call(id, name, arguments)
        { "type" => "tool_call", "id" => id, "name" => name, "arguments" => parse(arguments) }
      end

      def tool_response(id, response)
        { "type" => "tool_call_response", "id" => id, "response" => response }
      end

      def parse(value)
        value.is_a?(String) && value.lstrip.start_with?("{", "[") ? JSON.parse(value) : value
      rescue JSON::ParserError, EncodingError
        value
      end

      # A file sent inline: its type and size, never its bytes.
      def blob(modality, mime_type, data)
        part = { "type" => "blob", "modality" => modality }
        part["mime_type"] = mime_type if mime_type.is_a?(String)
        part["size"] = base64_size(data) if data.is_a?(String)
        part
      end

      def base64_size(data)
        padding = data[-2..].to_s.count("=")
        [(data.bytesize * 3 / 4) - padding, 0].max
      end

      # A `data:` URL becomes a blob; any other URL is left out, only its kind stays.
      def url_part(modality, url)
        header, data = url.to_s.split(",", 2)
        return { "type" => "uri", "modality" => modality } unless header.to_s.start_with?("data:") && data

        mime = header[5..].split(";").first
        return blob(modality, mime, data) if header.end_with?(";base64")

        { "type" => "blob", "modality" => modality, "mime_type" => mime, "size" => data.bytesize }.compact
      end

      # Files and links given as parts are reduced at any depth; a URL written
      # in ordinary text stays. With `parts` false (tool arguments) only values
      # that are a whole `data:` URL are replaced.
      def scrub(value, depth = 0, parts: true)
        return "[truncated]" if depth > MAX_DEPTH

        case value
        when String then scrub_string(value, depth, parts)
        when Array then value.map { |item| scrub(item, depth + 1, parts: parts) }
        when Hash then scrub_hash(value.transform_keys(&:to_s), depth, parts)
        when Float then value.finite? ? value : value.to_s
        when nil, Integer, true, false then value
        else scrub(Plain.plain(value), depth + 1, parts: parts)
        end
      end

      def scrub_hash(hash, depth, parts)
        reduced = file_part(hash) if parts
        return reduced if reduced

        hash.to_h do |key, item|
          [utf8(key) || "?", scrub(item, depth + 1, parts: parts && key != "arguments")]
        end
      end

      # The part reduced to what it is and how big, or nil when it carries no
      # file or link.
      def file_part(part)
        return nil unless FILE_PARTS.include?(part["type"].to_s)
        return nil unless (BYTE_KEYS + LINK_KEYS).any? { |key| !part[key].nil? }

        mime, size = measure(part)
        { "type" => part["type"].to_s, "modality" => part["modality"], "mime_type" => mime,
          "size" => part["size"].is_a?(Integer) ? part["size"] : size }.compact
      end

      # The bytes may sit one level down: `source`, `file`, `image_url`, ...
      def measure(part)
        holders = [part, *LINK_KEYS.filter_map { |key| part[key] }].grep(Hash).map { |h| h.transform_keys(&:to_s) }
        mime = holders.filter_map { |h| h["mime_type"] || h["media_type"] || h["mimeType"] }.grep(String).first
        holders << { "image_url" => part["image_url"] } if part["image_url"].is_a?(String)
        holders.each do |holder|
          found = size_of(holder)
          return [mime || found.first, found.last] if found
        end
        [mime, nil]
      end

      def size_of(holder)
        (BYTE_KEYS + %w[url image_url]).each do |key|
          value = holder[key]
          next unless value.is_a?(String)

          if value.start_with?("data:")
            url = url_part("file", value)
            return [url["mime_type"], url["size"]]
          end
          next if %w[url image_url].include?(key)

          # the `data` of a text source is the text itself, not base64
          return [nil, holder["type"].to_s == "text" ? value.bytesize : base64_size(value)]
        end
        nil
      end

      def scrub_string(string, depth, parts)
        text = utf8(string)
        return { "type" => "blob", "modality" => "file", "size" => string.bytesize } unless text
        return url_part("file", text) if WHOLE_DATA_URL.match?(text)
        return blob("file", nil, text) if parts && base64?(text)

        nested = parse(text)
        return text if nested.equal?(text)

        clean = scrub(nested, depth + 1, parts: parts)
        clean == nested ? text : JSON.generate(clean)
      end

      def utf8(string)
        text = string.encoding == Encoding::UTF_8 ? string : string.dup.force_encoding(Encoding::UTF_8)
        text if text.valid_encoding?
      end

      def base64?(text)
        BASE64.match?(text) && text.match?(/\d/) && text.match?(/[a-z]/) && text.match?(/[A-Z]/)
      end

      # Any text bound for an attribute, made safe to export.
      def text(string)
        clamp(string.to_s.dup.force_encoding(Encoding::UTF_8).scrub, MAX_LENGTH)
      end

      def clamp(value, max)
        case value
        when String then value.length <= max ? value : "#{value[0, [max - CUT.length, 0].max]}#{CUT}"
        when Array then value.map { |item| clamp(item, max) }
        when Hash then value.transform_values { |item| clamp(item, max) }
        else value
        end
      end

      # Shortens strings until the JSON fits; the result is always valid JSON.
      def fit(value, fallback)
        json = JSON.generate(value)
        max = MAX_LENGTH / 2
        while json.length > MAX_LENGTH && max >= 32
          json = JSON.generate(clamp(value, max))
          max /= 2
        end
        json.length > MAX_LENGTH ? JSON.generate(fallback) : json
      end

      # The oldest messages go first, then long strings are shortened.
      def messages_json(messages)
        kept = messages.map { |message| scrub(message) }
        sizes = kept.map { |message| JSON.generate(message).length + 1 }
        total = sizes.sum + 1
        dropped = 0
        if total > MAX_LENGTH
          # room for the note that replaces the dropped messages
          total -= sizes[dropped] and dropped += 1 while dropped < kept.size - 1 && total + 128 > MAX_LENGTH
        end
        note(kept, dropped)
      end

      def note(messages, dropped)
        kept = messages.drop(dropped)
        if dropped.positive?
          kept.unshift({ "role" => "system", "parts" => text_parts("[#{dropped} earlier messages omitted]") })
        end
        role = kept.last && kept.last["role"]
        fit(kept, [{ "role" => role, "parts" => text_parts("[truncated]") }])
      end

      def parts_json(parts)
        fit(scrub(parts), text_parts("[truncated]"))
      end

      def value_json(value, parts: true)
        clean = scrub(parse(value), parts: parts)
        clean.is_a?(String) ? clamp(clean, MAX_LENGTH) : fit(clean, "[truncated]")
      end
    end
  end
end
