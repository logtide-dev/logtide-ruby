# frozen_string_literal: true

module Logtide
  module AI
    # Turns the provider gems' models into hashes with string keys, without
    # serialising them and without reading files.
    module Plain
      MAX_DEPTH = 32

      module_function

      def plain(value, depth = 0)
        return nil if depth > MAX_DEPTH

        case value
        when nil, String, Numeric, true, false then value
        when Symbol then value.to_s
        when Array then value.map { |item| plain(item, depth + 1) }
        when Hash then value.to_h { |key, item| [key.to_s, plain(item, depth + 1)] }
        else object(value, depth)
        end
      end

      def object(value, depth)
        return { "type" => "file" } if value.respond_to?(:read) || value.respond_to?(:to_path)
        return plain(value.to_h, depth + 1) if value.respond_to?(:to_h)

        { "type" => "object" }
      rescue StandardError
        { "type" => "object" }
      end
    end
  end
end
