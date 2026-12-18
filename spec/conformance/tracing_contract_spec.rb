# frozen_string_literal: true

RSpec.describe "tracing contract" do
  let(:batcher) { FakeBatcher.new }
  let(:span_batcher) { FakeBatcher.new }

  def client(**options)
    config = Logtide::Configuration.new(dsn: "https://lp_k@h", service: "svc", **options)
    Logtide::Client.new(config, batcher: batcher, span_batcher: span_batcher)
  end

  it "Hub#start_span without a block restores the previous span on finish" do
    hub = Logtide::Hub.new(client)
    outer = hub.start_span("outer")
    inner = hub.start_span("inner")
    expect(hub.current_scope.span).to equal(inner)
    expect(inner.parent_span_id).to eq(outer.span_id)

    inner.finish
    expect(hub.current_scope.span).to equal(outer)
    outer.finish
    expect(hub.current_scope.span).to be_nil
  end

  it "Hub#start_span with a block records the exception, ends the span and re-raises" do
    hub = Logtide::Hub.new(client)
    expect { hub.start_span("op") { raise IOError, "disk" } }.to raise_error(IOError, "disk")

    otlp = span_batcher.events.last.to_otlp
    expect(otlp["status"]).to eq("code" => 2, "message" => "disk")
    expect(otlp["events"].map { |e| e["name"] }).to include("exception")
    expect(hub.current_scope.span).to be_nil
  end

  it "Hub#start_span passes kind, attributes and links" do
    hub = Logtide::Hub.new(client)
    hub.start_span("job", kind: :consumer, attributes: { "q" => "mail" },
                          links: [{ trace_id: "c" * 32, span_id: "d" * 16 }]) { nil }

    otlp = span_batcher.events.last.to_otlp
    expect(otlp["kind"]).to eq(5)
    expect(otlp["attributes"]).to include("key" => "q", "value" => { "stringValue" => "mail" })
    expect(otlp["links"].size).to eq(1)
  end

  it "yields a harmless span when there is no client" do
    hub = Logtide::Hub.new(nil)
    result = hub.start_span("op") { |span| span.set_attribute("a", 1) && :done }
    expect(result).to eq(:done)
  end

  describe "sampling once per trace" do
    it "decides roots by trace id and tags sampled roots with the threshold" do
      instance = client(traces_sample_rate: 0.5)
      kept = dropped = 0
      80.times do
        span = instance.start_span("r", scope: Logtide::Scope.new)
        r = span.trace_id[-14..].to_i(16)
        expect(span.sampled?).to eq(r >= 2**55)
        if span.sampled?
          kept += 1
          expect(span.tracestate).to eq("ot=th:8")
        else
          dropped += 1
          expect(span.tracestate).to be_nil
        end
      end
      expect(kept).to be > 10
      expect(dropped).to be > 10
    end

    it "does not add a tracestate at rate 1 or 0" do
      expect(client.start_span("r", scope: Logtide::Scope.new).tracestate).to be_nil
      expect(client(traces_sample_rate: 0).start_span("r", scope: Logtide::Scope.new).tracestate).to be_nil
    end

    it "children follow the parent whatever the rate" do
      instance = client(traces_sample_rate: 0.5)
      scope = Logtide::Scope.new
      root = instance.start_span("root", scope: scope)
      scope.set_span(root)
      child = instance.start_span("child", scope: scope)

      expect(child.sampled?).to eq(root.sampled?)
      expect(child.tracestate).to eq(root.tracestate)
    end

    it "an inbound context follows its flag and tracestate" do
      instance = client(traces_sample_rate: 0)
      scope = Logtide::Scope.new.set_trace_context("a" * 32, "b" * 16, sampled: true, tracestate: "vendor=1")
      span = instance.start_span("s", scope: scope)

      expect(span.sampled?).to be(true)
      expect(span.parent_span_id).to eq("b" * 16)
      expect(span.tracestate).to eq("vendor=1")

      off = Logtide::Scope.new.set_trace_context("a" * 32, "b" * 16, sampled: false)
      expect(instance.start_span("s", scope: off).sampled?).to be(false)
    end
  end

  it "outbound headers use the active span, its sampled flag and tracestate" do
    hub = Logtide::Hub.new(client(traces_sample_rate: 0.5))
    span = hub.start_span("op")
    headers = hub.trace_propagation_headers

    flag = span.sampled? ? "01" : "00"
    expect(headers["traceparent"]).to eq("00-#{span.trace_id}-#{span.span_id}-#{flag}")
    if span.sampled?
      expect(headers["tracestate"]).to eq("ot=th:8")
    else
      expect(headers).not_to have_key("tracestate")
    end
    span.finish
  end

  it "outbound headers reflect an unsampled inbound context" do
    hub = Logtide::Hub.new(client)
    hub.configure_scope { |s| s.set_trace_context("a" * 32, "b" * 16, sampled: false) }
    expect(hub.trace_propagation_headers["traceparent"]).to eq("00-#{"a" * 32}-#{"b" * 16}-00")
  end

  it "scope trace context without a span is a remote parent for logs" do
    instance = client
    scope = Logtide::Scope.new.set_trace_context("a" * 32, "b" * 16)
    instance.capture_log("info", "x", scope: scope)
    expect(batcher.events.last["trace_id"]).to eq("a" * 32)
  end
end
