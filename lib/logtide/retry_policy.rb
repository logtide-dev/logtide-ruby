# frozen_string_literal: true

module Logtide
  # Decides whether a delivery failure is retryable and how long to wait
  # (spec 002 section 6). Retryable: network errors and 408/429/5xx; never any
  # other 4xx. Backoff is exponential with full jitter, never below the base.
  class RetryPolicy
    RETRYABLE_STATUSES = [408, 429, 500, 502, 503, 504].freeze

    attr_reader :max_retries

    def initialize(base:, max_backoff:, max_retries:, rng: -> { rand })
      @base = base
      @max_backoff = max_backoff
      @max_retries = max_retries
      @rng = rng
    end

    def retryable_status?(status)
      RETRYABLE_STATUSES.include?(status)
    end

    # Seconds to wait before the next attempt. A server-provided Retry-After wins.
    def delay_for(attempt, retry_after: nil)
      return retry_after if retry_after

      capped = [@base * (2**attempt), @max_backoff].min
      low = [@base, capped].min
      low + (@rng.call * (capped - low))
    end
  end
end
