# frozen_string_literal: true

# Records enqueued wire events so the capture pipeline can be asserted without
# real HTTP or background threads.
class FakeBatcher
  attr_reader :events

  def initialize
    @events = []
    @flushed = false
    @closed = false
    @mutex = Mutex.new
  end

  def enqueue(event)
    @mutex.synchronize { @events << event }
  end

  def flush(_timeout = nil)
    @flushed = true
  end

  def close(_timeout = nil)
    @closed = true
  end

  def flushed? = @flushed
  def closed? = @closed
end
