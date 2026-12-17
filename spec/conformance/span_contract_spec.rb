# frozen_string_literal: true

RSpec.describe Logtide::Tracing::Span do
  def build(**opts)
    described_class.new(name: "op", trace_id: "a" * 32, span_id: "b" * 16, **opts)
  end

  def value_of(list, key)
    list.find { |a| a["key"] == key }&.fetch("value")
  end

  it "types attributes: ints, doubles, bools, strings and arrays" do
    span = build
    span.set_attribute("i", 3).set_attribute("d", 1.5).set_attribute("b", false)
    span.set_attribute("s", :sym).set_attribute("a", [1, "x", 2.5])
    span.set_attribute("nan", Float::NAN)
    otlp = span.finish.to_otlp["attributes"]

    expect(value_of(otlp, "i")).to eq("intValue" => 3)
    expect(value_of(otlp, "d")).to eq("doubleValue" => 1.5)
    expect(value_of(otlp, "b")).to eq("boolValue" => false)
    expect(value_of(otlp, "s")).to eq("stringValue" => "sym")
    expect(value_of(otlp, "a")).to eq("arrayValue" => { "values" => [
                                        { "intValue" => 1 }, { "stringValue" => "x" }, { "doubleValue" => 2.5 }
                                      ] })
    expect(value_of(otlp, "nan")).to eq("stringValue" => "NaN")
    expect { JSON.generate(span.to_otlp) }.not_to raise_error
  end

  it "events carry an attributes list, always" do
    span = build
    span.add_event("plain")
    span.add_event("with", { "k" => "v", "n" => 2 })
    events = span.finish.to_otlp["events"]

    expect(events[0]["attributes"]).to eq([])
    expect(events[0]["timeUnixNano"]).to match(/\A\d{19}\z/)
    expect(value_of(events[1]["attributes"], "k")).to eq("stringValue" => "v")
    expect(value_of(events[1]["attributes"], "n")).to eq("intValue" => 2)
  end

  it "records an exception as an event and sets ERROR with the message" do
    span = build
    begin
      raise ArgumentError, "bad"
    rescue ArgumentError => e
      span.record_exception(e)
    end
    otlp = span.finish.to_otlp

    event = otlp["events"].find { |ev| ev["name"] == "exception" }
    expect(value_of(event["attributes"], "exception.type")).to eq("stringValue" => "ArgumentError")
    expect(value_of(event["attributes"], "exception.message")).to eq("stringValue" => "bad")
    expect(value_of(event["attributes"], "exception.stacktrace")["stringValue"]).to include("span_contract_spec")
    expect(otlp["status"]).to eq("code" => 2, "message" => "bad")
  end

  it "finish without a status keeps ERROR but defaults to OK" do
    errored = build
    errored.set_status(:error, "x")
    expect(errored.finish.to_otlp["status"]["code"]).to eq(2)
    expect(build.finish.to_otlp["status"]["code"]).to eq(1)
    expect(build.finish(:unset).to_otlp["status"]["code"]).to eq(0)
  end

  it "serialises links with attributes" do
    span = build(links: [{ trace_id: "c" * 32, span_id: "d" * 16, attributes: { "k" => 1 } }])
    link = span.finish.to_otlp["links"].first

    expect(link["traceId"]).to eq("c" * 32)
    expect(link["spanId"]).to eq("d" * 16)
    expect(value_of(link["attributes"], "k")).to eq("intValue" => 1)
  end

  it "accepts camelCase link keys too" do
    span = build(links: [{ "traceId" => "c" * 32, "spanId" => "d" * 16 }])
    expect(span.to_otlp["links"].first["attributes"]).to eq([])
  end

  it "can be renamed and exports traceState" do
    span = build(tracestate: "ot=th:8")
    span.set_name("GET /x")
    otlp = span.finish.to_otlp

    expect(otlp["name"]).to eq("GET /x")
    expect(otlp["traceState"]).to eq("ot=th:8")
  end

  it "runs finish callbacks once, also when unsampled" do
    calls = 0
    span = build(sampled: false)
    span.on_finish { calls += 1 }
    span.finish
    span.finish
    expect(calls).to eq(1)
  end

  it "never raises from the instrumentation methods" do
    span = build
    expect { span.add_event("e", "not a hash") }.not_to raise_error
    expect { span.record_exception(nil) }.not_to raise_error
    expect { span.set_attribute(nil, Object.new) }.not_to raise_error
    expect { JSON.generate(span.finish.to_otlp) }.not_to raise_error
  end
end

RSpec.describe Logtide::Transport::Otlp do
  let(:server) { MockIngestServer.new }

  after { server.stop }

  it "payload: sends the instrumentation scope with the real version and omits unset resource attributes" do
    otlp = described_class.new(
      url: "#{server.base_url}/v1/otlp/traces", api_key: "k", timeout: 5,
      resource: { service_name: "svc", environment: nil, service_version: nil }
    )
    span = Logtide::Tracing::Span.new(name: "x", trace_id: "a" * 32, span_id: "b" * 16).finish
    otlp.deliver([span])

    body = JSON.parse(server.requests.first.body)["resourceSpans"].first
    expect(body["scopeSpans"].first["scope"]).to eq("name" => "logtide", "version" => Logtide::VERSION)
    expect(body["resource"]["attributes"].map { |a| a["key"] }).to eq(["service.name"])
  end
end
