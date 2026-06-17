# frozen_string_literal: true

require "json"

# Conformance: C01 (basic log), C04 (wire format strictness),
# C17 (serialisation robustness), C18 (timestamp fidelity).
# Spec 003 - the entry top level carries only
# time|service|level|message|metadata|trace_id|span_id|session_id; everything
# else lives under metadata with the reserved names from 003 section 3.
RSpec.describe Logtide::Event do
  describe "#to_wire" do
    it "C01: carries the required top-level fields and a stamped sdk" do
      event = described_class.new(
        service: "checkout",
        level: "info",
        message: "hello",
        metadata: { "k" => "v" }
      )

      wire = event.to_wire

      expect(wire["service"]).to eq("checkout")
      expect(wire["level"]).to eq("info")
      expect(wire["message"]).to eq("hello")
      expect(wire["metadata"]["k"]).to eq("v")
      expect(wire["metadata"]["sdk"]).to eq("name" => "logtide-ruby", "version" => Logtide::VERSION)
    end

    it "C01: stamps an RFC 3339 UTC time with a Z suffix" do
      event = described_class.new(service: "s", level: "info", message: "m")

      expect(event.to_wire["time"]).to match(/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z\z/)
    end

    it "C01: lets a caller-provided sdk value win over the default stamp" do
      event = described_class.new(
        service: "s", level: "info", message: "m",
        metadata: { "sdk" => { "name" => "logtide-ruby", "version" => "9.9.9" } }
      )

      expect(event.to_wire["metadata"]["sdk"]).to eq("name" => "logtide-ruby", "version" => "9.9.9")
    end

    it "C04: emits only the allowed top-level keys when no trace context is set" do
      event = described_class.new(service: "s", level: "info", message: "m")

      expect(event.to_wire.keys).to contain_exactly("time", "service", "level", "message", "metadata")
    end

    it "C04: nests reserved keys under metadata and keeps trace ids at the top level" do
      event = described_class.new(
        service: "s", level: "error", message: "boom",
        metadata: { "plain" => 1 },
        tags: { "env" => "prod" },
        user: { "id" => "u1" },
        release: "1.2.3",
        environment: "production",
        server_name: "host-1",
        event_id: "a" * 32,
        trace_id: "b" * 32,
        span_id: "c" * 16,
        session_id: "11111111-1111-4111-8111-111111111111"
      )

      wire = event.to_wire

      expect(wire).to comply_with_wire_schema
      expect(wire.keys).to contain_exactly(
        "time", "service", "level", "message", "metadata",
        "trace_id", "span_id", "session_id"
      )
      meta = wire["metadata"]
      expect(meta["plain"]).to eq(1)
      expect(meta["tags"]).to eq("env" => "prod")
      expect(meta["user"]).to eq("id" => "u1")
      expect(meta["release"]).to eq("1.2.3")
      expect(meta["environment"]).to eq("production")
      expect(meta["server_name"]).to eq("host-1")
      expect(meta["event_id"]).to eq("a" * 32)
      expect(wire["trace_id"]).to eq("b" * 32)
      expect(wire["span_id"]).to eq("c" * 16)
      expect(wire["session_id"]).to eq("11111111-1111-4111-8111-111111111111")
    end

    it "C04: namespaces a user metadata key that collides with a reserved key" do
      event = described_class.new(
        service: "s", level: "error", message: "m",
        metadata: { "exception" => "i set this" },
        exception: { "type" => "E", "message" => "x", "language" => "ruby" }
      )

      meta = event.to_wire["metadata"]
      expect(meta["exception"]).to eq("type" => "E", "message" => "x", "language" => "ruby")
      expect(meta["user_data_exception"]).to eq("i set this")
    end

    it "C18: preserves the capture time rather than stamping the send time" do
      captured_at = Time.utc(2026, 6, 17, 10, 0, 0)
      event = described_class.new(service: "s", level: "info", message: "m", time: captured_at)

      expect(event.to_wire["time"]).to eq("2026-06-17T10:00:00.000Z")
    end

    context "C17: serialisation robustness" do
      it "replaces a non-serialisable value instead of raising" do
        event = described_class.new(
          service: "s", level: "info", message: "m",
          metadata: { "weird" => Object.new }
        )

        wire = event.to_wire
        expect { JSON.generate(wire) }.not_to raise_error
        expect(wire["metadata"]["weird"]).to be_a(String)
      end

      it "breaks circular references" do
        cycle = {}
        cycle["self"] = cycle
        event = described_class.new(
          service: "s", level: "info", message: "m",
          metadata: { "cycle" => cycle }
        )

        wire = event.to_wire
        expect { JSON.generate(wire) }.not_to raise_error
      end

      it "describes binary data rather than sending it" do
        blob = (+"\xC3\x28").force_encoding("ASCII-8BIT")
        event = described_class.new(
          service: "s", level: "info", message: "m",
          metadata: { "blob" => blob }
        )

        wire = event.to_wire
        expect { JSON.generate(wire) }.not_to raise_error
        expect(wire["metadata"]["blob"]).to be_a(String)
      end
    end
  end
end
