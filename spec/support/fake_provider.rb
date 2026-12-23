# frozen_string_literal: true

require "socket"
require "json"

# A threaded local HTTP server standing in for the model providers. Each request
# takes the next scripted reply (the last one repeats):
#   { status:, json: }            a JSON answer
#   { sse: [[event, data], ...] } a chunked event stream; `cut: true` drops the
#                                 connection instead of finishing it, `gate:` is
#                                 a Queue popped before the events after the first
class FakeProvider
  attr_reader :requests

  def initialize
    @server = TCPServer.new("127.0.0.1", 0)
    @replies = []
    @requests = []
    @mutex = Mutex.new
    @threads = []
    @acceptor = Thread.new { accept_loop }
  end

  def url
    "http://127.0.0.1:#{@server.addr[1]}"
  end

  def reply_with(*replies)
    @mutex.synchronize { @replies = replies }
    self
  end

  def stop
    @server.close
    (@threads + [@acceptor]).each { |thread| thread.kill.join }
  end

  private

  def accept_loop
    loop do
      socket = @server.accept
      @threads << Thread.new(socket) { |s| serve(s) }
    end
  rescue IOError, Errno::EBADF
    nil
  end

  def serve(socket)
    request = read_request(socket) or return
    reply = @mutex.synchronize do
      @requests << request
      @replies.size > 1 ? @replies.shift : @replies.first
    end
    reply = reply.call(request) if reply.respond_to?(:call)
    reply.key?(:sse) ? write_stream(socket, reply) : write_json(socket, reply)
  rescue IOError, SystemCallError
    nil
  ensure
    socket.close unless socket.closed?
  end

  def read_request(socket)
    line = socket.gets or return nil
    headers = {}
    while (header = socket.gets) && header != "\r\n"
      key, value = header.split(":", 2)
      headers[key.downcase] = value.to_s.strip
    end
    length = headers["content-length"].to_i
    body = length.positive? ? socket.read(length) : ""
    { path: line.split[1], headers: headers, body: body.empty? ? nil : JSON.parse(body) }
  end

  def write_json(socket, reply)
    body = reply[:body] || JSON.generate(reply[:json])
    socket.write("HTTP/1.1 #{reply[:status] || 200} X\r\ncontent-type: application/json\r\n" \
                 "content-length: #{body.bytesize}\r\nconnection: close\r\n\r\n#{body}")
  end

  def write_stream(socket, reply)
    socket.write("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n" \
                 "transfer-encoding: chunked\r\nconnection: close\r\n\r\n")
    reply[:sse].each_with_index do |(event, data), index|
      reply[:gate].pop if reply[:gate] && index.positive?
      data = JSON.generate(data) unless data.is_a?(String)
      chunk = "#{"event: #{event}\n" if event}data: #{data}\n\n"
      socket.write("#{chunk.bytesize.to_s(16)}\r\n#{chunk}\r\n")
    end
    socket.write("0\r\n\r\n") unless reply[:cut]
  end
end
