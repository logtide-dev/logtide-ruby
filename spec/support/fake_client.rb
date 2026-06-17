# frozen_string_literal: true

# Records capture calls so the Hub and module API can be tested in isolation.
class FakeClient
  attr_reader :calls, :exceptions

  def initialize
    @calls = []
    @exceptions = []
    @flushed = false
    @closed = false
  end

  def capture_log(level, message, metadata = nil, scope:, **opts)
    @calls << { level: level, message: message, metadata: metadata, scope: scope, opts: opts }
  end

  def capture_exception(exception, scope:, **opts)
    @exceptions << { exception: exception, scope: scope, opts: opts }
  end

  def flush(_timeout = nil)
    @flushed = true
  end

  def close(_timeout = nil)
    @closed = true
  end

  def metrics
    { logs_sent: 0 }
  end

  def flushed? = @flushed
  def closed? = @closed
end
