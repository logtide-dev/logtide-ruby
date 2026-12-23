# frozen_string_literal: true

module Logtide
  module Transport
    class Batcher
      # flush and close.
      module Flushing
        # Sends what is buffered now, trying at least once even with the breaker
        # open or during a pause. True when all of it was accepted.
        def flush(timeout = @flush_timeout)
          await(begin_flush(timeout))
        end

        # The two halves of flush, so that two buffers can share one deadline.
        def begin_flush(timeout = @flush_timeout)
          after_fork
          @mutex.synchronize do
            goal = @removed + @buffer.size + @inflight
            unless @buffer.empty?
              @forced = true
              @owed = @buffer.size
              start_worker
              @work.signal
            end
            Flush.new(goal, @lost, @failures, monotonic + timeout)
          end
        end

        def await(flush)
          @mutex.synchronize do
            loop do
              return @lost == flush.lost if reached?(flush.goal)
              return false if hopeless?(flush)

              remaining = flush.deadline - monotonic
              return false if remaining <= 0

              @progress.wait(@mutex, remaining)
            end
          end
        end

        def close(timeout = @flush_timeout)
          return if @closed

          flush = begin_flush(timeout)
          await(flush)
          shutdown(flush.deadline)
        end

        # Stops the worker; what is still buffered is dropped and counted.
        def shutdown(deadline)
          after_fork
          @mutex.synchronize do
            @stop = true
            @work.broadcast
          end
          @worker&.join([deadline - monotonic, 0.05].max) unless @worker == Thread.current
          @mutex.synchronize { drop(@buffer.clear) }
          @closed = true
        end

        private

        # Everything buffered when flush was called has left, the request that was
        # under way included (entries dropped for room do not stand in for it).
        def reached?(goal)
          @removed >= goal && (@inflight.zero? || @inflight_from >= goal)
        end

        # A flush stops early once it has tried and the next try cannot fit.
        def hopeless?(flush)
          @failures > flush.failures && !@forced && @inflight.zero? &&
            (@circuit_breaker.state == :open || @resume_at - now > flush.deadline - monotonic)
        end
      end
    end
  end
end
