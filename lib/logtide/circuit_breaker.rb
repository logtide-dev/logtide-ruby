# frozen_string_literal: true

module Logtide
  # Circuit breaker around batch delivery (spec 002 section 7).
  #
  # closed   -> count consecutive failures; at threshold -> open
  # open      -> fail fast until reset_timeout has elapsed -> half-open
  # half-open -> allow exactly one probe; success -> closed, failure -> open
  #
  # A threshold of 0 disables the breaker entirely.
  class CircuitBreaker
    def initialize(threshold:, reset_timeout:, clock: -> { Time.now })
      @threshold = threshold
      @reset_timeout = reset_timeout
      @clock = clock
      @mutex = Mutex.new
      @state = :closed
      @failures = 0
      @opened_at = nil
      @probe_in_flight = false
    end

    def state
      @mutex.synchronize do
        refresh
        @state
      end
    end

    def allow?
      return true if disabled?

      @mutex.synchronize do
        refresh
        case @state
        when :closed then true
        when :half_open
          if @probe_in_flight
            false
          else
            @probe_in_flight = true
            true
          end
        else
          false
        end
      end
    end

    def record_success
      return if disabled?

      @mutex.synchronize do
        @state = :closed
        @failures = 0
        @opened_at = nil
        @probe_in_flight = false
      end
    end

    def record_failure
      return if disabled?

      @mutex.synchronize do
        if @state == :half_open
          open!
        else
          @failures += 1
          open! if @failures >= @threshold
        end
      end
    end

    private

    def disabled?
      @threshold.zero?
    end

    # Must be called holding the mutex.
    def refresh
      return unless @state == :open && @opened_at

      @state = :half_open if @clock.call - @opened_at >= @reset_timeout
    end

    def open!
      @state = :open
      @opened_at = @clock.call
      @probe_in_flight = false
    end
  end
end
