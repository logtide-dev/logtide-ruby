# frozen_string_literal: true

RSpec.describe Logtide::Rack::Middleware, "tracing" do # rubocop:disable RSpec/DescribeMethod
  let(:batcher) { FakeBatcher.new }
  let(:span_batcher) { FakeBatcher.new }
  let(:rate) { 1.0 }

  before do
    config = Logtide::Configuration.new(dsn: "https://lp_k@h", service: "web", traces_sample_rate: rate)
    client = Logtide::Client.new(config, batcher: batcher, span_batcher: span_batcher)
    Logtide.instance_variable_set(:@main_hub, Logtide::Hub.new(client))
  end

  after { Logtide.reset! }

  def env_for(path, extra = {})
    { "REQUEST_METHOD" => "GET", "PATH_INFO" => path, "SCRIPT_NAME" => "" }.merge(extra)
  end

  def run(app, env)
    described_class.new(app).call(env)
  end

  def spans = span_batcher.events.map(&:to_otlp)

  def value_of(span, key) = span["attributes"].find { |a| a["key"] == key }&.dig("value")

  it "exports a root SERVER span named after the method when no route is known" do
    run(->(_e) { [200, {}, ["ok"]] }, env_for("/users/42"))

    span = spans.fetch(0)
    expect(span["name"]).to eq("GET")
    expect(span["kind"]).to eq(2)
    expect(span).not_to have_key("parentSpanId")
    expect(value_of(span, "http.method")).to eq("stringValue" => "GET")
    expect(value_of(span, "http.status_code")).to eq("intValue" => 200)
    expect(value_of(span, "http.target")).to eq("stringValue" => "/users/42")
    expect(value_of(span, "http.route")).to be_nil
  end

  it "names the span with the route set during the request (logtide.route)" do
    app = lambda do |env|
      env["logtide.route"] = "/users/:id"
      [200, {}, ["ok"]]
    end
    run(app, env_for("/users/42"))

    span = spans.fetch(0)
    expect(span["name"]).to eq("GET /users/:id")
    expect(value_of(span, "http.route")).to eq("stringValue" => "/users/:id")
  end

  it "reads the Sinatra route and strips the method" do
    app = lambda do |env|
      env["sinatra.route"] = "GET /orders/:id"
      [200, {}, []]
    end
    run(app, env_for("/orders/9"))
    expect(spans.fetch(0)["name"]).to eq("GET /orders/:id")
  end

  it "reads the Rails route pattern and drops the format suffix" do
    app = lambda do |env|
      env["action_dispatch.route_uri_pattern"] = "/posts/:id(.:format)"
      [200, {}, []]
    end
    run(app, env_for("/posts/1"))
    expect(spans.fetch(0)["name"]).to eq("GET /posts/:id")
  end

  it "reads the Rails route object when the pattern header was never materialised" do
    spec = Struct.new(:spec).new("/things/:id(.:format)")
    route = Struct.new(:path).new(spec)
    app = lambda do |env|
      env["action_dispatch.route"] = route
      [200, {}, []]
    end
    run(app, env_for("/things/1"))
    expect(spans.fetch(0)["name"]).to eq("GET /things/:id")
  end

  it "falls back to controller#action when Rails gives no pattern" do
    app = lambda do |env|
      env["action_dispatch.request.path_parameters"] = { controller: "posts", action: "show" }
      [200, {}, []]
    end
    run(app, env_for("/posts/1"))
    expect(spans.fetch(0)["name"]).to eq("GET posts#show")
  end

  it "prefixes the route with the mount point seen on entry" do
    app = lambda do |env|
      env["sinatra.route"] = "GET /users/:id"
      [200, {}, []]
    end
    run(app, env_for("/users/1", "SCRIPT_NAME" => "/api/v1"))
    expect(spans.fetch(0)["name"]).to eq("GET /api/v1/users/:id")
  end

  it "makes logs and manual spans point at the exported server span" do
    app = lambda do |_env|
      Logtide.info("inside")
      Logtide.start_span("work") { nil }
      [200, {}, []]
    end
    run(app, env_for("/x", "HTTP_TRACEPARENT" => "00-#{"a" * 32}-#{"b" * 16}-01"))

    server = spans.find { |s| s["kind"] == 2 }
    child = spans.find { |s| s["name"] == "work" }
    expect(child["parentSpanId"]).to eq(server["spanId"])
    expect(child["traceId"]).to eq(server["traceId"])
    inside = batcher.events.find { |e| e["message"] == "inside" }
    expect(inside["span_id"]).to eq(server["spanId"])
    expect(inside["trace_id"]).to eq(server["traceId"])
    expect(server["parentSpanId"]).to eq("b" * 16)
  end

  it "records exceptions and marks the span ERROR, then re-raises" do
    expect { run(->(_e) { raise ArgumentError, "boom" }, env_for("/x")) }.to raise_error(ArgumentError)

    span = spans.fetch(0)
    expect(span["status"]).to eq("code" => 2, "message" => "boom")
    expect(span["events"].map { |e| e["name"] }).to eq(["exception"])
    expect(value_of(span, "http.status_code")).to eq("intValue" => 500)
  end

  it "reports the status Rails maps an escaping error to" do
    wrapper = Class.new { def self.status_code_for_exception(name) = name == "MissingThing" ? 404 : 500 }
    stub_const("ActionDispatch::ExceptionWrapper", wrapper)
    stub_const("MissingThing", Class.new(StandardError))

    expect { run(->(_e) { raise MissingThing, "gone" }, env_for("/x")) }.to raise_error(MissingThing)

    span = spans.fetch(0)
    expect(value_of(span, "http.status_code")).to eq("intValue" => 404)
    expect(span["events"].map { |e| e["name"] }).to eq(["exception"])
  end

  it "does not mark the span ERROR when Rails turns the exception into a 4xx" do
    stub_const("ActionDispatch::ExceptionWrapper", Class.new { def self.status_code_for_exception(_name) = 404 })
    app = ->(_e) { raise "no such record" }

    expect { run(app, env_for("/posts/9")) }.to raise_error("no such record")
    span = spans.fetch(0)
    expect(span["status"]).to eq("code" => 1)
    expect(span["events"].map { |e| e["name"] }).to eq(["exception"])
  end

  it "returns the response of the app when our own bookkeeping fails" do
    middleware = described_class.new(->(_e) { [200, {}, ["ok"]] })
    allow(middleware).to receive(:resolve_route).and_raise("telemetry bug")

    expect(middleware.call(env_for("/x"))).to eq([200, {}, ["ok"]])
    expect(spans.size).to eq(1)
  end

  it "re-raises the error of the app when our own bookkeeping fails" do
    middleware = described_class.new(->(_e) { raise "app error" })
    allow(middleware).to receive(:resolve_route).and_raise("telemetry bug")

    expect { middleware.call(env_for("/x")) }.to raise_error("app error")
    expect(spans.size).to eq(1)
  end

  it "marks 5xx responses ERROR and leaves 4xx alone" do
    run(->(_e) { [503, {}, []] }, env_for("/a"))
    run(->(_e) { [404, {}, []] }, env_for("/b"))

    expect(spans[0]["status"]["code"]).to eq(2)
    expect(spans[1]["status"]["code"]).to eq(1)
  end

  it "restores the previous active span after the request" do
    run(->(_e) { [200, {}, []] }, env_for("/a"))
    expect(Logtide.current_hub.current_scope.span).to be_nil
  end

  context "with a legacy X-Trace-ID" do
    it "uses a valid 32 hex id as the trace id" do
      run(->(_e) { [200, {}, []] }, env_for("/a", "HTTP_X_TRACE_ID" => "ABCDEF0123456789abcdef0123456789"))
      expect(spans.fetch(0)["traceId"]).to eq("abcdef0123456789abcdef0123456789")
    end

    it "accepts a dashed uuid" do
      run(->(_e) { [200, {}, []] }, env_for("/a", "HTTP_X_TRACE_ID" => "123e4567-e89b-12d3-a456-426614174000"))
      expect(spans.fetch(0)["traceId"]).to eq("123e4567e89b12d3a456426614174000")
    end

    it "never lets an invalid value become the trace id" do
      ["req-123", "0" * 32, "g" * 32, "a" * 31].each do |bad|
        span_batcher.events.clear
        run(->(_e) { [200, {}, []] }, env_for("/a", "HTTP_X_TRACE_ID" => bad))
        expect(spans.fetch(0)["traceId"]).to match(/\A(?!0+\z)[0-9a-f]{32}\z/)
        expect(spans.fetch(0)["traceId"]).not_to eq(bad)
      end
    end
  end

  context "with an inbound traceparent flagged unsampled" do
    it "exports no span but logs still carry the ids" do
      run(->(_e) { Logtide.info("hi") && [200, {}, []] },
          env_for("/a", "HTTP_TRACEPARENT" => "00-#{"a" * 32}-#{"b" * 16}-00"))

      expect(spans).to be_empty
      expect(batcher.events.map { |e| e["trace_id"] }.uniq).to eq(["a" * 32])
    end
  end

  context "with an inbound traceparent flagged sampled and a low rate" do
    let(:rate) { 0 }

    it "follows the parent" do
      run(->(_e) { [200, {}, []] }, env_for("/a", "HTTP_TRACEPARENT" => "00-#{"a" * 32}-#{"b" * 16}-01",
                                                  "HTTP_TRACESTATE" => "vendor=x"))
      expect(spans.fetch(0)["traceState"]).to eq("vendor=x")
    end
  end

  context "when the trace rate is 0 and there is no inbound context" do
    let(:rate) { 0 }

    it "exports nothing" do
      run(->(_e) { [200, {}, []] }, env_for("/a"))
      expect(spans).to be_empty
    end
  end

  it "ignores an invalid inbound traceparent" do
    run(->(_e) { [200, {}, []] }, env_for("/a", "HTTP_TRACEPARENT" => "00-#{"0" * 32}-#{"b" * 16}-01"))
    expect(spans.fetch(0)).not_to have_key("parentSpanId")
  end

  context "with an active OpenTelemetry span" do
    let(:fake_span) do
      Class.new do
        attr_reader :attrs, :status, :recorded
        attr_accessor :name

        def initialize
          (@attrs = {}
           @recorded = [])
        end

        def context
          Struct.new(:valid?, :hex_trace_id, :hex_span_id, :trace_flags, :tracestate).new(true, "c" * 32,
                                                                                          "d" * 16, nil, nil)
        end

        def recording? = true
        def set_attribute(key, value) = @attrs[key] = value
        def record_exception(error) = @recorded << error

        attr_writer :status
      end.new
    end

    before do
      allow(Logtide::Tracing::OtelBridge).to receive(:current_span).and_return(fake_span)
    end

    it "does not create a second server span and enriches the OTel one" do
      app = lambda do |env|
        env["logtide.route"] = "/users/:id"
        [200, {}, []]
      end
      run(app, env_for("/users/3"))

      expect(spans).to be_empty
      expect(fake_span.name).to eq("GET /users/:id")
      expect(fake_span.attrs["http.route"]).to eq("/users/:id")
    end
  end
end
