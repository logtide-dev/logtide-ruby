# frozen_string_literal: true

module Logtide
  # Decides whether a delivery failure is retryable and how long to wait.
  # Retryable: network errors, 408, 429 and any 5xx; no other 4xx. The pause
  # doubles up to `max_backoff`, with up to 20 % taken off at random and never
  # less than the base.
  class RetryPolicy
    attr_reader :max_retries

    def initialize(base:, max_backoff:, max_retries:, rng: -> { rand })
      @base = base
      @max_backoff = max_backoff
      @max_retries = max_retries
      @rng = rng
    end

    def retryable_status?(status)
      status == 408 || status == 429 || status.between?(500, 599)
    end

    # Seconds to wait before the next attempt. A server-provided Retry-After wins.
    def delay_for(attempt, retry_after: nil)
      return retry_after if retry_after

      capped = [@base * (2**attempt), @max_backoff].min
      low = (capped * 0.8).clamp([@base, capped].min, capped)
      low + (@rng.call * (capped - low))
    end
  end
end
