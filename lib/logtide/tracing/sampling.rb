# frozen_string_literal: true

module Logtide
  module Tracing
    # Trace-id based sampling. A root span is kept when the last 14 hex digits of
    # its trace id, read as a 56 bit integer, are at or above the threshold
    # T = ceil((1 - rate) * 2^56). The same rule on every service keeps or drops
    # whole traces, and the threshold travels in the tracestate (`ot=th:`) so the
    # backend can scale counts.
    module Sampling
      RANDOM_BITS = 56
      RANGE = 2**RANDOM_BITS

      module_function

      def threshold(rate)
        value = ((1 - Rational(rate)) * RANGE).ceil
        value.clamp(0, RANGE - 1)
      end

      def keep?(trace_id, rate)
        return true if rate >= 1
        return false if rate <= 0

        trace_id.to_s[-14..].to_i(16) >= threshold(rate)
      end

      # `ot=th:<T as 14 hex digits, trailing zeros removed>` for 0 < rate < 1.
      def tracestate(rate)
        return nil if rate >= 1 || rate <= 0

        "ot=th:#{format("%014x", threshold(rate)).sub(/0+\z/, "")}"
      end
    end
  end
end
