# frozen_string_literal: true

RSpec.describe Logtide::Tracing::Sampling do
  let(:low) { ("a" * 18) + ("0" * 14) }   # R = 0
  let(:high) { ("a" * 18) + ("f" * 14) }  # R = 2^56 - 1

  it "threshold is ceil((1 - rate) * 2^56)" do
    expect(described_class.threshold(0.5)).to eq(2**55)
    expect(described_class.threshold(0.25)).to eq((0.75 * (2**56)).ceil)
  end

  it "keeps everything at rate >= 1 and nothing at rate <= 0" do
    expect(described_class.keep?(low, 1.0)).to be(true)
    expect(described_class.keep?(low, 2)).to be(true)
    expect(described_class.keep?(high, 0)).to be(false)
    expect(described_class.keep?(high, -1)).to be(false)
  end

  it "decides by the last 14 hex digits of the trace id" do
    expect(described_class.keep?(low, 0.5)).to be(false)
    expect(described_class.keep?(high, 0.5)).to be(true)
    edge = ("a" * 18) + format("%014x", 2**55)
    expect(described_class.keep?(edge, 0.5)).to be(true)
    below = ("a" * 18) + format("%014x", (2**55) - 1)
    expect(described_class.keep?(below, 0.5)).to be(false)
  end

  it "only uses the low 56 bits, so the first digits do not matter" do
    expect(described_class.keep?(("0" * 18) + ("f" * 14), 0.5)).to be(true)
  end

  it "builds the ot=th tracestate with trailing zeros removed" do
    expect(described_class.tracestate(0.5)).to eq("ot=th:8")
    expect(described_class.tracestate(0.25)).to eq("ot=th:c")
    expect(described_class.tracestate(0.1)).to eq("ot=th:e6666666666666")
  end

  it "has no tracestate at the extremes" do
    expect(described_class.tracestate(1.0)).to be_nil
    expect(described_class.tracestate(0)).to be_nil
  end
end
