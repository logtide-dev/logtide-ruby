# frozen_string_literal: true

# Conformance: C02 (batch by size), C03 (batch by interval), C07 (retry on 5xx),
# C08 (no retry on 4xx), C10 (circuit breaker opens), C12 (buffer cap),
# C13 (flush on close). Spec 002 sections 5-8.
RSpec.describe Logtide::Transport::Batcher do
  let(:sender) { FakeSender.new }
  let(:metrics) { Logtide::Metrics.new }
  let(:logged) { [] }

  def build(sender: self.sender, batch_size: 100, max_buffer_size: 20_000,
            flush_interval: 5, max_retries: 3, circuit_breaker: nil)
    described_class.new(
      sender: sender,
      metrics: metrics,
      circuit_breaker: circuit_breaker || Logtide::CircuitBreaker.new(threshold: 0, reset_timeout: 30),
      retry_policy: Logtide::RetryPolicy.new(base: 0.01, max_backoff: 0.02, max_retries: max_retries, rng: -> { 1.0 }),
      batch_size: batch_size,
      max_buffer_size: max_buffer_size,
      flush_interval: flush_interval,
      flush_timeout: 2,
      logger: ->(message) { logged << message }
    )
  end

  def entry(num)
    { "n" => num, "service" => "s", "level" => "info", "message" => "m#{num}" }
  end

  def wait_until(timeout: 2)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    sleep(0.005) until yield || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    yield
  end

  it "C02: auto-flushes a full batch without an explicit flush, preserving order" do
    batcher = build(batch_size: 3)
    3.times { |i| batcher.enqueue(entry(i)) }

    expect(wait_until { sender.calls.size == 1 }).to be(true)
    expect(sender.calls.first.map { |e| e["n"] }).to eq([0, 1, 2])
    batcher.close
  end

  it "C03: flushes a single entry after the flush interval" do
    batcher = build(batch_size: 100, flush_interval: 0.05)
    batcher.enqueue(entry(0))

    expect(wait_until { sender.calls.size == 1 }).to be(true)
    batcher.close
  end

  it "C07: retries a 5xx until success" do
    sender.script(500, 500, 200)
    batcher = build(batch_size: 1)
    batcher.enqueue(entry(0))

    expect(wait_until { sender.calls.size == 3 }).to be(true)
    batcher.close

    expect(metrics.snapshot[:retries]).to eq(2)
    expect(metrics.snapshot[:logs_sent]).to eq(1)
  end

  it "C08: does not retry a 400 and counts one error" do
    sender.script(400)
    batcher = build(batch_size: 1)
    batcher.enqueue(entry(0))
    batcher.close

    expect(sender.calls.size).to eq(1)
    expect(metrics.snapshot[:errors]).to eq(1)
    expect(metrics.snapshot[:logs_sent]).to eq(0)
  end

  it "C08: warns only once across repeated 401s" do
    sender.script(401, 401)
    batcher = build(batch_size: 1)
    batcher.enqueue(entry(0))
    expect(wait_until { sender.calls.size == 1 }).to be(true)
    batcher.enqueue(entry(1))
    expect(wait_until { sender.calls.size == 2 }).to be(true)
    batcher.close

    expect(logged.count { |m| m.match?(/auth/i) }).to eq(1)
  end

  it "C10: opens the breaker after repeated failures and then sends nothing, keeping the entries" do
    breaker = Logtide::CircuitBreaker.new(threshold: 2, reset_timeout: 30)
    sender.script(:network, :network)
    batcher = build(batch_size: 1, max_retries: 0, circuit_breaker: breaker)

    batcher.enqueue(entry(0))
    expect(wait_until { sender.calls.size == 1 }).to be(true)
    batcher.enqueue(entry(1))
    expect(wait_until { sender.calls.size == 2 }).to be(true)

    batcher.enqueue(entry(2))
    sleep 0.1

    expect(sender.calls.size).to eq(2)
    expect(metrics.snapshot[:circuit_breaker_trips]).to eq(1)

    batcher.close # one attempt even with the breaker open
    expect(sender.calls.last.map { |e| e["n"] }).to eq([2])
  end

  it "C12: drops and counts overflow when the buffer is full" do
    gate = Queue.new
    blocking = BlockingSender.new(gate)
    batcher = build(sender: blocking, batch_size: 1, max_buffer_size: 3)

    batcher.enqueue(entry(0))
    expect(wait_until { blocking.calls.size == 1 }).to be(true) # worker now blocked delivering

    5.times { |i| batcher.enqueue(entry(100 + i)) } # 3 fit, the 2 oldest are dropped
    expect(wait_until { metrics.snapshot[:logs_dropped] == 2 }).to be(true)

    4.times { gate.push(:go) }
    batcher.close
    expect(metrics.snapshot[:logs_dropped]).to eq(2)
    expect(blocking.calls.flatten.map { |e| e["n"] }).to eq([0, 102, 103, 104])
  end

  it "C13: flushes on close, then drops captures after close" do
    batcher = build(batch_size: 100)
    batcher.enqueue(entry(0))
    batcher.close

    expect(sender.calls.flatten.size).to eq(1)
    before = sender.calls.size

    batcher.enqueue(entry(1)) # silent no-op
    batcher.close # second close is harmless
    expect(sender.calls.size).to eq(before)
  end

  it "flush returns true once the buffer has been delivered" do
    batcher = build(batch_size: 100)
    batcher.enqueue(entry(0))

    expect(batcher.flush).to be(true)
    expect(sender.calls.flatten.size).to eq(1)
    batcher.close
  end
end
