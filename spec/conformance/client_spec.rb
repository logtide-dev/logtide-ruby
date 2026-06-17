# frozen_string_literal: true

# Conformance: C16 (no PII by default), C22 (before_send), C23 (sampling),
# plus the capture pipeline (scope merge, sdk stamp, global metadata,
# exception capture, trace correlation).
RSpec.describe Logtide::Client do
  let(:batcher) { FakeBatcher.new }

  def client(**options)
    config = Logtide::Configuration.new(dsn: "https://lp_secretkey@h", service: "svc", **options)
    described_class.new(config, batcher: batcher)
  end

  def last_event
    batcher.events.last
  end

  describe "#capture_log" do
    it "stamps service, sdk, environment and merges global + scope + entry metadata" do
      scope = Logtide::Scope.new.set_extra("request_id", "r1").set_tag("env", "prod")
      client(global_metadata: { "app" => "checkout" }).capture_log("info", "hello", { "k" => "v" }, scope: scope)

      event = last_event
      expect(event["service"]).to eq("svc")
      expect(event["level"]).to eq("info")
      expect(event["message"]).to eq("hello")
      expect(event["metadata"]["sdk"]["name"]).to eq("logtide-ruby")
      expect(event["metadata"]["environment"]).to eq("production")
      expect(event["metadata"]["app"]).to eq("checkout")
      expect(event["metadata"]["request_id"]).to eq("r1")
      expect(event["metadata"]["k"]).to eq("v")
      expect(event["metadata"]["tags"]).to eq("env" => "prod")
    end

    it "lets entry metadata win over scope and global metadata" do
      scope = Logtide::Scope.new.set_extra("shared", "scope")
      client(global_metadata: { "shared" => "global" }).capture_log("info", "m", { "shared" => "entry" }, scope: scope)

      expect(last_event["metadata"]["shared"]).to eq("entry")
    end

    it "generates a 32 hex event_id" do
      client.capture_log("info", "m", scope: Logtide::Scope.new)

      expect(last_event["metadata"]["event_id"]).to match(/\A[a-f0-9]{32}\z/)
    end

    it "includes scope breadcrumbs in wire order" do
      scope = Logtide::Scope.new
      scope.add_breadcrumb(Logtide::Breadcrumb.new(message: "first"))
      scope.add_breadcrumb(Logtide::Breadcrumb.new(message: "second"))
      client.capture_log("info", "m", scope: scope)

      expect(last_event["metadata"]["breadcrumbs"].map { |c| c["message"] }).to eq(%w[first second])
    end

    it "resolves trace context from the scope, entry value winning" do
      scope = Logtide::Scope.new.set_trace_context("a" * 32, "b" * 16)
      client.capture_log("info", "m", scope: scope)
      expect(last_event["trace_id"]).to eq("a" * 32)
      expect(last_event["span_id"]).to eq("b" * 16)

      client.capture_log("info", "m", scope: scope, trace_id: "c" * 32, span_id: "d" * 16)
      expect(last_event["trace_id"]).to eq("c" * 32)
    end

    it "C16: sends no user when none was set and never leaks the api key" do
      client.capture_log("info", "hi", scope: Logtide::Scope.new)

      expect(last_event["metadata"]).not_to have_key("user")
      expect(last_event.to_s).not_to include("lp_secretkey")
    end

    it "C16: sends an explicitly set user even with send_default_pii off" do
      scope = Logtide::Scope.new.set_user(id: "u1", email: "a@b.c")
      client.capture_log("info", "hi", scope: scope)

      expect(last_event["metadata"]["user"]).to eq("id" => "u1", "email" => "a@b.c")
    end

    it "C22: applies before_send mutations to the wire event" do
      hook = ->(event, _hint) { event.tap { |e| e["metadata"]["added"] = true } }
      client(before_send: hook).capture_log("info", "hi", scope: Logtide::Scope.new)

      expect(last_event["metadata"]["added"]).to be(true)
    end

    it "C22: drops the event when before_send returns nil" do
      client(before_send: ->(_event, _hint) { nil }).capture_log("info", "hi", scope: Logtide::Scope.new)

      expect(batcher.events).to be_empty
    end

    it "runs scope event processors and drops on nil" do
      scope = Logtide::Scope.new.add_event_processor(->(_event, _hint) { nil })
      client.capture_log("info", "hi", scope: scope)

      expect(batcher.events).to be_empty
    end

    it "C23: drops all logs when sample_rate is 0" do
      client(sample_rate: 0).capture_log("info", "hi", scope: Logtide::Scope.new)

      expect(batcher.events).to be_empty
    end
  end

  describe "#capture_exception" do
    def raised
      raise ArgumentError, "boom"
    rescue ArgumentError => e
      e
    end

    it "captures the exception into metadata.exception at error level" do
      client.capture_exception(raised, scope: Logtide::Scope.new)

      event = last_event
      expect(event["level"]).to eq("error")
      expect(event["metadata"]["exception"]["type"]).to eq("ArgumentError")
      expect(event["metadata"]["exception"]["message"]).to eq("boom")
      expect(event["metadata"]["exception"]["language"]).to eq("ruby")
    end

    it "omits the stacktrace when attach_stacktrace is false" do
      client(attach_stacktrace: false).capture_exception(raised, scope: Logtide::Scope.new)

      expect(last_event["metadata"]["exception"]).not_to have_key("stacktrace")
    end
  end

  describe "lifecycle" do
    it "exposes metrics and delegates flush/close to the batcher" do
      instance = client
      expect(instance.metrics).to include(:logs_sent, :logs_dropped)

      instance.flush
      instance.close
      expect(batcher).to be_flushed
      expect(batcher).to be_closed
    end
  end
end
