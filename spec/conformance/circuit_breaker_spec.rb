# frozen_string_literal: true

# Conformance: C10 (breaker opens), C11 (breaker recovers).
# Spec 002 section 7 - closed -> open at threshold, open -> half-open after
# reset, half-open allows exactly one probe.
RSpec.describe Logtide::CircuitBreaker do
  subject(:breaker) { described_class.new(threshold: threshold, reset_timeout: 30, clock: -> { now.first }) }

  let(:threshold) { 3 }
  let(:now) { [Time.at(0)] } # single-element holder so the clock can be advanced

  def advance_to(seconds)
    now[0] = Time.at(seconds)
  end

  it "starts closed and allows requests" do
    expect(breaker.state).to eq(:closed)
    expect(breaker.allow?).to be(true)
  end

  it "C10: opens after the threshold of consecutive failures" do
    threshold.times { breaker.record_failure }

    expect(breaker.state).to eq(:open)
    expect(breaker.allow?).to be(false)
  end

  it "resets the failure count on a success while closed" do
    2.times { breaker.record_failure }
    breaker.record_success
    2.times { breaker.record_failure }

    expect(breaker.state).to eq(:closed)
  end

  it "C11: allows exactly one probe after the reset timeout, then closes on success" do
    threshold.times { breaker.record_failure }
    advance_to(31)

    expect(breaker.allow?).to be(true)  # the probe
    expect(breaker.allow?).to be(false) # no second probe in half-open

    breaker.record_success
    expect(breaker.state).to eq(:closed)
    expect(breaker.allow?).to be(true)
  end

  it "C11: reopens if the probe fails" do
    threshold.times { breaker.record_failure }
    advance_to(31)
    breaker.allow? # take the probe

    breaker.record_failure
    expect(breaker.state).to eq(:open)
    expect(breaker.allow?).to be(false)
  end

  context "when threshold is zero" do
    let(:threshold) { 0 }

    it "is disabled and always allows" do
      10.times { breaker.record_failure }

      expect(breaker.allow?).to be(true)
      expect(breaker.state).to eq(:closed)
    end
  end
end
