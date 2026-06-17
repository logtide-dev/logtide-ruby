# frozen_string_literal: true

require "json"

# End-to-end through the real client, batcher and HTTP transport (no fakes) into
# the mock ingest server. Validates the full wiring for C01.
RSpec.describe "end to end" do
  let(:server) { MockIngestServer.new }

  after { server.stop }

  it "C01: delivers a captured log through the real pipeline to the ingest endpoint" do
    config = Logtide::Configuration.new(
      api_url: server.base_url, api_key: "lp_secret", service: "e2e", flush_timeout: 2
    )
    client = Logtide::Client.new(config)

    client.capture_log("info", "hello", { "k" => "v" }, scope: Logtide::Scope.new)
    client.flush
    client.close

    request = server.requests.first
    expect(request.path).to eq("/api/v1/ingest")
    expect(request.headers["x-api-key"]).to eq("lp_secret")

    entry = JSON.parse(request.body)["logs"].first
    expect(entry).to comply_with_wire_schema
    expect(entry["service"]).to eq("e2e")
    expect(entry["level"]).to eq("info")
    expect(entry["message"]).to eq("hello")
    expect(entry["metadata"]["k"]).to eq("v")
    expect(entry["metadata"]["sdk"]["name"]).to eq("logtide-ruby")
    expect(entry["time"]).to match(/\A\d{4}-\d{2}-\d{2}T.*Z\z/)
  end

  it "delivers an exception with metadata.exception end to end" do
    config = Logtide::Configuration.new(api_url: server.base_url, api_key: "lp_k", service: "e2e", flush_timeout: 2)
    client = Logtide::Client.new(config)

    begin
      raise "kaboom"
    rescue RuntimeError => e
      client.capture_exception(e, scope: Logtide::Scope.new)
    end
    client.close

    entry = JSON.parse(server.requests.first.body)["logs"].first
    expect(entry["metadata"]["exception"]["message"]).to eq("kaboom")
    expect(entry["metadata"]["exception"]["language"]).to eq("ruby")
  end
end
