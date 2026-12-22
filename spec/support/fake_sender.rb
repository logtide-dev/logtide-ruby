# frozen_string_literal: true

require "json"

# Records delivered batches and replies from a scripted queue.
# A scripted entry may be an Integer status, :network (raises NetworkError),
# a Response, or nil (defaults to 200).
class FakeSender
  def initialize
    @mutex = Mutex.new
    @responses = []
    @calls = []
  end

  def script(*responses)
    @mutex.synchronize { @responses.concat(responses) }
  end

  def deliver(batch)
    @mutex.synchronize { @calls << batch.map { |e| JSON.parse(e) } }
    materialize(@mutex.synchronize { @responses.shift })
  end

  def calls
    @mutex.synchronize { @calls.dup }
  end

  private

  def materialize(response)
    case response
    when nil then Logtide::Transport::Response.new(status: 200)
    when :network then raise Logtide::Transport::NetworkError, "boom"
    when Integer then Logtide::Transport::Response.new(status: response)
    else response
    end
  end
end

# Blocks inside deliver until the gate is released, so the buffer can fill.
class BlockingSender
  def initialize(gate)
    @gate = gate
    @mutex = Mutex.new
    @calls = []
  end

  def deliver(batch)
    @mutex.synchronize { @calls << batch.map { |e| JSON.parse(e) } }
    @gate.pop
    Logtide::Transport::Response.new(status: 200)
  end

  def calls
    @mutex.synchronize { @calls.dup }
  end
end
