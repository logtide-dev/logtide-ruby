# frozen_string_literal: true

module Logtide
  module Transport
    class Batcher
      # What becomes of a batch once its request is over.
      module Settlement
        private

        def transmit(batch)
          response = attempt(batch)
          @mutex.synchronize do
            settle(batch, response)
            @inflight = 0
            @progress.broadcast
          end
        end

        def attempt(batch)
          @sender.deliver(batch.items)
        rescue StandardError => e
          log("request failed: #{e.message}")
          nil
        end

        def settle(batch, response)
          status = response&.status
          return delivered(batch) if status&.between?(200, 299)

          @metrics.increment(:errors)
          if status.nil? || @retry_policy.retryable_status?(status)
            failed(batch, response&.retry_after)
          elsif [400, 413].include?(status)
            refused(batch, status)
          else
            rejected(batch, status)
          end
        end

        def delivered(batch)
          @metrics.increment(:logs_sent, batch.size)
          batch.origin.accepted = true
          @refused_in_full = 0
          @warned_refused = false
          answered
          @removed += batch.size
        end

        def answered
          @circuit_breaker.record_success
          @consecutive = 0
          @resume_at = 0
        end

        def failed(batch, retry_after)
          @failures += 1
          @metrics.increment(:circuit_breaker_trips) if @circuit_breaker.record_failure
          pause(retry_after)
          batch.attempts += 1 unless batch.unchecked
          return give_up(batch) if batch.attempts > @retry_policy.max_retries || @stop

          @metrics.increment(:retries)
          overflow(@buffer.requeue(batch))
          @owed = @buffer.size
        end

        def pause(retry_after)
          @consecutive += 1
          retry_after = [retry_after, MAX_RETRY_AFTER].min if retry_after
          @resume_at = now + @retry_policy.delay_for([@consecutive - 1, 30].min, retry_after: retry_after)
        end

        def give_up(batch)
          log("delivery failed #{batch.attempts} times, dropping #{batch.size} entries")
          drop(batch.size)
        end

        # 400 or 413: send it again in halves, so that only the bad entries go.
        def refused(batch, status)
          answered
          batch.origin.refused = true
          return drop_unsplit(batch, status) if unsplittable?(batch)

          batch.origin.splits += 1
          halves = batch.items.each_slice((batch.size / 2.0).ceil)
          overflow(@buffer.requeue(*halves.map { |half| Buffer::Batch.new(half, 0, batch.origin, false) }))
        end

        def unsplittable?(batch)
          batch.size <= 1 || batch.origin.splits >= MAX_SPLITS || everything_refused? || @stop
        end

        # After two batches in a row refused in full, each is sent only once
        # until the server accepts one.
        def everything_refused?
          @refused_in_full >= REFUSED_IN_A_ROW
        end

        def drop_unsplit(batch, status)
          if !everything_refused?
            log("refused with #{status}, dropping #{batch.size} entries")
          elsif !@warned_refused
            @warned_refused = true
            log("warning: the server is refusing everything (#{status}), dropping whole batches until it accepts one")
          end
          drop(batch.size)
        end

        # A batch is over when the next one is taken.
        def start_batch(origin)
          return if origin.equal?(@origin)

          @refused_in_full += 1 if counts_as_refused?(@origin)
          @origin = origin
        end

        # Refused in full, and big enough to say something about the backlog.
        def counts_as_refused?(origin)
          return false unless origin && origin.entries_taken >= SMALLEST_COUNTED

          origin.refused && !origin.accepted
        end

        def rejected(batch, status)
          @circuit_breaker.release
          if [401, 403].include?(status)
            log("authentication failed (#{status}); check the api key") if @auth_notice.first?
          else
            log("non-retryable status #{status}, dropping #{batch.size} entries")
          end
          drop(batch.size)
        end
      end
    end
  end
end
