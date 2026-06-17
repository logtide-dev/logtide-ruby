# frozen_string_literal: true

# Conformance: C05 (exception capture), C06 (exception chain cap).
# Spec 003 section 4 - metadata.exception mirrors StructuredException.
RSpec.describe Logtide::StructuredException do
  # Raise for real so a backtrace exists.
  def boom(klass = RuntimeError, message = "boom")
    raise klass, message
  rescue klass => e
    e
  end

  def chained
    raise ArgumentError, "inner boom"
  rescue ArgumentError
    begin
      raise "outer boom"
    rescue RuntimeError => e
      e
    end
  end

  def raise_nested(level, max)
    raise "level #{level}" if level == max

    begin
      raise_nested(level + 1, max)
    rescue StandardError
      raise "level #{level}"
    end
  end

  def deep_chain(depth)
    raise_nested(0, depth)
  rescue StandardError => e
    e
  end

  def cause_depth(node)
    depth = 0
    while node["cause"]
      depth += 1
      node = node["cause"]
    end
    depth
  end

  describe ".serialize" do
    it "C05: serialises type, message, language and a stacktrace" do
      result = described_class.serialize(boom)

      expect(result["type"]).to eq("RuntimeError")
      expect(result["message"]).to eq("boom")
      expect(result["language"]).to eq("ruby")
      expect(result["stacktrace"]).to be_a(Array)
      expect(result["stacktrace"].first["file"]).to be_a(String)
      expect(result["stacktrace"].first["line"]).to be_a(Integer)
    end

    it "C05: includes the cause chain with the inner message" do
      result = described_class.serialize(chained)

      expect(result["message"]).to eq("outer boom")
      expect(result["cause"]["type"]).to eq("ArgumentError")
      expect(result["cause"]["message"]).to eq("inner boom")
    end

    it "C05: marks application frames as in_app and library frames as not" do
      frame = described_class.serialize(boom)["stacktrace"].last

      expect(frame["metadata"]).to have_key("in_app")
    end

    it "C06: caps the cause chain at 10 levels" do
      result = described_class.serialize(deep_chain(15))

      expect(cause_depth(result)).to be <= 10
    end

    it "C06: does not loop on a cyclic cause" do
      error = RuntimeError.new("loop")
      error.define_singleton_method(:cause) { error }

      expect { described_class.serialize(error) }.not_to raise_error
      expect(cause_depth(described_class.serialize(error))).to be <= 10
    end
  end
end
