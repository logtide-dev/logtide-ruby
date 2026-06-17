# frozen_string_literal: true

module Logtide
  # Base class for errors raised by the SDK itself.
  class Error < StandardError; end

  # Raised at init time for invalid configuration. This is the one place where
  # the SDK fails loudly rather than swallowing the problem (spec 002 section 3).
  class ConfigurationError < Error; end
end
