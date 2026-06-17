# frozen_string_literal: true

# Conformance: C26 (log/trace correlation), C23 (traces sampling), and the
# span lifecycle. Spec 005 sections 4-5.
RSpec.describe "tracing integration" do
  let(:batcher) { FakeBatcher.new }
  let(:span_batcher) { FakeBatcher.new }

  def client(**options)
    config = Logtide::Configuration.new(dsn: "https://lp_k@h", service: "svc", **options)
    Logtide::Client.new(config, batcher: batcher, span_batcher: span_batcher)
  end

  it "C26: a log captured inside an active span carries the span ids" do
    instance = client
    scope = Logtide::Scope.new
    span = instance.start_span("op", scope: scope)
    scope.set_span(span)

    instance.capture_log("info", "inside", scope: scope)

    event = batcher.events.last
    expect(event["trace_id"]).to eq(span.trace_id)
    expect(event["span_id"]).to eq(span.span_id)
  end

  it "C24: a sampled span is exported when finished" do
    instance = client(traces_sample_rate: 1.0)
    span = instance.start_span("op", scope: Logtide::Scope.new)

    span.finish

    expect(span_batcher.events).to include(span)
  end

  it "C23: traces_sample_rate 0 makes spans no-op while logs still flow" do
    instance = client(traces_sample_rate: 0)
    span = instance.start_span("op", scope: Logtide::Scope.new)
    expect(span.sampled?).to be(false)

    span.finish
    expect(span_batcher.events).to be_empty

    instance.capture_log("info", "still here", scope: Logtide::Scope.new)
    expect(batcher.events).not_to be_empty
  end

  it "child spans inherit the parent trace id and sampling decision" do
    instance = client(traces_sample_rate: 0)
    scope = Logtide::Scope.new
    root = instance.start_span("root", scope: scope)
    scope.set_span(root)

    child = instance.start_span("child", scope: scope)

    expect(child.trace_id).to eq(root.trace_id)
    expect(child.parent_span_id).to eq(root.span_id)
    expect(child.sampled?).to eq(root.sampled?)
  end

  it "C25: builds outbound traceparent headers from the active span, never X-Trace-ID" do
    hub = Logtide::Hub.new(client)

    captured = nil
    headers = hub.start_span("op") do
      captured = hub.current_scope.span
      hub.trace_propagation_headers
    end

    expect(headers["traceparent"]).to eq("00-#{captured.trace_id}-#{captured.span_id}-01")
    expect(headers).not_to have_key("X-Trace-ID")
  end

  it "returns empty propagation headers when there is no trace context" do
    expect(Logtide::Hub.new(client).trace_propagation_headers).to eq({})
  end

  it "Hub#start_span activates the span during the block and restores it after" do
    hub = Logtide::Hub.new(client)
    expect(hub.current_scope.span).to be_nil

    active = nil
    hub.start_span("op") { active = hub.current_scope.span }

    expect(active).to be_a(Logtide::Tracing::Span)
    expect(hub.current_scope.span).to be_nil
  end
end
