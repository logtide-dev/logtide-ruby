# frozen_string_literal: true

# Conformance: C15 (traceparent inbound), C27 (middleware error capture),
# C20 (scope isolation). Spec 004 section 6.
RSpec.describe Logtide::Rack::Middleware do
  let(:batcher) { FakeBatcher.new }
  let(:span_batcher) { FakeBatcher.new }

  before do
    config = Logtide::Configuration.new(dsn: "https://lp_k@h", service: "web")
    Logtide.instance_variable_set(:@main_hub,
                                  Logtide::Hub.new(Logtide::Client.new(config, batcher: batcher,
                                                                               span_batcher: span_batcher)))
  end

  after { Logtide.reset! }

  def ok_app
    ->(_env) { [200, {}, ["ok"]] }
  end

  def env_for(path, extra = {})
    { "REQUEST_METHOD" => "GET", "PATH_INFO" => path }.merge(extra)
  end

  it "C15: applies the inbound traceparent to captured entries" do
    described_class.new(ok_app).call(env_for("/users", "HTTP_TRACEPARENT" => "00-#{"a" * 32}-#{"b" * 16}-01"))

    event = batcher.events.last
    expect(event["trace_id"]).to eq("a" * 32)
    expect(event["span_id"]).to match(/\A[a-f0-9]{16}\z/)
  end

  it "C15: parents the server span on the inbound span id" do
    described_class.new(ok_app).call(env_for("/users", "HTTP_TRACEPARENT" => "00-#{"a" * 32}-#{"b" * 16}-01"))

    span = span_batcher.events.last.to_otlp
    expect(span["parentSpanId"]).to eq("b" * 16)
    expect(batcher.events.last["span_id"]).to eq(span["spanId"])
  end

  it "generates a trace id when no traceparent is present" do
    described_class.new(ok_app).call(env_for("/users"))

    expect(batcher.events.last["trace_id"]).to match(/\A[a-f0-9]{32}\z/)
  end

  it "C27: captures an unhandled exception and re-raises it" do
    app = ->(_env) { raise ArgumentError, "boom" }
    middleware = described_class.new(app)

    expect { middleware.call(env_for("/x")) }.to raise_error(ArgumentError, "boom")

    event = batcher.events.last
    expect(event["level"]).to eq("error")
    expect(event["metadata"]["exception"]["type"]).to eq("ArgumentError")
    expect(event["metadata"]["tags"]["http.status_code"]).to eq("500")
  end

  it "emits a request log with http tags and a duration" do
    described_class.new(ok_app).call(env_for("/users"))

    event = batcher.events.last
    expect(event["level"]).to eq("info")
    tags = event["metadata"]["tags"]
    expect(tags["http.method"]).to eq("GET")
    expect(tags).not_to have_key("http.route")
    expect(tags["http.status_code"]).to eq("200")
    expect(tags).to have_key("duration_ms")
  end

  it "adds request and response breadcrumbs" do
    described_class.new(ok_app).call(env_for("/users"))

    categories = batcher.events.last["metadata"]["breadcrumbs"].map { |c| c["category"] }
    expect(categories).to eq(%w[request response])
  end

  it "skips configured health paths" do
    described_class.new(ok_app).call(env_for("/health"))

    expect(batcher.events).to be_empty
  end

  it "C20: isolates scope across concurrent requests" do
    app = lambda do |env|
      Logtide.configure_scope { |scope| scope.set_tag("rid", env["PATH_INFO"]) }
      [200, {}, ["ok"]]
    end
    middleware = described_class.new(app)

    %w[/a /b].map { |path| Thread.new { middleware.call(env_for(path)) } }.each(&:join)

    rids = batcher.events.map { |event| event["metadata"]["tags"]["rid"] }
    expect(rids).to contain_exactly("/a", "/b")
  end
end
