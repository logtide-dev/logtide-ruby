# LogTide SDK for Ruby

Official LogTide SDK for Ruby. Logs, exceptions and tracing for Ruby and Rails,
shipped to a self-hosted LogTide instance.

Implements **LogTide SDK spec v1.0** (Tier 1 complete + selected Tier 2). See
[CONFORMANCE.md](CONFORMANCE.md) for the scenario-by-scenario table.

## Features

- Log capture at five levels (`debug`, `info`, `warn`, `error`, `critical`)
- Structured exception capture with cause chains
- Strict wire format with batching, exponential-backoff retry and a circuit breaker
- Bounded buffer with drop accounting; `flush`/`close` and a best-effort exit hook
- DSN or explicit `api_url`/`api_key` configuration
- Hub/Scope with tags, user, breadcrumbs and per-request isolation
- `before_send` hook and log/trace sampling
- W3C `traceparent` propagation (inbound + outbound), spans and OTLP export
- Rack middleware + Rails Railtie
- stdlib `Logger` bridge

## Installation

```ruby
# Gemfile
gem "logtide"
```

```sh
bundle install
```

## Quick start

```ruby
require "logtide"

Logtide.init(
  dsn: "https://lp_your_key@logs.example.com",
  service: "checkout",
  environment: "production"
)

Logtide.info("order placed", { order_id: 42 })

begin
  charge_card!
rescue => e
  Logtide.capture_exception(e)
end

Logtide.flush
```

Configuration also accepts explicit endpoint options:

```ruby
Logtide.init(api_url: "https://logs.example.com", api_key: "lp_your_key", service: "checkout")
```

## Scope, tags and breadcrumbs

```ruby
Logtide.configure_scope do |scope|
  scope.set_user(id: "u_123", email: "alice@example.com")
  scope.set_tag("region", "eu")
end

Logtide.add_breadcrumb(Logtide::Breadcrumb.new(type: "query", message: "SELECT * FROM carts"))

Logtide.with_scope do |scope|
  scope.set_tag("step", "payment")
  Logtide.error("payment failed")
end
```

## Rails

The Railtie installs the Rack middleware automatically. Initialise the SDK in an
initializer:

```ruby
# config/initializers/logtide.rb
Logtide.init(dsn: ENV["LOGTIDE_DSN"], service: "my-app", release: ENV["GIT_SHA"])
```

## Plain Rack

```ruby
use Logtide::Rack::Middleware
```

## stdlib Logger bridge

```ruby
logger = Logtide::LoggerBridge.new
logger.warn("disk almost full")   # delivered as a LogTide entry with scope context
```

## Tracing

```ruby
Logtide.start_span("checkout", kind: :server) do |span|
  span.set_attribute("cart.size", 3)
  Logtide.info("processing") # carries the span's trace_id/span_id
end

# Propagate the trace to a downstream service:
headers = Logtide.trace_propagation_headers # { "traceparent" => "00-..." }
```

## Configuration options

Defaults follow the spec exactly (durations in seconds):

| Option | Default |
|--------|---------|
| `environment` | `"production"` |
| `batch_size` | `100` |
| `flush_interval` | `5` |
| `max_buffer_size` | `10_000` |
| `max_retries` | `3` |
| `retry_delay` | `1` |
| `circuit_breaker_threshold` | `5` |
| `circuit_breaker_reset` | `30` |
| `flush_timeout` | `10` |
| `max_breadcrumbs` | `100` |
| `sample_rate` | `1.0` |
| `traces_sample_rate` | `1.0` |
| `attach_stacktrace` | `true` |
| `send_default_pii` | `false` |
| `debug` | `false` |

## Development

```sh
bundle install
bundle exec rspec
bundle exec rubocop
```

## License

MIT
