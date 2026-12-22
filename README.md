<p align="center">
  <img src="https://raw.githubusercontent.com/logtide-dev/logtide/main/docs/images/logo.png" alt="LogTide Logo" width="400">
</p>

<h1 align="center">LogTide Ruby SDK</h1>

<p align="center">
  <a href="https://rubygems.org/gems/logtide"><img src="https://img.shields.io/gem/v/logtide?color=blue" alt="Gem"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue.svg" alt="License"></a>
  <a href="https://www.ruby-lang.org/"><img src="https://img.shields.io/badge/Ruby-3.1+-red.svg" alt="Ruby"></a>
  <a href="https://github.com/logtide-dev/logtide-ruby/actions"><img src="https://img.shields.io/github/actions/workflow/status/logtide-dev/logtide-ruby/ci.yml?branch=main" alt="CI"></a>
  <a href="https://github.com/logtide-dev/logtide-ruby/releases"><img src="https://img.shields.io/github/v/release/logtide-dev/logtide-ruby" alt="Release"></a>
</p>

<p align="center">
  Official Ruby SDK for <a href="https://logtide.dev">LogTide</a> — self-hosted log management with distributed tracing, error capture, breadcrumbs, and Rack/Rails middleware.
</p>

---

## Features

- **Leveled logging** — `debug`, `info`, `warn`, `error`, `critical`, plus `capture_exception`
- **Structured exception capture** with cause chains and stack frames
- **Hub / Scope model** — per-request isolation with tags, user, breadcrumbs, and trace context
- **Automatic batching** with configurable size and interval
- **Retry with backoff** — exponential backoff with jitter; honours `Retry-After`
- **Circuit breaker** to prevent cascading failures
- **Bounded buffer** that drops the oldest entries to cap memory; `flush`/`close` and a best-effort exit hook
- **AI calls** recorded as spans, for the `openai` and `anthropic` gems or any provider
- **W3C `traceparent`** inbound and outbound propagation
- **Spans + OTLP export** with log/trace correlation, trace-id sampling and a SERVER span per request
- **OpenTelemetry preset** (optional): `require "logtide/opentelemetry"`
- **`before_send` hook** and log/trace sampling
- **Rack middleware + Rails Railtie**
- **stdlib `Logger` bridge**
- **Self-metrics** (`logs_sent`, `logs_dropped`, `errors`, `retries`, `circuit_breaker_trips`)
- **Standard library only** — no runtime dependencies (OpenTelemetry is opt-in)
- **Thread-safe**

Implements the **LogTide SDK spec v1.0**.

## Requirements

- Ruby 3.1 or later
- A LogTide instance and DSN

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
Logtide.start_span("checkout", kind: :internal, attributes: { "cart.size" => 3 }) do |span|
  span.set_attribute("payment.method", "card")
  span.add_event("cache.miss", { "key" => "cart:42" })
  Logtide.info("processing") # carries the span's trace_id/span_id
end

# Propagate the trace to a downstream service:
headers = Logtide.trace_propagation_headers # { "traceparent" => "00-...", "tracestate" => "..." }
```

`Logtide.start_span(name, kind: :internal, attributes: nil, links: nil, start_time: nil)`
takes a kind (`:internal`, `:server`, `:client`, `:producer`, `:consumer`), initial
attributes, links (`[{ trace_id:, span_id:, attributes: {} }]`) and a start time in unix
nanoseconds. With a block the span ends when the block does, and an exception is recorded
on it and re-raised. Without a block you finish it yourself, and finishing restores the
previously active span:

```ruby
span = Logtide.start_span("job", kind: :consumer)
begin
  work
rescue => e
  span.record_exception(e)
  raise
ensure
  span.finish
end
```

A span has `set_attribute(key, value)`, `add_event(name, attributes = nil)`,
`record_exception(error)`, `set_status(:ok | :error | :unset, message = nil)`,
`set_name(name)` and `finish(status = nil)`. `record_exception` adds an `exception` event
(`exception.type`, `exception.message`, `exception.stacktrace`) and sets the status to error.

Spans are exported as OTLP/JSON to `/v1/otlp/traces` with the SDK as instrumentation scope.

### Sampling

`traces_sample_rate` is applied once per trace, where the trace starts. A request with an
inbound `traceparent` follows the caller's sampled flag (flag `00` means no spans are
exported, logs still flow), and child spans follow their parent. For a root the decision
comes from the trace id, so every service using the same rule keeps or drops the whole
trace. Sampled traces of a rate between 0 and 1 carry an `ot=th:` tracestate that lets
LogTide scale counts.

### Rack and Rails

The middleware starts a `SERVER` span per request, named `GET /users/:id` once the route
is known and just `GET` when it is not (the raw path never goes in the name). The route is
read from `env["logtide.route"]`, Sinatra, or Rails (the matched route pattern, including
the mount point of an engine). Rack apps that know their route can set
`env["logtide.route"] = "/users/:id"`. A legacy `X-Trace-ID` header is used as the trace id
only when it is a valid 32 hex digit id (a dashed UUID works); otherwise a new trace id is
generated.

Behind a router that mounts your app under a prefix, place the middleware inside the
mounted app so the prefix is part of the route.

## AI calls

Wrap the client of the official `openai` or `anthropic` gem and every model call it
makes becomes a span that LogTide shows with its tokens, grouped by conversation. The
gems are yours to install; the SDK never requires them.

```ruby
openai = Logtide.wrap_openai(OpenAI::Client.new)
claude = Logtide.wrap_anthropic(Anthropic::Client.new)

Logtide.with_conversation("ticket-4812") do
  claude.messages.create(model: "claude-sonnet-5-6", max_tokens: 500,
                         messages: [{ role: :user, content: "Where is my order?" }])

  openai.chat.completions.stream_raw(model: "gpt-5", messages: history).each do |chunk|
    print chunk.choices.first&.delta&.content
  end
end
```

The wrapped client is a copy of yours that behaves the same: same results, same errors,
same streams. The original is not modified. Without an initialised SDK it records
nothing. Chat completions, responses, completions and embeddings are recorded for
`openai`, messages and beta messages for `anthropic`, together with their helpers:
`stream`, `parse`, `run_tools`, `tool_runner` and message threads. Other endpoints
(realtime, websockets, batches, assistants, managed agents) are not.

Both wrappers take `capture_content:` (default `false`), `conversation_id:`,
`provider:` (for compatible providers, such as Azure), `keep_client_telemetry:` and `scope:` (to make the calls
children of that scope's span).

With content off, no prompt, answer, system prompt, tool argument, tool result or
provider error message is exported. With `capture_content: true` messages, system
instructions and error messages are recorded, at most 10,240 characters per attribute.
Images and files are replaced by their type and size and their URLs are removed; a URL
written in ordinary text or in tool arguments stays. Embedding input is never recorded.

### Streams

A stream's span ends when it is read to the end, fails, or is left with `break`, `first`
and the like. If you take an external enumerator (`stream.to_enum`, `stream.text`) and
stop early, call `stream.close`: Ruby gives no other sign that you are done. A stream
never closed is exported only when the SDK closes, and past 1000 open calls the oldest
is dropped.

Token usage is recorded when the provider sends it. For streamed chat completions that
means passing `stream_options: { include_usage: true }` yourself; the SDK does not add it.

### Other providers and tools

```ruby
Logtide.start_ai_call(provider: "mistral", model: "mistral-large") do |call|
  answer = mistral.chat(messages)
  call.record_usage(input_tokens: answer.input_tokens, output_tokens: answer.output_tokens)
  call.record_response(model: answer.model, finish_reasons: [answer.finish_reason])
end

# a tool your code runs
Logtide.start_ai_call(operation: "execute_tool", tool_name: "weather") do |call|
  forecast = weather(city)
  call.record_response(tool_result: forecast)
end
```

With a block the call is finished for you and an exception is recorded and raised again.
Without one, call `finish` yourself. The handle has `record_usage`, `record_response`,
`record_error` and `finish`; content (`input_messages:`, `system_instructions:`,
`tool_arguments:`, `output_messages:`, `tool_result:`) is kept only with
`capture_content: true`. Community gems such as `ruby-openai` are recorded this way.

### The anthropic gem's own tracing

When OpenTelemetry is loaded, the `anthropic` gem emits spans of its own, which would
count every call twice. The wrapped copy turns them off while the SDK is initialised;
your own client is not touched. Pass `keep_client_telemetry: true` to the wrapper to
leave them on.

### Good to know

A conversation id lasts as long as its `with_conversation` block. Threads and fibers
started inside it have the id while the block is open (on Ruby 3.1 only the fiber that
set it does). An `anthropic` tool runner keeps the conversation and parent span of
where it was made. A message thread has those of where it was made only while that
block and span are still open, so one you keep for later requests does not mislabel
them.

A stream still open when you call `Logtide.close`, or when the process ends, is
exported with what was received, ending at its last event.

The official gems need Ruby 3.2 (`openai` 1.x needs 3.3); the manual helper works on
every supported Ruby.

## OpenTelemetry

If you already use the OpenTelemetry SDK, one call sets it up to export to LogTide:

```ruby
# Gemfile: gem "opentelemetry-sdk", gem "opentelemetry-exporter-otlp"
require "logtide/opentelemetry"

provider = Logtide::Otel.configure_tracing(
  dsn: ENV["LOGTIDE_DSN"],          # or api_url: + api_key:
  service: "checkout",
  environment: "production",        # optional
  release: "1.4.2",                 # optional
  traces_sample_rate: 0.25          # optional, default 1.0
)
```

`Logtide::Otel.configure_tracing(service:, dsn: nil, api_url: nil, api_key: nil,
environment: nil, release: nil, hostname: nil, traces_sample_rate: 1.0, set_global: true)` returns the
`TracerProvider`. It exports over OTLP/HTTP to `/v1/otlp/traces` with the `X-API-Key`
header, installs the provider and the W3C trace context propagator globally (unless
`set_global: false`), and uses a parent based sampler with the rule above. Call
`provider.shutdown` before exiting. The opentelemetry gems are optional: requiring
`logtide/opentelemetry` without them raises a `LoadError` that names what to add.

With the preset on, logs captured inside an OpenTelemetry span carry its `trace_id` and
`span_id`, and the Rack middleware does not start a second server span: it names the active
OpenTelemetry span and adds the route and status code to it.

## Configuration options

Defaults follow the spec exactly (durations in seconds):

| Option | Default |
|--------|---------|
| `environment` | not sent unless set |
| `hostname` | the system host name (`""` sends none; `server_name` is its former name) |
| `batch_size` | `100` |
| `flush_interval` | `5` |
| `max_buffer_size` | `20_000` |
| `max_buffer_bytes` | `16 MiB` |
| `max_batch_bytes` | `5 MiB` |
| `max_retries` | `30` |
| `retry_delay` | `1` |
| `circuit_breaker_threshold` | `5` |
| `circuit_breaker_reset` | `10` |
| `max_backoff` | `10` |
| `request_timeout` | `30` |
| `flush_timeout` | `10` |
| `max_breadcrumbs` | `100` |
| `sample_rate` | `1.0` |
| `traces_sample_rate` | `1.0` |
| `attach_stacktrace` | `true` |
| `send_default_pii` | `false` |
| `debug` | `false` |

## When the server is unreachable

Logs and spans are kept in memory and sent in order when it comes back. Nothing is
dropped until a buffer is full (the oldest entries go first) or a batch has failed
`max_retries + 1` times, about five minutes of outage. A batch the server refuses with
`400` or `413` is split, so that only the bad entries are lost; after two batches in a row
of 10 entries or more refused in full, the next ones are sent once and dropped until one is accepted. Requests carry at most 1000 entries and
`max_batch_bytes`, and `request_timeout` limits each one from connection to answer. `Logtide.get_metrics` and `Logtide.get_span_metrics`
count what was sent and dropped.

`flush` returns `true` when everything buffered was accepted. It and `close` take at most
`flush_timeout`; what `close` cannot send is dropped and counted. The SDK closes itself
when the process exits.

A forked process (Puma or Unicorn workers, `fork` in Sidekiq or scripts) starts with
empty buffers and its own sender, and what the parent had buffered stays with the parent.
A process that ends with `exit!` or is killed sends nothing more: call `Logtide.flush`
first.

## Development

```sh
bundle install
bundle exec rspec
bundle exec rubocop
```

## License

[MIT](LICENSE)
