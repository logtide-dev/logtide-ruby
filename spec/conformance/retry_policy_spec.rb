# frozen_string_literal: true

# Conformance: C07 (retry on 5xx), C08 (no retry on 4xx), C09 (Retry-After).
# Spec 002 section 6 - retry only network/408/429/5xx; exponential backoff with
# full jitter; Retry-After overrides the computed delay.
RSpec.describe Logtide::RetryPolicy do
  subject(:policy) { described_class.new(base: 1, max_backoff: 60, max_retries: 3, rng: -> { 1.0 }) }

  describe "#retryable_status?" do
    [408, 429, 500, 502, 503, 504].each do |status|
      it "retries #{status}" do
        expect(policy.retryable_status?(status)).to be(true)
      end
    end

    [400, 401, 403, 404, 413, 200].each do |status|
      it "does not retry #{status}" do
        expect(policy.retryable_status?(status)).to be(false)
      end
    end
  end

  describe "#delay_for" do
    it "C07: grows exponentially up to the cap" do
      expect(policy.delay_for(0)).to eq(1)
      expect(policy.delay_for(1)).to eq(2)
      expect(policy.delay_for(2)).to eq(4)
      expect(policy.delay_for(10)).to eq(60)
    end

    it "C07: never returns less than the base delay even with full jitter" do
      jittered = described_class.new(base: 1, max_backoff: 60, max_retries: 3, rng: -> { 0.0 })

      expect(jittered.delay_for(0)).to be >= 1
      expect(jittered.delay_for(3)).to be >= 1
    end

    it "C09: honours Retry-After over the computed backoff" do
      expect(policy.delay_for(0, retry_after: 2)).to eq(2)
    end
  end
end
