# frozen_string_literal: true

require "socket"
require "zlib"
require "stringio"

# A tiny in-process HTTP server that records requests and replies with a
# scripted sequence of responses. Faithful enough to assert real wire bytes,
# headers, gzip and retry timing without stubbing Net::HTTP.
class MockIngestServer
  Request = Struct.new(:method, :path, :headers, :body, keyword_init: true) # rubocop:disable Lint/StructNewOverride

  STATUS_TEXT = {
    200 => "OK", 400 => "Bad Request", 401 => "Unauthorized", 403 => "Forbidden",
    413 => "Payload Too Large", 429 => "Too Many Requests",
    500 => "Internal Server Error", 502 => "Bad Gateway", 503 => "Service Unavailable"
  }.freeze

  def initialize
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.addr[1]
    @recorded = []
    @responses = []
    @default_response = { status: 200, body: '{"received":1}' }
    @mutex = Mutex.new
    @thread = Thread.new { accept_loop }
  end

  def base_url
    "http://127.0.0.1:#{@port}"
  end

  # Queue responses for subsequent requests (FIFO). Each is a hash with
  # :status, optional :headers and :body.
  def respond_with(*responses)
    @mutex.synchronize { @responses.concat(responses) }
  end

  def requests
    @mutex.synchronize { @recorded.dup }
  end

  def request_count
    @mutex.synchronize { @recorded.size }
  end

  def stop
    @stopped = true
    begin
      @server.close
    rescue IOError
      # already closed
    end
    @thread.join(1)
  end

  private

  def accept_loop
    loop do
      client = @server.accept
      handle(client)
    rescue IOError, Errno::EBADF
      break
    end
  end

  def handle(client)
    request = read_request(client)
    @mutex.synchronize { @recorded << request } if request
    response = @mutex.synchronize { @responses.shift } || @default_response
    write_response(client, response)
  ensure
    begin
      client&.close
    rescue IOError
      # ignore
    end
  end

  def read_request(client)
    request_line = client.gets
    return nil unless request_line

    method, path, = request_line.split
    headers = read_headers(client)
    body = read_body(client, headers)
    Request.new(method: method, path: path, headers: headers, body: body)
  end

  def read_headers(client)
    headers = {}
    while (line = client.gets) && line != "\r\n"
      key, value = line.split(":", 2)
      headers[key.strip.downcase] = value.strip if value
    end
    headers
  end

  def read_body(client, headers)
    length = headers["content-length"].to_i
    body = length.positive? ? client.read(length).to_s : ""
    body = Zlib::GzipReader.new(StringIO.new(body)).read if headers["content-encoding"] == "gzip"
    body
  end

  def write_response(client, response)
    status = response[:status] || 200
    body = response[:body] || ""
    client.write("HTTP/1.1 #{status} #{STATUS_TEXT.fetch(status, "OK")}\r\n")
    client.write("Content-Length: #{body.bytesize}\r\n")
    (response[:headers] || {}).each { |key, value| client.write("#{key}: #{value}\r\n") }
    client.write("Connection: close\r\n\r\n")
    client.write(body)
  end
end
