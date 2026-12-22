# frozen_string_literal: true

# Conformance: C12 (buffer cap).
# Spec 002 section 5 - bounded by count and bytes, the oldest dropped first.
RSpec.describe Logtide::Transport::Buffer do
  def buffer(max_size: 10, max_bytes: 1000)
    described_class.new(max_size: max_size, max_bytes: max_bytes)
  end

  it "accepts entries up to the cap and reports size" do
    subject = buffer(max_size: 3)

    expect(subject.push("a")).to eq(0)
    expect(subject.push("b")).to eq(0)
    expect(subject.size).to eq(2)
  end

  it "C12: drops the oldest entry when full and reports the drop" do
    subject = buffer(max_size: 2)
    subject.push("a")
    subject.push("b")

    expect(subject.push("c")).to eq(1)
    expect(subject.take(10, 1000).entries).to eq(%w[b c])
  end

  it "drops the oldest beyond the byte limit" do
    subject = buffer(max_bytes: 10)
    subject.push("aaaa")
    subject.push("bbbb")

    expect(subject.push("cccc")).to eq(1)
    expect(subject.take(10, 1000).entries).to eq(%w[bbbb cccc])
  end

  it "takes batches in order within the count and byte limits" do
    subject = buffer
    %w[a b c d].each { |e| subject.push(e) }

    expect(subject.take(2, 1000).entries).to eq(%w[a b])
    expect(subject.take(10, 1).entries).to eq(%w[c])
    expect(subject.take(10, 1000).entries).to eq(%w[d])
    expect(subject).to be_empty
  end
end
