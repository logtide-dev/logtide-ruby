# frozen_string_literal: true

require "socket"
require "json"

# An ingest server that can be taken away, made silent and brought back on the
# same port. `mode` is :ok, :silent, :trickle (an answer a byte at a time) or a
# status code; `refuse` picks the
# requests answered with 400 or 413.
class FlakyServer
  attr_reader :received, :sizes, :bytes, :attempts, :most_at_once, :resource
  attr_writer :mode, :refuse, :headers

  def initialize
    @mode = :ok
    @headers = {}
    @received = []
    @resource = {}
    @sizes = []
    @bytes = []
    @attempts = 0
    @active = 0
    @most_at_once = 0
    @lock = Mutex.new
    @held = []
    @port = 0
    up
  end

  def url
    "http://127.0.0.1:#{@port}"
  end

  # Connections are refused until `up`.
  def down
    @server.close
    @acceptor.join
  end

  def up
    @server = TCPServer.new("127.0.0.1", @port)
    @port = @server.addr[1]
    @acceptor = Thread.new(@server) { |server| accept_loop(server) }
  end

  def stop
    @server.close unless @server.closed?
    @held.each { |socket| socket.close unless socket.closed? }
  end

  private

  def accept_loop(server)
    loop do
      socket = server.accept
      Thread.new { serve(socket) }
    end
  rescue IOError, Errno::EBADF
    nil
  end

  def serve(socket)
    path, body, encoding = read(socket)
    return unless path

    @lock.synchronize do
      @attempts += 1
      @active += 1
      @most_at_once = [@most_at_once, @active].max
    end
    return @held << socket if @mode == :silent
    return trickle(socket) if @mode == :trickle

    # as the real server: the log route does not inflate a compressed body
    return refuse_compressed(socket) if encoding && path.end_with?("/ingest")

    answer(socket, path, body)
    socket.close
  rescue IOError, SystemCallError
    nil
  ensure
    @lock.synchronize { @active -= 1 } if path
  end

  # Every byte arrives well within a read timeout; the whole answer never does.
  def trickle(socket)
    "HTTP/1.1 200 OK\r\ncontent-length: 200\r\n\r\n#{"x" * 200}".each_char do |byte|
      socket.write(byte)
      sleep 0.05
    end
    socket.close
  end

  def read(socket)
    line = socket.gets or return nil
    headers = {}
    while (header = socket.gets) && header != "\r\n"
      key, value = header.split(":", 2)
      headers[key.downcase] = value.to_s.strip
    end
    body = socket.read(headers["content-length"].to_i)
    [line.split[1], body, headers["content-encoding"]]
  end

  def answer(socket, path, body)
    entries = entries_of(path, JSON.parse(body))
    status = @mode == :ok ? 200 : @mode
    status = @refuse.call(entries) || status if @refuse && status == 200
    @lock.synchronize do
      @sizes << entries.size
      @bytes << body.bytesize
      @received.concat(entries) if status == 200
    end
    extra = @headers.map { |key, value| "#{key}: #{value}\r\n" }.join
    socket.write("HTTP/1.1 #{status} X\r\ncontent-length: 2\r\nconnection: close\r\n#{extra}\r\n{}")
  end

  def refuse_compressed(socket)
    socket.write("HTTP/1.1 400 X\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{}")
    socket.close
  end

  def entries_of(path, body)
    return body["logs"] if path.end_with?("/ingest")

    resource = body["resourceSpans"][0]["resource"]["attributes"]
    @resource = resource.to_h { |a| [a["key"], a["value"]["stringValue"]] }
    body["resourceSpans"][0]["scopeSpans"][0]["spans"]
  end
end
