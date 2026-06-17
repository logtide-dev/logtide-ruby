# frozen_string_literal: true

module Logtide
  # Thread-safe self-metrics counters (spec 002 section 9).
  class Metrics
    COUNTERS = %i[logs_sent logs_dropped errors retries circuit_breaker_trips].freeze

    def initialize
      @mutex = Mutex.new
      @counters = COUNTERS.to_h { |name| [name, 0] }
    end

    def increment(name, amount = 1)
      @mutex.synchronize { @counters[name] += amount }
    end

    def snapshot
      @mutex.synchronize { @counters.dup }
    end

    def reset
      @mutex.synchronize { COUNTERS.each { |name| @counters[name] = 0 } }
    end
  end
end
