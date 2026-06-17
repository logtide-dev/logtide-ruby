# frozen_string_literal: true

# Conformance: C12 (buffer cap).
# Spec 002 section 5 - bounded buffer, drop-newest when full.
RSpec.describe Logtide::Transport::Buffer do
  it "accepts entries up to the cap and reports size" do
    buffer = described_class.new(max_size: 3)

    expect(buffer.push("a")).to be(true)
    expect(buffer.push("b")).to be(true)
    expect(buffer.size).to eq(2)
  end

  it "C12: drops the newest entry when full and reports the drop" do
    buffer = described_class.new(max_size: 2)
    buffer.push("a")
    buffer.push("b")

    expect(buffer.push("c")).to be(false)
    expect(buffer.size).to eq(2)
    expect(buffer.drain(10)).to eq(%w[a b])
  end

  it "drains up to a limit in FIFO order" do
    buffer = described_class.new(max_size: 10)
    %w[a b c d].each { |e| buffer.push(e) }

    expect(buffer.drain(2)).to eq(%w[a b])
    expect(buffer.drain(10)).to eq(%w[c d])
    expect(buffer).to be_empty
  end
end
