# frozen_string_literal: true

# Conformance: C20 (scope isolation) at the hub level, plus the module API.
# Spec 004 sections 1, 3, 4.
RSpec.describe Logtide::Hub do
  subject(:hub) { described_class.new(client) }

  let(:client) { FakeClient.new }

  it "captures with the current scope" do
    hub.configure_scope { |scope| scope.set_tag("env", "prod") }
    hub.capture_log("info", "hi")

    expect(client.calls.last[:scope].tags).to eq("env" => "prod")
  end

  it "with_scope isolates temporary changes" do
    hub.configure_scope { |scope| scope.set_tag("base", "1") }
    hub.with_scope { |scope| scope.set_tag("temp", "2") }
    hub.capture_log("info", "after")

    expect(client.calls.last[:scope].tags).to eq("base" => "1")
  end

  it "C20: clones isolate scope state across requests" do
    request_a = hub.clone
    request_b = hub.clone
    request_a.configure_scope { |scope| scope.set_tag("req", "a") }
    request_b.configure_scope { |scope| scope.set_tag("req", "b") }

    request_a.capture_log("info", "x")
    request_b.capture_log("info", "y")

    expect(client.calls[0][:scope].tags).to eq("req" => "a")
    expect(client.calls[1][:scope].tags).to eq("req" => "b")
  end

  it "is a safe no-op when there is no client" do
    nullhub = described_class.new(nil)

    expect { nullhub.capture_log("info", "hi") }.not_to raise_error
  end
end

RSpec.describe Logtide do
  let(:client) { FakeClient.new }

  after { described_class.reset! }

  def bind(client)
    described_class.current_hub = Logtide::Hub.new(client)
  end

  it "capture methods are safe no-ops before init" do
    described_class.reset!
    expect { described_class.info("hi") }.not_to raise_error
  end

  it "maps the five level shortcuts" do
    bind(client)
    described_class.debug("d")
    described_class.info("i")
    described_class.warn("w")
    described_class.error("e")
    described_class.critical("c")

    expect(client.calls.map { |call| call[:level] }).to eq(%w[debug info warn error critical])
  end

  it "lets error accept an exception as the second argument" do
    bind(client)
    error = RuntimeError.new("boom")
    described_class.error("failed", error)

    expect(client.exceptions.last[:exception]).to eq(error)
    expect(client.exceptions.last[:opts]).to include(message: "failed", level: "error")
  end

  it "exposes capture_exception and configure_scope" do
    bind(client)
    described_class.configure_scope { |scope| scope.set_tag("k", "v") }
    described_class.capture_exception(RuntimeError.new("x"))

    expect(client.exceptions.last[:scope].tags).to eq("k" => "v")
  end

  it "builds a hub from init and closes cleanly" do
    hub = described_class.init(dsn: "https://lp_k@127.0.0.1:9", service: "svc")

    expect(hub).to be_a(Logtide::Hub)
    described_class.close(0.1)
  end
end
