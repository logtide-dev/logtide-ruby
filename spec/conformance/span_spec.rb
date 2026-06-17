# frozen_string_literal: true

require "json"

# Conformance: C24 (OTLP span export).
# Spec 005 section 3 - OTLP/JSON span fields, resource attributes.
RSpec.describe Logtide::Tracing::Span do
  describe "#to_otlp" do
    it "C24: serialises ids, kind, nano timestamps and status" do
      span = described_class.new(
        name: "op", trace_id: "a" * 32, span_id: "b" * 16,
        parent_span_id: "c" * 16, kind: :server
      )
      span.set_attribute("http.method", "GET")
      span.finish(:ok)

      otlp = span.to_otlp
      expect(otlp["traceId"]).to eq("a" * 32)
      expect(otlp["spanId"]).to eq("b" * 16)
      expect(otlp["parentSpanId"]).to eq("c" * 16)
      expect(otlp["name"]).to eq("op")
      expect(otlp["kind"]).to eq(2)
      expect(otlp["status"]["code"]).to eq(1)
      expect(otlp["startTimeUnixNano"]).to match(/\A\d+\z/)
      expect(otlp["endTimeUnixNano"]).to match(/\A\d+\z/)

      attribute = otlp["attributes"].find { |a| a["key"] == "http.method" }
      expect(attribute["value"]).to eq("stringValue" => "GET")
    end

    it "omits parentSpanId for a root span" do
      span = described_class.new(name: "root", trace_id: "a" * 32, span_id: "b" * 16)

      expect(span.to_otlp).not_to have_key("parentSpanId")
    end
  end
end

RSpec.describe Logtide::Transport::Otlp do
  let(:server) { MockIngestServer.new }

  after { server.stop }

  it "C24: POSTs a SERVER span to /v1/otlp/traces with resource attributes" do
    otlp = described_class.new(
      url: "#{server.base_url}/v1/otlp/traces", api_key: "lp_k", timeout: 5,
      resource: { service_name: "checkout", environment: "production", service_version: "1.2.3" }
    )
    span = Logtide::Tracing::Span.new(name: "GET /", trace_id: "a" * 32, span_id: "b" * 16, kind: :server)
    span.finish(:ok)

    otlp.deliver([span])

    request = server.requests.first
    expect(request.path).to eq("/v1/otlp/traces")
    expect(request.headers["x-api-key"]).to eq("lp_k")

    resource_span = JSON.parse(request.body)["resourceSpans"].first
    service = resource_span["resource"]["attributes"].find { |a| a["key"] == "service.name" }
    expect(service["value"]["stringValue"]).to eq("checkout")

    span_json = resource_span["scopeSpans"].first["spans"].first
    expect(span_json["traceId"]).to eq("a" * 32)
    expect(span_json["kind"]).to eq(2)
    expect(span_json["startTimeUnixNano"]).to match(/\A\d+\z/)
  end
end
