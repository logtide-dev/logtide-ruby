# frozen_string_literal: true

# A minimal Rack app instrumented with LogTide.
# Run with: rackup examples/config.ru
require "logtide"

Logtide.init(
  dsn: ENV.fetch("LOGTIDE_DSN", "https://lp_example@logs.example.com"),
  service: "rack-demo"
)

use Logtide::Rack::Middleware

run ->(_env) { [200, { "content-type" => "text/plain" }, ["hello from logtide"]] }
