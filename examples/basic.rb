# frozen_string_literal: true

# Run with: ruby -Ilib examples/basic.rb
require "logtide"

Logtide.init(
  dsn: ENV.fetch("LOGTIDE_DSN", "https://lp_example@logs.example.com"),
  service: "example-app",
  environment: "development"
)

Logtide.configure_scope do |scope|
  scope.set_tag("component", "demo")
  scope.set_user(id: "u_1")
end

Logtide.info("application started", { version: "1.0.0" })

begin
  raise ArgumentError, "something went wrong"
rescue ArgumentError => e
  Logtide.capture_exception(e)
end

Logtide.flush
puts "metrics: #{Logtide.get_metrics.inspect}"
