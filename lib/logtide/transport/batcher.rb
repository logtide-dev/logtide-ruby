# frozen_string_literal: true

require_relative "buffer"
require_relative "encoder"
require_relative "flushing"
require_relative "settlement"

module Logtide
  module Transport
    # Owns one buffer and its only dispatcher, so there is never more than one
    # request in flight. Capture appends and returns; a background thread, started
    # on the first entry (and again in a forked child), sends oldest first. A
    # failed batch is kept and retried, a refused one is split, and the circuit
    # breaker only decides when to send. flush and close never raise.
    class Batcher
      include Flushing
      include Settlement

      MAX_ENTRIES = 1000
      MAX_SPLITS = 64
      REFUSED_IN_A_ROW = 2
      SMALLEST_COUNTED = 10
      MAX_RETRY_AFTER = 300

      FORK_LOCK = Mutex.new

      Flush = Struct.new(:goal, :lost, :failures, :deadline)

      def self.build(config, sender:, metrics:, **extra)
        clock = extra[:clock]
        breaker = { threshold: config.circuit_breaker_threshold, reset_timeout: config.circuit_breaker_reset }
        breaker[:clock] = clock if clock
        new(
          sender: sender, metrics: metrics,
          circuit_breaker: CircuitBreaker.new(**breaker),
          retry_policy: RetryPolicy.new(base: config.retry_delay, max_backoff: config.max_backoff,
                                        max_retries: config.max_retries),
          batch_size: config.batch_size, max_buffer_size: config.max_buffer_size,
          max_buffer_bytes: config.max_buffer_bytes, max_batch_bytes: config.max_batch_bytes,
          flush_interval: config.flush_interval, flush_timeout: config.flush_timeout, **extra
        )
      end

      # `clock` and `worker: false` let tests drive the dispatcher with `send_due?`.
      def initialize(sender:, metrics:, circuit_breaker:, retry_policy:, batch_size: 100,
                     max_buffer_size: 20_000, max_buffer_bytes: 16 * 1024 * 1024,
                     max_batch_bytes: 5 * 1024 * 1024, flush_interval: 5, flush_timeout: 10,
                     clock: nil, worker: true, logger: nil)
        @sender = sender
        @metrics = metrics
        @circuit_breaker = circuit_breaker
        @retry_policy = retry_policy
        @batch_size = batch_size.clamp(1, MAX_ENTRIES)
        @limits = [max_buffer_size, max_buffer_bytes]
        @max_batch_bytes = max_batch_bytes
        @flush_interval = flush_interval
        @flush_timeout = flush_timeout
        @clock = clock || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
        @threaded = worker
        @logger = logger
        @closed = false
        @auth_warned = false
        start_over
      end

      # Never raises and never waits for the network.
      def enqueue(entry)
        after_fork
        return lose(1) if @stop

        data = encode(entry)
        return lose(1) unless data

        @mutex.synchronize { append(data) }
      rescue StandardError, SystemStackError => e
        log("entry dropped: #{e.class}")
        lose(1)
      end

      # Sends one batch if one is due. The worker thread does this on its own.
      def send_due?
        after_fork
        batch = @mutex.synchronize { pick }
        return false unless batch

        transmit(batch)
        true
      end

      private

      def start_over
        @pid = Process.pid
        @mutex = Mutex.new
        @work = ConditionVariable.new
        @progress = ConditionVariable.new
        @buffer = Buffer.new(max_size: @limits[0], max_bytes: @limits[1])
        @worker = nil
        @stop = @closed
        @forced = @overflowing = false
        @inflight = @removed = @lost = @failures = @consecutive = @refused_in_full = @owed = 0
        @resume_at = 0
        @origin = nil
        @warned_refused = false
        @next_flush = nil
      end

      # A forked child has no worker, and what is buffered belongs to the parent.
      def after_fork
        return if @pid == Process.pid

        FORK_LOCK.synchronize do
          next if @pid == Process.pid

          @circuit_breaker.reset
          @metrics.reset
          start_over
        end
      end

      def encode(entry)
        @sender.respond_to?(:encode) ? @sender.encode(entry) : Encoder.json(entry)
      end

      # Must hold the mutex.
      def append(data)
        return lose(1) if @stop

        @next_flush ||= now + @flush_interval
        overflow(@buffer.push(data))
        start_worker
        @work.signal if @buffer.size == 1 || @buffer.size >= @batch_size
      end

      def start_worker
        return unless @threaded && !@stop && !@worker&.alive?

        @worker = Thread.new { run }
        @worker.name = "logtide"
        # a forked child starts its own: tells Puma not to warn about this one
        @worker.thread_variable_set(:fork_safe, true)
      end

      def run
        loop do
          batch = @mutex.synchronize do
            @work.wait(@mutex, idle_time) until @stop || (found = pick)
            found
          end
          break unless batch

          transmit(batch)
        end
      end

      # The batch to send now, or nil. Must hold the mutex.
      def pick
        return nil if @buffer.empty?

        forced = @forced
        due_by_timer
        return nil unless forced || (now >= @resume_at && due?)

        allowed = @circuit_breaker.allow?
        return nil unless allowed || forced

        @forced = false
        take(unchecked: !allowed)
      end

      def due_by_timer
        return unless @next_flush && now >= @next_flush

        @owed = @buffer.size
        @next_flush = now + @flush_interval
      end

      def due?
        @buffer.retrying? || @owed.positive? || @buffer.size >= @batch_size
      end

      def take(unchecked:)
        overhead = @sender.respond_to?(:overhead) ? @sender.overhead : 16
        batch = @buffer.take(@batch_size, @max_batch_bytes - overhead)
        start_batch(batch.origin)
        batch.unchecked = unchecked
        @inflight = batch.size
        @inflight_from = @removed
        @owed = [@owed - batch.size, 0].max
        @next_flush = nil if @buffer.empty?
        batch
      end

      # How long until something can be due; nil while there is nothing to send.
      def idle_time
        return nil if @buffer.empty?

        at = due? ? now : @next_flush.to_f
        at = [at, @resume_at, now + @circuit_breaker.retry_in].max
        [at - now, 0.01].max
      end

      def overflow(count)
        if count.zero?
          @overflowing = false
          return
        end

        log("buffer full, dropping the oldest entries") unless @overflowing
        @overflowing = true
        drop(count)
      end

      # Must hold the mutex.
      def drop(count)
        @removed += count
        lose(count)
      end

      def lose(count)
        @lost += count
        @metrics.increment(:logs_dropped, count) if count.positive?
        nil
      rescue ThreadError # capture from a signal handler
        nil
      end

      def warn_auth_once(status)
        return unless [401, 403].include?(status)
        return if @auth_warned

        @auth_warned = true
        log("authentication failed (#{status}); check the api key")
      end

      def log(message)
        @logger&.call("[logtide] #{message}")
      end

      def now
        @clock.call
      end

      def monotonic
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
