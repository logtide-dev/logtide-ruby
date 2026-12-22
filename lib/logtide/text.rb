# frozen_string_literal: true

module Logtide
  # What goes on the wire as text. Ruby often hands UTF-8 text in strings
  # labelled binary (the host name, frame labels, Rack headers): those are text,
  # and only what is not is described as binary.
  module Text
    # The largest integer every JSON reader keeps exactly.
    MAX_EXACT_INTEGER = 2**53

    module_function

    # The string as valid UTF-8, or nil when it is not text.
    def utf8(string)
      case string.encoding
      when Encoding::UTF_8 then string if string.valid_encoding?
      when Encoding::BINARY, Encoding::US_ASCII
        copy = string.dup.force_encoding(Encoding::UTF_8)
        copy if copy.valid_encoding?
      else transcode(string)
      end
    end

    # A value: the text, else what it is.
    def of(string)
      utf8(string) || "[binary #{string.bytesize} bytes]"
    end

    # A name or a message: broken UTF-8 keeps what can be read.
    def readable(string)
      utf8(string) || (string.encoding == Encoding::UTF_8 ? string.scrub : of(string))
    end

    def integer(number)
      number.abs > MAX_EXACT_INTEGER ? number.to_s : number
    end

    def transcode(string)
      string.encode(Encoding::UTF_8)
    rescue EncodingError
      nil
    end
  end
end
