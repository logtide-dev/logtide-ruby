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
    def initialize(threshold:, reset_timeout:, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) })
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

    # True when this failure opened the breaker.
    def record_failure
      return false if disabled?

      @mutex.synchronize do
        was = @state
        @failures += 1
        open! if was == :half_open || (was == :closed && @failures >= @threshold)
        was != :open && @state == :open
      end
    end

    # The probe got an answer that says nothing about the server's health.
    def release
      @mutex.synchronize { @probe_in_flight = false }
    end

    # Seconds until an open breaker lets a request through.
    def retry_in
      @mutex.synchronize do
        refresh
        @state == :open ? [@reset_timeout - (@clock.call - @opened_at), 0].max : 0
      end
    end

    # Closed again, with a lock of its own: for a forked child.
    def reset
      @mutex = Mutex.new
      @state = :closed
      @failures = 0
      @opened_at = nil
      @probe_in_flight = false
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
