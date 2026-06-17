# LogTide SDK for Ruby

Official LogTide SDK for Ruby. Logs, exceptions and tracing for Ruby and Rails,
shipped to a self-hosted LogTide instance.

> Status: v0.1 in development. Implements LogTide SDK spec v1.0 (Tier 1 + selected Tier 2).

## Installation

```ruby
gem "logtide"
```

## Quick start

```ruby
require "logtide"

Logtide.init(dsn: "https://lp_your_key@logs.example.com", service: "checkout")

Logtide.info("order placed", { order_id: 42 })

begin
  do_work
rescue => e
  Logtide.capture_exception(e)
end

Logtide.flush
```

See [CONFORMANCE.md](CONFORMANCE.md) for the spec conformance table.
