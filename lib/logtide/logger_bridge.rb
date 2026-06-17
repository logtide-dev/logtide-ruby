# frozen_string_literal: true

require "logger"

module Logtide
  # A drop-in stdlib Logger that routes records through LogTide (spec 004
  # section 7). Severities are mapped to the five LogTide levels and entries are
  # enriched with the current scope.
  #
  #   logger = Logtide::LoggerBridge.new
  #   logger.warn("disk almost full")
  class LoggerBridge < ::Logger
    SEVERITY_MAP = {
      ::Logger::DEBUG => "debug",
      ::Logger::INFO => "info",
      ::Logger::WARN => "warn",
      ::Logger::ERROR => "error",
      ::Logger::FATAL => "critical",
      ::Logger::UNKNOWN => "error"
    }.freeze

    def initialize(hub: nil, level: ::Logger::DEBUG)
      super(nil)
      self.level = level
      @hub = hub
    end

    def add(severity, message = nil, progname = nil) # rubocop:disable Naming/PredicateMethod
      severity ||= ::Logger::UNKNOWN
      return true if severity < level

      if message.nil?
        if block_given?
          message = yield
        else
          message = progname
          progname = @progname
        end
      end

      metadata = progname ? { "logger" => progname.to_s } : nil
      hub.capture_log(SEVERITY_MAP.fetch(severity, "info"), message.to_s, metadata)
      true
    end

    private

    def hub
      @hub || Logtide.current_hub
    end
  end
end
