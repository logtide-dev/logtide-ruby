# Changelog

All notable changes to this project are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/) and this project follows SemVer.

## [0.1.0] - Unreleased

First release. Implements LogTide SDK spec v1.0 (Tier 1 complete + selected
Tier 2). Conformance scenarios C01-C28, see CONFORMANCE.md.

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
