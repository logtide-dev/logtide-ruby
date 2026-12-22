# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/) and this project follows SemVer.

## [1.2.0] - 2026-12-21

Records calls to language models as spans.

### Added
- `Logtide.wrap_openai` and `Logtide.wrap_anthropic`: a copy of a client of the official
  gems whose model calls are recorded, streams and tool runners included
- `Logtide.start_ai_call` for other providers and for tool runs
- `Logtide.with_conversation` to group calls into a conversation
- Content capture is off by default (`capture_content: true` turns it on)
- Streams still open when the SDK closes are exported with what they received
- The `anthropic` gem's own spans are off on the wrapped copy (`keep_client_telemetry:`
  leaves them on)

### Fixed
- Log batches over 1 MiB were refused by the server, which does not read compressed log
  bodies: logs are now sent uncompressed, in requests of at most 5 MiB
- An outage no longer loses what was captured during it. An open circuit breaker keeps
  the entries instead of dropping them, a failed batch stays at the front until it is
  accepted, and a request never carries more than 1000 entries or 5 MiB
- A `400` or `413` splits the batch, so only the refused entries are dropped
- One entry that cannot be serialised no longer stops delivery, and capture never raises
- Forked processes send with their own buffers and never repeat the parent's entries

### Changed
- Errors are grouped by where they were raised: stack frames are sent innermost first and
  the innermost 100 are kept, so existing groups are made anew once after the upgrade
- Defaults: `max_buffer_size` 20,000, `max_retries` 30, `circuit_breaker_reset` 10 s,
  `max_backoff` 10 s; the buffer drops the oldest entry when full
- New options `max_buffer_bytes`, `max_batch_bytes` and `request_timeout` (30 s), and
  `Logtide.get_span_metrics`
- Text in binary strings (the host name, frame names, Rack values) is sent as text
  instead of `[binary N bytes]`
- Spans carry `host.name`, integers beyond 2^53 are sent as strings, a refused api key
  is warned about once, and no `environment` is sent unless one was set
- Logs carry the host name as `hostname`, and as `metadata.hostname` for older servers,
  so they can be filtered by host. New option `hostname`; `server_name` still works

## [1.1.0] - 2026-12-17

Tracing update for the LogTide 1.9 trace explorer.

### Added
- `Logtide::Rack::Middleware` now starts a real SERVER span per request. Logs and
  manual spans created during the request point at it, and it is the root of the
  trace unless a valid inbound `traceparent` supplies a parent
- Span names are `{METHOD} {route}` (for example `GET /users/:id`), set after the
  app ran, and `{METHOD}` when no route is known. The route comes from
  `env["logtide.route"]`, Sinatra, or Rails (including engine mount points)
- `Span#record_exception`, `Span#set_status`, `Span#set_name`, `Span#on_finish`
  and `add_event(name, attributes)`; links and initial attributes on
  `start_span(name, kind:, attributes:, links:, start_time:)`
- `Logtide::Otel.configure_tracing` in `logtide/opentelemetry`: sets up the
  OpenTelemetry SDK to export to LogTide (optional gems, clear error when missing).
  With it the middleware uses the active OpenTelemetry span, and logs inside an
  OpenTelemetry span carry its trace and span ids
- Outgoing `tracestate` next to `traceparent` in `trace_propagation_headers`

### Changed
- The OTLP export sends the instrumentation scope (`logtide`, with the gem version);
  events always carry an `attributes` list and non-finite floats are sent as strings
- Sampling is decided once per trace by trace id (`ot=th:` tracestate for rates
  between 0 and 1). Requests with an inbound `traceparent` follow its sampled flag,
  where before it was ignored. `traces_sample_rate` no longer uses the `sampler:`
  option of `Client`, which still drives log sampling
- `Hub#start_span` without a block restores the previous active span when the span
  finishes; with a block it records an escaping exception on the span. Without a
  client it now yields an unsampled no-op span instead of nil
- `Span#finish` without a status keeps an error status set earlier
- The `http.route` tag is only set when a route is known (it used to fall back to
  the raw path); the path is in the span's `http.target`. The request log message
  still falls back to the path
- An invalid `X-Trace-ID` is no longer used as the trace id. A valid 32 hex digit
  one (a dashed UUID too) still is
- Escaping exceptions report the status Rails maps them to (a routing error is 404);
  when that is a 4xx the span keeps the `exception` event but is not marked as an error
- A failure in the middleware's own bookkeeping never changes the response of the app

## [1.0.0] - 2026-06-17

First release. Implements the LogTide SDK spec v1.0.

### Added
- Log capture at five levels and structured exception capture with cause chains
- Strict wire format with reserved metadata keys and robust serialisation
- HTTP transport with batching, exponential-backoff retry (retryable statuses
  only, Retry-After honoured) and a circuit breaker
- Bounded buffer with drop accounting, `flush`/`close` and an at_exit hook
- DSN parsing and explicit `api_url`/`api_key` configuration
- Hub/Scope model with tags, user, breadcrumbs and per-request isolation
- `before_send` hook, log sampling and trace sampling
- W3C `traceparent` inbound/outbound propagation, spans and OTLP export
- Rack middleware and Rails Railtie
- stdlib `Logger` bridge
- Self-metrics (`logs_sent`, `logs_dropped`, `errors`, `retries`,
  `circuit_breaker_trips`)
