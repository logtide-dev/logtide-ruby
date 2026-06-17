# frozen_string_literal: true

require_relative "buffer"

module Logtide
  module Transport
    # Owns the buffer and the background dispatcher (spec 002 sections 5-8).
    # Capture appends to a bounded buffer and returns immediately; a worker
    # thread flushes on batch size or interval, applying the retry policy and
    # circuit breaker. flush/close are best-effort and never raise.
    class Batcher
      def initialize(sender:, metrics:, circuit_breaker:, retry_policy:,
                     batch_size: 100, max_buffer_size: 10_000,
                     flush_interval: 5, flush_timeout: 10,
                     sleeper: ->(seconds) { sleep(seconds) }, logger: nil)
        @sender = sender
        @metrics = metrics
        @circuit_breaker = circuit_breaker
        @retry_policy = retry_policy
        @batch_size = batch_size
        @flush_interval = flush_interval
        @flush_timeout = flush_timeout
        @sleeper = sleeper
        @logger = logger

        @buffer = Buffer.new(max_size: max_buffer_size)
        @mutex = Mutex.new
        @work = ConditionVariable.new
        @flushed = ConditionVariable.new
        @stop = false
        @closed = false
        @delivering = false
        @auth_warned = false
        @worker = Thread.new { run }
      end

      def enqueue(entry)
        return if stopped?

        if @buffer.push(entry)
          signal_worker if @buffer.size >= @batch_size
        else
          @metrics.increment(:logs_dropped)
          log("buffer full, dropping entry")
        end
      end

      def flush(timeout = @flush_timeout)
        deadline = monotonic + timeout
        @mutex.synchronize do
          @work.signal
          until drained?
            remaining = deadline - monotonic
            break if remaining <= 0

            @flushed.wait(@mutex, remaining)
          end
          drained?
        end
      end

      def close(timeout = @flush_timeout)
        return if @closed

        flush(timeout)
        @mutex.synchronize do
          @stop = true
          @work.broadcast
        end
        @worker.join(timeout)
        @closed = true
      end

      private

      def stopped?
        @mutex.synchronize { @stop }
      end

      def signal_worker
        @mutex.synchronize { @work.signal }
      end

      # Must hold the mutex.
      def drained?
        @buffer.empty? && !@delivering
      end

      def run
        loop do
          batch = wait_for_batch
          break if batch.nil?

          deliver(batch)
          finish_delivery
        end
      end

      def wait_for_batch
        @mutex.synchronize do
          loop do
            unless @buffer.empty?
              @delivering = true
              return @buffer.drain(@batch_size)
            end

            @flushed.broadcast
            return nil if @stop

            @work.wait(@mutex, @flush_interval)
          end
        end
      end

      def finish_delivery
        @mutex.synchronize do
          @delivering = false
          @flushed.broadcast
        end
      end

      def deliver(batch)
        return drop_open_circuit(batch) unless @circuit_breaker.allow?

        attempt = 0
        loop do
          response = attempt_delivery(batch)
          return on_success(batch) if response && success?(response.status)
          return handle_oversized(batch) if response&.status == 413
          return on_non_retryable(batch, response.status) if non_retryable?(response)
          return on_exhausted(batch, attempt) unless attempt < @retry_policy.max_retries

          @metrics.increment(:retries)
          @sleeper.call(@retry_policy.delay_for(attempt, retry_after: response&.retry_after))
          attempt += 1
        end
      end

      def attempt_delivery(batch)
        @sender.deliver(batch)
      rescue NetworkError => e
        log("network error: #{e.message}")
        nil
      end

      def on_success(batch)
        @metrics.increment(:logs_sent, batch.size)
        @circuit_breaker.record_success
      end

      def on_non_retryable(batch, status)
        warn_auth_once(status)
        @metrics.increment(:errors)
        log("non-retryable status #{status}, dropping #{batch.size} entries")
      end

      def on_exhausted(batch, attempt)
        @metrics.increment(:errors)
        @circuit_breaker.record_failure
        log("delivery failed after #{attempt + 1} attempts, dropping #{batch.size} entries")
      end

      def drop_open_circuit(batch)
        @metrics.increment(:logs_dropped, batch.size)
        @metrics.increment(:circuit_breaker_trips)
        log("circuit open, dropping #{batch.size} entries")
      end

      # On 413 the server rejected an oversized batch: split in half and retry
      # each half once (spec 002 section 10).
      def handle_oversized(batch)
        return @metrics.increment(:errors) if batch.size <= 1

        batch.each_slice((batch.size / 2.0).ceil) do |half|
          response = attempt_delivery(half)
          if response && success?(response.status)
            @metrics.increment(:logs_sent, half.size)
          else
            @metrics.increment(:errors)
          end
        end
      end

      def warn_auth_once(status)
        return unless [401, 403].include?(status)
        return if @auth_warned

        @auth_warned = true
        log("authentication failed (#{status}); check the api key")
      end

      def success?(status)
        status.between?(200, 299)
      end

      def non_retryable?(response)
        response && !@retry_policy.retryable_status?(response.status)
      end

      def log(message)
        @logger&.call("[logtide] #{message}")
      end

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
