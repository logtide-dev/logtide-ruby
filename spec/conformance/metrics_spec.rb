# frozen_string_literal: true

# Spec 002 section 9 - SDKs must track logs_sent, logs_dropped, errors, retries,
# circuit_breaker_trips.
RSpec.describe Logtide::Metrics do
  it "starts every counter at zero" do
    expect(described_class.new.snapshot).to eq(
      logs_sent: 0, logs_dropped: 0, errors: 0, retries: 0, circuit_breaker_trips: 0
    )
  end

  it "increments counters by one or by an amount" do
    metrics = described_class.new
    metrics.increment(:logs_sent, 5)
    metrics.increment(:logs_sent)
    metrics.increment(:errors)

    expect(metrics.snapshot[:logs_sent]).to eq(6)
    expect(metrics.snapshot[:errors]).to eq(1)
  end

  it "resets all counters" do
    metrics = described_class.new
    metrics.increment(:retries)
    metrics.reset

    expect(metrics.snapshot[:retries]).to eq(0)
  end
end
