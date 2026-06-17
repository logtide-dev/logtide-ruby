# Conformance

LogTide SDK spec version implemented: **1.0**.

Every scenario from spec section 006 is exercised by the RSpec suite. Test names
reference the scenario id (`C01: ...`) so coverage is auditable. Run the suite
with `bundle exec rspec`.

## Tier 1 (mandatory)

| ID | Scenario | Status | Test reference |
|----|----------|--------|----------------|
| C01 | basic log | ✅ | `spec/conformance/wire_format_spec.rb`, `spec/conformance/http_transport_spec.rb` |
| C02 | batch by size | ✅ | `spec/conformance/batcher_spec.rb` |
| C03 | batch by interval | ✅ | `spec/conformance/batcher_spec.rb` |
| C04 | wire format strictness | ✅ | `spec/conformance/wire_format_spec.rb` |
| C05 | exception capture | ✅ | `spec/conformance/structured_exception_spec.rb`, `spec/conformance/client_spec.rb` |
| C06 | exception chain cap | ✅ | `spec/conformance/structured_exception_spec.rb` |
| C07 | retry on 5xx | ✅ | `spec/conformance/batcher_spec.rb`, `spec/conformance/retry_policy_spec.rb` |
| C08 | no retry on 4xx | ✅ | `spec/conformance/batcher_spec.rb`, `spec/conformance/retry_policy_spec.rb` |
| C09 | Retry-After | ✅ | `spec/conformance/http_transport_spec.rb`, `spec/conformance/retry_policy_spec.rb` |
| C10 | circuit breaker opens | ✅ | `spec/conformance/circuit_breaker_spec.rb`, `spec/conformance/batcher_spec.rb` |
| C11 | circuit breaker recovers | ✅ | `spec/conformance/circuit_breaker_spec.rb` |
| C12 | buffer cap | ✅ | `spec/conformance/buffer_spec.rb`, `spec/conformance/batcher_spec.rb` |
| C13 | flush on close | ✅ | `spec/conformance/batcher_spec.rb` |
| C14 | DSN | ✅ | `spec/conformance/dsn_and_config_spec.rb` |
| C15 | traceparent inbound | ✅ | `spec/conformance/propagation_spec.rb`, `spec/conformance/rack_middleware_spec.rb` |
| C16 | no PII by default | ✅ | `spec/conformance/client_spec.rb` |
| C17 | serialisation robustness | ✅ | `spec/conformance/wire_format_spec.rb` |
| C18 | timestamp fidelity | ✅ | `spec/conformance/wire_format_spec.rb` |

## Tier 2 (implemented)

| ID | Scenario | Status | Test reference |
|----|----------|--------|----------------|
| C20 | scope isolation | ✅ | `spec/conformance/scope_spec.rb`, `spec/conformance/hub_spec.rb`, `spec/conformance/rack_middleware_spec.rb` |
| C21 | breadcrumb ring | ✅ | `spec/conformance/breadcrumb_spec.rb` |
| C22 | beforeSend | ✅ | `spec/conformance/client_spec.rb` |
| C23 | sampling | ✅ | `spec/conformance/client_spec.rb`, `spec/conformance/tracing_integration_spec.rb` |
| C24 | OTLP span export | ✅ | `spec/conformance/span_spec.rb` |
| C25 | traceparent outbound | ✅ | `spec/conformance/propagation_spec.rb`, `spec/conformance/tracing_integration_spec.rb` |
| C26 | log/trace correlation | ✅ | `spec/conformance/tracing_integration_spec.rb` |
| C27 | middleware error capture | ✅ | `spec/conformance/rack_middleware_spec.rb` |
| C28 | logging-bridge mapping | ✅ | `spec/conformance/logger_bridge_spec.rb` |

## Schema validation

Every captured body is validated against the canonical wire schema
(`spec/support/schemas/log-entry.schema.json`, mirroring the spec's
`log-entry.schema.json`) via `json_schemer`. See
`spec/conformance/schema_validation_spec.rb`; the `comply_with_wire_schema`
matcher is also asserted in the wire-format and end-to-end specs. This runs as
part of `bundle exec rspec` in CI.

## Notes

- C25 outbound propagation is provided as `Logtide.trace_propagation_headers`,
  ready to inject into any HTTP client. A Faraday middleware can wrap it.
- The Rails Railtie installs the Rack middleware; its request behaviour is
  covered by the Rack middleware tests (C15, C27).
