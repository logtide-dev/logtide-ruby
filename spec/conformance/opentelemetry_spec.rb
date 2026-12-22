# frozen_string_literal: true

begin
  require "logtide/opentelemetry"
rescue LoadError
  otel_missing = true
end

RSpec.describe "OpenTelemetry preset", skip: (otel_missing ? "opentelemetry gems not installed" : false) do
  let(:batcher) { FakeBatcher.new }

  let(:memory_exporter) { OpenTelemetry::SDK::Trace::Export::InMemorySpanExporter.new }

  before { allow(OpenTelemetry::Exporter::OTLP::Exporter).to receive(:new).and_return(memory_exporter) }

  def build(**opts)
    Logtide::Otel.configure_tracing(service: "svc", api_url: "http://logs.example.com", api_key: "lp_key",
                                    set_global: false, **opts)
  end

  def sampler_for(rate)
    Logtide::Otel::TraceIdSampler.new(rate)
  end

  def run_sampler(sampler, trace_id) # rubocop:disable Naming/PredicateMethod
    sampler.should_sample?(trace_id: [trace_id].pack("H*"), parent_context: OpenTelemetry::Context::ROOT,
                           links: nil, name: "x", kind: :server, attributes: nil)
  end

  after { Logtide.reset! }

  it "returns a provider with the LogTide resource identity" do
    provider = build(environment: "staging", release: "1.2.3")
    attrs = provider.resource.attribute_enumerator.to_h

    expect(attrs).to include("service.name" => "svc", "deployment.environment" => "staging",
                             "service.version" => "1.2.3")
    provider.shutdown
  end

  it "only sets environment and version when given" do
    provider = build
    expect(provider.resource.attribute_enumerator.to_h).not_to have_key("deployment.environment")
    provider.shutdown
  end

  it "sets host.name from hostname, and none for an empty one" do
    named = build(hostname: "web-01")
    unnamed = build(hostname: "")

    expect(named.resource.attribute_enumerator.to_h).to include("host.name" => "web-01")
    expect(unnamed.resource.attribute_enumerator.to_h).not_to have_key("host.name")
    [named, unnamed].each(&:shutdown)
  end

  it "exports to /v1/otlp/traces with the X-API-Key header" do
    build.shutdown
    expect(OpenTelemetry::Exporter::OTLP::Exporter).to have_received(:new)
      .with(endpoint: "http://logs.example.com/v1/otlp/traces", headers: { "X-API-Key" => "lp_key" })
  end

  it "exports finished spans with the sampled root tracestate" do
    provider = build(traces_sample_rate: 0.5)
    20.times { provider.tracer("t").in_span("s") { nil } }
    provider.force_flush

    spans = memory_exporter.finished_spans
    expect(spans).not_to be_empty
    expect(spans.map { |s| s.tracestate.to_s }.uniq).to eq(["ot=th:8"])
    expect(spans.map { |s| s.hex_trace_id[-14..].to_i(16) }).to all(be >= 2**55)
    provider.shutdown
  end

  it "requires an endpoint" do
    expect { Logtide::Otel.configure_tracing(service: "svc") }.to raise_error(ArgumentError, /dsn/)
  end

  it "rejects an out of range rate" do
    expect { build(traces_sample_rate: 1.5) }.to raise_error(ArgumentError, /between/)
  end

  it "installs the provider and the trace context propagator globally" do
    provider = Logtide::Otel.configure_tracing(service: "svc", api_url: "https://x.example.com/", api_key: "k")
    expect(OpenTelemetry.tracer_provider).to equal(provider)
    expect(OpenTelemetry.propagation).to equal(OpenTelemetry::Trace::Propagation::TraceContext.text_map_propagator)
    provider.shutdown
  end

  describe Logtide::Otel::TraceIdSampler do
    let(:low) { ("a" * 18) + ("0" * 14) }
    let(:high) { ("a" * 18) + ("f" * 14) }

    it "decides by trace id and tags sampled roots with the threshold" do
      sampler = sampler_for(0.5)
      kept = run_sampler(sampler, high)
      dropped = run_sampler(sampler, low)

      expect(kept.sampled?).to be(true)
      expect(kept.tracestate.to_s).to eq("ot=th:8")
      expect(dropped.sampled?).to be(false)
    end

    it "adds no tracestate at rate 1" do
      result = run_sampler(sampler_for(1.0), low)
      expect(result.sampled?).to be(true)
      expect(result.tracestate.to_s).to eq("")
    end

    it "keeps nothing at rate 0" do
      expect(run_sampler(sampler_for(0), high).sampled?).to be(false)
    end
  end

  it "follows the parent: an unsampled remote parent drops, a sampled one keeps, whatever the rate" do
    sampler = build(traces_sample_rate: 0.0).sampler
    ctx = lambda do |flags|
      span_context = OpenTelemetry::Trace::SpanContext.new(
        trace_id: ["a" * 32].pack("H*"), span_id: ["b" * 16].pack("H*"), trace_flags: flags, remote: true
      )
      OpenTelemetry::Trace.context_with_span(OpenTelemetry::Trace.non_recording_span(span_context))
    end
    args = { trace_id: ["a" * 32].pack("H*"), links: nil, name: "x", kind: :server, attributes: nil }

    expect(sampler.should_sample?(parent_context: ctx.call(OpenTelemetry::Trace::TraceFlags::SAMPLED),
                                  **args).sampled?).to be(true)
    expect(sampler.should_sample?(parent_context: ctx.call(OpenTelemetry::Trace::TraceFlags::DEFAULT),
                                  **args).sampled?).to be(false)
  end

  describe "log correlation" do
    it "stamps logs with the active OpenTelemetry span" do
      provider = build
      config = Logtide::Configuration.new(dsn: "https://lp_k@h", service: "svc")
      client = Logtide::Client.new(config, batcher: batcher, span_batcher: FakeBatcher.new)
      tracer = provider.tracer("test")

      tracer.in_span("work") do |span|
        client.capture_log("info", "inside", scope: Logtide::Scope.new)
        event = batcher.events.last
        expect(event["trace_id"]).to eq(span.context.hex_trace_id)
        expect(event["span_id"]).to eq(span.context.hex_span_id)
      end
      provider.shutdown
    end

    it "uses the active OpenTelemetry span for outbound headers" do
      provider = build
      hub = Logtide::Hub.new(nil)

      provider.tracer("test").in_span("work") do |span|
        expect(hub.trace_propagation_headers["traceparent"])
          .to eq("00-#{span.context.hex_trace_id}-#{span.context.hex_span_id}-01")
      end
      provider.shutdown
    end
  end

  describe "the middleware" do
    it "uses the active OpenTelemetry server span instead of starting its own" do
      provider = build
      span_batcher = FakeBatcher.new
      config = Logtide::Configuration.new(dsn: "https://lp_k@h", service: "svc")
      Logtide.instance_variable_set(:@main_hub,
                                    Logtide::Hub.new(Logtide::Client.new(config, batcher: batcher,
                                                                                 span_batcher: span_batcher)))
      app = lambda do |env|
        env["logtide.route"] = "/users/:id"
        [200, {}, []]
      end
      env = { "REQUEST_METHOD" => "GET", "PATH_INFO" => "/users/1", "SCRIPT_NAME" => "" }
      captured = nil

      provider.tracer("test").in_span("GET", kind: :server) do |span|
        Logtide::Rack::Middleware.new(app).call(env)
        captured = span
      end

      expect(span_batcher.events).to be_empty
      expect(captured.name).to eq("GET /users/:id")
      expect(captured.attributes["http.route"]).to eq("/users/:id")
      provider.shutdown
    end

    it "marks the OpenTelemetry span ERROR on a 5xx response" do
      provider = build
      config = Logtide::Configuration.new(dsn: "https://lp_k@h", service: "svc")
      Logtide.instance_variable_set(:@main_hub, Logtide::Hub.new(Logtide::Client.new(config, batcher: batcher)))
      env = { "REQUEST_METHOD" => "GET", "PATH_INFO" => "/x", "SCRIPT_NAME" => "" }
      captured = nil

      provider.tracer("test").in_span("GET", kind: :server) do |span|
        Logtide::Rack::Middleware.new(->(_e) { [503, {}, []] }).call(env)
        captured = span
      end

      expect(captured.status.code).to eq(OpenTelemetry::Trace::Status::ERROR)
      provider.shutdown
    end
  end
end
