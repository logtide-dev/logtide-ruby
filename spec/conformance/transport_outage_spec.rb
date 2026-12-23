# frozen_string_literal: true

require "json"
require "stringio"

# The transport through outages and refusals, against a server that can be taken
# away, made silent and brought back.
RSpec.describe "transport through outages" do
  let(:server) { FlakyServer.new }
  let(:clients) { [] }

  after do
    clients.each { |c| c.close(0.2) }
    server.stop
  end

  def client(**options)
    config = Logtide::Configuration.new(
      api_url: server.url, api_key: "lp_k", service: "s", flush_interval: 0.05, retry_delay: 0.02,
      max_backoff: 0.05, circuit_breaker_reset: 0.1, request_timeout: 1, flush_timeout: 5, **options
    )
    Logtide::Client.new(config).tap { |c| clients << c }
  end

  def log(client, number, extra = {})
    client.capture_log("info", "m#{number}", extra)
  end

  def numbers
    server.received.map { |e| e["message"].delete_prefix("m").to_i }
  end

  def wait_until(timeout = 5)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + timeout
    sleep 0.01 until yield || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    expect(yield).to be_truthy
  end

  def dropped(client)
    client.metrics[:logs_dropped]
  end

  it "T01: keeps everything while the server is down and sends it in order" do
    server.down
    sdk = client(batch_size: 5000)
    3500.times { |i| log(sdk, i) }
    sleep 0.3
    server.up
    wait_until { server.received.size >= 3500 }

    expect(numbers).to eq((0...3500).to_a)
    expect(server.sizes.max).to be <= 1000
    expect(server.most_at_once).to eq(1)
    expect(dropped(sdk)).to eq(0)
  end

  it "T02: keeps every body within max_batch_bytes" do
    sdk = client(max_batch_bytes: 50_000)
    200.times { |i| log(sdk, i, { "blob" => "x" * 2000 }) }
    sdk.flush

    expect(server.received.size).to eq(200)
    expect(server.bytes.max).to be <= 50_000
  end

  it "delivers batches over 1 MiB to a server that does not read compressed logs" do
    sdk = client(flush_interval: 60)
    150.times { |i| log(sdk, i, { "blob" => "x" * 60_000 }) }
    sdk.flush

    expect(numbers).to eq((0...150).to_a)
    expect(server.bytes.max).to be_between(1024 * 1024, 5 * 1024 * 1024)
    expect(server.attempts).to be > 1
    expect(dropped(sdk)).to eq(0)
  end

  it "sends an entry bigger than max_batch_bytes alone" do
    sdk = client(max_batch_bytes: 2000)
    log(sdk, 1)
    log(sdk, 2, { "blob" => "x" * 5000 })
    log(sdk, 3)
    sdk.flush

    expect(numbers).to eq([1, 2, 3])
    expect(server.sizes).to eq([1, 1, 1])
  end

  it "trims the metadata of an entry over 100 KiB instead of dropping it" do
    sdk = client
    log(sdk, 1, { "blob" => "x" * 300_000, "small" => "kept" })
    sdk.flush

    metadata = server.received.first["metadata"]
    expect(metadata).to include("_truncated" => true, "small" => "kept")
    expect(server.bytes.first).to be < 110_000
  end

  it "T03: drops nothing when the breaker opens" do
    server.mode = 503
    sdk = client(circuit_breaker_threshold: 2)
    150.times { |i| log(sdk, i) }
    wait_until { sdk.metrics[:circuit_breaker_trips] >= 1 }
    server.mode = :ok
    wait_until { server.received.size == 150 }

    expect(dropped(sdk)).to eq(0)
  end

  it "T04: drops the oldest beyond max_buffer_size and counts them" do
    server.down
    sdk = client(max_buffer_size: 100, batch_size: 1000, flush_interval: 60)
    250.times { |i| log(sdk, i) }

    expect(dropped(sdk)).to eq(150)
    server.up
    sdk.flush
    expect(numbers).to eq((150...250).to_a)
  end

  it "T04: drops the oldest beyond max_buffer_bytes, waiting retries included" do
    server.mode = 503
    sdk = client(max_buffer_bytes: 20_000)
    100.times { |i| log(sdk, i) }
    wait_until { sdk.metrics[:retries] >= 1 }
    100.times { |i| log(sdk, i + 100) }
    server.mode = :ok
    sdk.flush

    expect(numbers).to eq(numbers.sort)
    expect(numbers.last).to eq(199)
    expect(numbers.first).to be > 100
    expect(dropped(sdk)).to eq(200 - numbers.size)
  end

  [400, 413].each do |status|
    it "T05: drops only the entry refused with #{status}, in fewer than 30 requests" do
      server.refuse = ->(entries) { status if entries.any? { |e| e["message"] == "m700" } }
      sdk = client(batch_size: 1000, flush_interval: 60)
      1000.times { |i| log(sdk, i) }
      wait_until { server.received.size == 999 }

      expect(numbers).to eq((0...1000).to_a - [700])
      expect(server.attempts).to be < 30
      expect(dropped(sdk)).to eq(1)
    end
  end

  it "T06: gives up within bounds when everything is refused" do
    server.mode = 400
    sdk = client(batch_size: 1000, flush_interval: 60)
    1000.times { |i| log(sdk, i) }
    wait_until { dropped(sdk) == 1000 }

    expect(server.attempts).to be < 150
    expect(sdk.metrics[:circuit_breaker_trips]).to eq(0)
  end

  # two batches are split to the end of their 64 splits (129 requests each), the
  # others are sent once
  it "T06: at the default batch size a backlog refused in full costs one request a batch after two" do
    server.mode = 400
    sdk = client(flush_interval: 60)
    1000.times { |i| log(sdk, i) }
    wait_until(10) { dropped(sdk) == 1000 }
    expect(server.attempts).to eq((2 * 129) + 8)
    expect(server.attempts).to be < 300

    1000.times { |i| log(sdk, i) }
    wait_until(10) { dropped(sdk) == 2000 }
    expect(server.attempts).to eq((2 * 129) + 18)
  end

  it "still drops only the bad entry once the server accepts again" do
    server.mode = 400
    sdk = client(flush_interval: 60)
    500.times { |i| log(sdk, i) }
    wait_until { dropped(sdk) == 500 }

    server.mode = :ok
    server.refuse = ->(entries) { 400 if entries.any? { |e| e["message"] == "m730" } }
    (500...1000).each { |i| log(sdk, i) }
    sdk.flush

    expect(numbers).to eq((500...1000).to_a - [730])
  end

  [401, 403, 404].each do |status|
    it "T07: drops a batch answered #{status} after one request" do
      server.mode = status
      sdk = client
      10.times { |i| log(sdk, i) }
      sdk.flush

      expect(server.attempts).to eq(1)
      expect(dropped(sdk)).to eq(10)
      expect(sdk.metrics[:errors]).to eq(1)
    end
  end

  it "T09: sends the same batch again after a 503, and any other 5xx" do
    server.mode = 599
    sdk = client
    3.times { |i| log(sdk, i) }
    wait_until { server.attempts >= 2 }
    server.mode = :ok
    wait_until { server.received.size == 3 }

    expect(server.sizes.uniq).to eq([3])
    expect(sdk.metrics[:retries]).to be >= 1
  end

  it "T10: gives up on a silent server at the timeout and delivers later" do
    server.mode = :silent
    sdk = client(request_timeout: 0.2, max_buffer_size: 50)
    3.times { |i| log(sdk, i) }
    wait_until { sdk.metrics[:errors] >= 1 }
    server.mode = :ok
    wait_until { server.received.size == 3 }

    expect(numbers).to eq([0, 1, 2])
  end

  it "T10: limits the whole request, not each read" do
    server.mode = :trickle
    sdk = client(request_timeout: 0.3, max_retries: 0)
    log(sdk, 1)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    sdk.flush(5)

    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 1.5
    expect(dropped(sdk)).to eq(1)
  end

  it "T11: delivers a batch with cycles and unserialisable values, and never raises" do
    sdk = client
    cycle = {}
    cycle["self"] = cycle
    deep = (1..20_000).reduce([]) { |inner, _| [inner] }
    broken = Object.new
    def broken.to_s = raise("no")

    log(sdk, 1, cycle)
    log(sdk, 2, { "nan" => Float::NAN, "inf" => Float::INFINITY, "bin" => "\xFF".b, "obj" => broken })
    expect { sdk.capture_log("info", "bad \xFF message", { "k\xFF" => 1 }) }.not_to raise_error
    expect { log(sdk, 4, { "deep" => deep }) }.not_to raise_error
    expect { sdk.capture_log("info", broken) }.not_to raise_error
    log(sdk, 6)
    expect(sdk.flush).to be(true)

    messages = server.received.map { |e| e["message"] }
    expect(messages).to include("m1", "m2", "m6")
    expect(messages.size + dropped(sdk)).to eq(6)
  end

  it "does not raise out of capture when before_send does, and counts the entry" do
    sdk = client(before_send: ->(_event, _hint) { raise "hook" })

    expect { log(sdk, 1) }.not_to raise_error
    expect(dropped(sdk)).to eq(1)
  end

  it "survives a before_send result that cannot be serialised" do
    sdk = client(before_send: ->(event, _) { event["message"] == "m1" ? event.merge("x" => Float::NAN) : event })
    log(sdk, 1)
    log(sdk, 2)
    sdk.flush

    expect(numbers).to include(2)
  end

  it "T12: flush and close return within the timeout while the server is down" do
    server.down
    sdk = client(retry_delay: 1, max_backoff: 10, circuit_breaker_reset: 10)
    10.times { |i| log(sdk, i) }
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    expect(sdk.flush(0.5)).to be(false)
    sdk.close(0.5)

    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 2
    expect(dropped(sdk)).to eq(10)
  end

  it "T13: close delivers everything with the server back and the breaker still open" do
    server.mode = 503
    sdk = client(circuit_breaker_threshold: 1, circuit_breaker_reset: 60, retry_delay: 30, max_backoff: 60)
    250.times { |i| log(sdk, i) }
    wait_until { sdk.metrics[:circuit_breaker_trips] >= 1 }
    server.mode = :ok
    sdk.close

    expect(numbers).to eq((0...250).to_a)
  end

  it "T15: spans follow the same rules" do
    server.down
    sdk = client(batch_size: 5000)
    1500.times { |i| sdk.start_span("s#{i}").finish }
    sleep 0.2
    server.up
    wait_until { sdk.span_metrics[:logs_sent] == 1500 }

    expect(server.sizes.max).to be <= 1000
    expect(server.received.map { |s| s["name"] }).to eq((0...1500).map { |i| "s#{i}" })
    expect(sdk.span_metrics).to include(logs_sent: 1500, logs_dropped: 0)
  end

  it "T15: a refused or unauthorised span batch" do
    server.refuse = ->(spans) { 400 if spans.any? { |s| s["name"] == "bad" } }
    sdk = client(flush_interval: 60)
    %w[a bad b].each { |name| sdk.start_span(name).finish }
    sdk.flush
    server.mode = 401
    sdk.start_span("c").finish
    sdk.flush

    expect(server.received.map { |s| s["name"] }).to eq(%w[a b])
    expect(sdk.span_metrics[:logs_dropped]).to eq(2)
  end

  it "T16: capture after close sends nothing and is counted" do
    sdk = client
    sdk.close
    log(sdk, 1)
    sdk.start_span("late").finish

    expect(server.attempts).to eq(0)
    expect(dropped(sdk)).to eq(1)
    expect(sdk.span_metrics[:logs_dropped]).to eq(1)
  end

  it "T18: flush returns only after the request under way and what is queued behind it" do
    server.refuse = lambda do |_entries|
      sleep 0.3
      nil
    end
    sdk = client(batch_size: 5, flush_interval: 60)
    5.times { |i| log(sdk, i) }
    wait_until { server.attempts == 1 }
    10.times { |i| log(sdk, i + 5) }

    expect(sdk.flush).to be(true)
    expect(numbers).to eq((0...15).to_a)
  end

  it "T18: entries dropped for room do not end a flush while a request is under way" do
    server.refuse = lambda do |_entries|
      sleep 0.4
      nil
    end
    sdk = client(batch_size: 5, max_buffer_size: 5, flush_interval: 60)
    5.times { |i| log(sdk, i) }
    wait_until { server.attempts == 1 }
    5.times { |i| log(sdk, i + 5) }
    flushing = Thread.new { sdk.flush }
    sleep 0.05
    5.times { |i| log(sdk, i + 10) }
    flushing.join

    expect(numbers.first(5)).to eq((0...5).to_a)
  end

  it "marks its thread as safe to fork, for Puma" do
    sdk = client
    log(sdk, 1)

    senders = Thread.list.select { |thread| thread.name == "logtide" }

    expect(senders).not_to be_empty
    expect(senders).to all(satisfy { |thread| thread.thread_variable_get(:fork_safe) })
  end

  it "keeps capturing threads unblocked while a request hangs" do
    server.mode = :silent
    sdk = client(request_timeout: 2, batch_size: 1)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    4.times.map { |t| Thread.new { 200.times { |i| log(sdk, (t * 200) + i) } } }.each(&:join)

    expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be < 1
  end

  describe "forks", skip: (Process.respond_to?(:fork) ? false : "no fork here") do
    def in_child
      pid = fork do
        yield
      ensure
        exit!(0)
      end
      Process.wait(pid)
    end

    it "a child sends its own entries, never the parent's" do
      sdk = client(flush_interval: 60)
      log(sdk, 1)

      in_child do
        log(sdk, 2)
        sdk.close
      end
      expect(numbers).to eq([2])

      sdk.flush
      expect(numbers).to contain_exactly(1, 2)
    end

    it "a child that captured nothing sends nothing when it closes" do
      sdk = client(flush_interval: 60)
      log(sdk, 1)

      in_child { sdk.close }

      expect(server.attempts).to eq(0)
      sdk.flush
      expect(numbers).to eq([1])
    end

    it "a child forked during an outage starts with a clean breaker" do
      server.mode = 503
      sdk = client(circuit_breaker_threshold: 1, circuit_breaker_reset: 60)
      log(sdk, 1)
      wait_until { sdk.metrics[:circuit_breaker_trips] >= 1 }
      server.mode = :ok

      in_child do
        log(sdk, 2)
        sleep 0.5
      end

      expect(numbers).to include(2)
    end
  end

  describe "process exit" do
    # the script times its own end, without the time Ruby takes to start
    def run_script(body)
      lib = File.expand_path("../../lib", __dir__)
      script = <<~RUBY
        require "logtide"
        at_exit { $stdout.puts(Process.clock_gettime(Process::CLOCK_MONOTONIC) - $ended) }
        Logtide.init(api_url: ARGV[0], api_key: "lp_k", service: "x", flush_interval: 60, flush_timeout: 3)
        #{body}
        $ended = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      RUBY
      output = IO.popen([RbConfig.ruby, "-I", lib, "-e", script, server.url], &:read)
      [Process.last_status.success?, output.to_f]
    end

    it "sends what is left when a short script ends" do
      ok, = run_script('Logtide.info("m1"); Logtide.start_span("job").finish')

      expect(ok).to be(true)
      expect(server.received.size).to eq(2)
    end

    it "does not hold a script for long when the server is down" do
      server.down
      ok, took = run_script('Logtide.info("m1"); Logtide.start_span("job").finish')

      expect(ok).to be(true)
      expect(took).to be < 4
    end
  end

  # rubocop:disable-next RSpec/MultipleMemoizedHelpers
  describe "with a virtual clock" do
    let(:time) { [0.0] }
    let(:clock) { -> { time.first } }
    let(:sender) do
      Class.new do
        attr_accessor :outcome
        attr_reader :sent, :attempts

        def initialize(clock)
          @clock = clock
          @sent = []
          @attempts = []
          @outcome = -> { 200 }
        end

        def deliver(batch)
          @attempts << @clock.call
          status, retry_after = @outcome.call
          raise Logtide::Transport::NetworkError, "down" if status == :down

          @sent.concat(batch) if status == 200
          Logtide::Transport::Response.new(status: status, retry_after: retry_after)
        end
      end.new(clock)
    end
    let(:metrics) { Logtide::Metrics.new }
    let(:logged) { [] }
    let(:batcher) do
      config = Logtide::Configuration.new(api_url: "http://x", api_key: "k", service: "s")
      Logtide::Transport::Batcher.build(config, sender: sender, metrics: metrics, clock: clock, worker: false,
                                                logger: ->(message) { logged << message })
    end

    # advances the clock in steps of 100 ms, doing whatever is due
    def run(seconds, per_second: 0)
      (seconds * 10).round.times do
        (per_second / 10).times { |i| batcher.enqueue({ "message" => "m#{time.first}-#{i}" }) }
        nil while batcher.send_due?
        time[0] += 0.1
      end
    end

    it "T08: waits out Retry-After" do
      sender.outcome = -> { [429, 40] }
      batcher.enqueue({ "message" => "m" })
      run(5.3)
      expect(sender.attempts.size).to eq(1)

      sender.outcome = -> { 200 }
      run(39)
      expect(sender.attempts.size).to eq(1)
      run(2)
      expect(sender.attempts.size).to eq(2)
      expect(sender.attempts.last - sender.attempts.first).to be >= 40
    end

    it "never waits more than five minutes for Retry-After" do
      sender.outcome = -> { [503, 100_000] }
      batcher.enqueue({ "message" => "m" })
      run(5.1)
      run(302)

      expect(sender.attempts.size).to eq(2)
    end

    [20, 60].each do |outage|
      it "T14: loses nothing in an outage of #{outage} s at 100 logs a second" do
        run(5, per_second: 100)
        sender.outcome = -> { :down }
        run(outage, per_second: 100)
        sender.outcome = -> { 200 }
        run(20, per_second: 100)
        run(10)

        expect(sender.sent.size).to eq((5 + outage + 20) * 100)
        expect(metrics.snapshot[:logs_dropped]).to eq(0)
      end
    end

    it "T06: warns once while everything is refused, and splits again after an accept" do
      sender.outcome = -> { 400 }
      1000.times { |i| batcher.enqueue({ "message" => "m#{i}" }) }
      run(10)
      expect(logged.grep(/refusing everything/).size).to eq(1)

      sender.outcome = -> { 200 }
      batcher.enqueue({ "message" => "fine" })
      run(10)
      attempts = sender.attempts.size
      sender.outcome = -> { 400 }
      4.times { |i| batcher.enqueue({ "message" => "n#{i}" }) }
      run(10)

      expect(sender.attempts.size - attempts).to eq(7)
    end

    # requests for one refused batch of `size` entries
    def refused(size)
      before = sender.attempts.size
      size.times { |i| batcher.enqueue({ "message" => "r#{i}" }) }
      run(6)
      sender.attempts.size - before
    end

    it "T06: two refused batches of 9 do not stop the splitting" do
      sender.outcome = -> { 400 }

      expect([refused(9), refused(9), refused(9)]).to eq([17, 17, 17])
    end

    it "T06: two refused batches of 10 do, until a batch of any size is accepted" do
      sender.outcome = -> { 400 }
      expect([refused(10), refused(9), refused(10), refused(10)]).to eq([19, 17, 19, 1])

      sender.outcome = -> { 200 }
      expect(refused(1)).to eq(1)

      sender.outcome = -> { 400 }
      expect(refused(10)).to eq(19)
    end

    it "drops a batch after max_retries + 1 attempts and counts the next one afresh" do
      sender.outcome = -> { :down }
      batcher.enqueue({ "message" => "old" })
      run(400)

      expect(metrics.snapshot[:logs_dropped]).to eq(1)
      expect(sender.attempts.size).to eq(31)
    end
  end
end
