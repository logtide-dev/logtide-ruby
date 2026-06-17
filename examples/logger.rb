# frozen_string_literal: true

# Run with: ruby -Ilib examples/logger.rb
require "logtide"

Logtide.init(
  dsn: ENV.fetch("LOGTIDE_DSN", "https://lp_example@logs.example.com"),
  service: "logger-demo"
)

logger = Logtide::LoggerBridge.new
logger.info("AuthService") { "user signed in" }
logger.warn("cache miss")
logger.fatal("out of memory") # delivered as a critical entry

Logtide.flush
