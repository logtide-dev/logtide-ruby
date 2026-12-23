# frozen_string_literal: true

require "json"

# Conformance: C01 at the HTTP level (endpoint, headers, envelope).
# Spec 002 sections 1-4 - POST {base}/api/v1/ingest, X-API-Key auth, JSON body
# {"logs": [...]}, never compressed.
RSpec.describe Logtide::Transport::HTTP do
  let(:server) { MockIngestServer.new }

  after { server.stop }

  def transport(timeout: 5)
    described_class.new(url: "#{server.base_url}/api/v1/ingest", api_key: "lp_secret", timeout: timeout)
  end

  def one_log(message = "hello")
    [{ "service" => "s", "level" => "info", "message" => message }]
  end

  it "C01: POSTs to /api/v1/ingest with auth headers and the logs envelope" do
    transport.deliver(one_log)

    request = server.requests.first
    expect(request.method).to eq("POST")
    expect(request.path).to eq("/api/v1/ingest")
    expect(request.headers["x-api-key"]).to eq("lp_secret")
    expect(request.headers["content-type"]).to eq("application/json")
    expect(request.headers["user-agent"]).to match(%r{\Alogtide-ruby/})

    body = JSON.parse(request.body)
    expect(body["logs"].first["message"]).to eq("hello")
  end

  it "returns the response status code" do
    server.respond_with(status: 200)

    expect(transport.deliver(one_log).status).to eq(200)
  end

  it "C09: parses Retry-After into seconds" do
    server.respond_with(status: 429, headers: { "Retry-After" => "2" })

    response = transport.deliver(one_log)
    expect(response.status).to eq(429)
    expect(response.retry_after).to eq(2)
  end

  it "raises NetworkError when the endpoint is unreachable" do
    unreachable = described_class.new(url: "http://127.0.0.1:1/api/v1/ingest", api_key: "lp", timeout: 1)

    expect { unreachable.deliver(one_log) }.to raise_error(Logtide::Transport::NetworkError)
  end

  it "sends bodies larger than 1 MiB uncompressed" do
    big = "x" * ((1024 * 1024) + 10)
    transport.deliver(one_log(big))

    request = server.requests.first
    expect(request.headers).not_to have_key("content-encoding")
    expect(JSON.parse(request.body)["logs"].first["message"]).to eq(big)
  end
end
