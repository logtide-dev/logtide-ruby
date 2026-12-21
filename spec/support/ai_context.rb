# frozen_string_literal: true

begin
  require "openai"
  require "anthropic"
  AI_CLIENTS = true
rescue LoadError
  # the official clients need Ruby 3.2
  AI_CLIENTS = false
end

# A real SDK exporting to a local ingest server, and the official clients
# pointed at a local provider.
RSpec.shared_context "with ai" do # rubocop:disable RSpec/MultipleMemoizedHelpers
  let(:ingest) { MockIngestServer.new }
  let(:provider) { FakeProvider.new }
  let(:openai) { OpenAI::Client.new(api_key: "k", base_url: "#{provider.url}/v1", max_retries: 0) }
  let(:anthropic) { Anthropic::Client.new(api_key: "k", base_url: provider.url, max_retries: 0) }
  let(:ask) { { model: "gpt-test", messages: [{ role: :user, content: "hello" }] } }
  let(:claude_ask) { { model: "claude-test", max_tokens: 100, messages: [{ role: :user, content: "hello" }] } }

  before do
    skip "the openai and anthropic gems are not installed" unless AI_CLIENTS
    Logtide.init(api_url: ingest.base_url, api_key: "lp_k", service: "ai-spec", flush_interval: 60)
  end

  after do
    Logtide.close
    Logtide.reset!
    provider.stop
    ingest.stop
  end

  # Everything exported so far, as the bytes on the wire.
  def export
    Logtide.flush
    ingest.requests.map(&:body).join
  end

  def spans
    Logtide.flush
    ingest.requests.select { |r| r.path == "/v1/otlp/traces" }.flat_map do |request|
      JSON.parse(request.body)["resourceSpans"][0]["scopeSpans"][0]["spans"]
    end
  end

  def span
    all = spans
    expect(all.size).to eq(1)
    all.first
  end

  def attrs(span)
    span["attributes"].to_h { |a| [a["key"], value(a["value"])] }
  end

  def value(any)
    return any["arrayValue"]["values"].map { |v| value(v) } if any.key?("arrayValue")

    any.values.first
  end

  def failed?(span)
    span["status"]["code"] == 2
  end

  def content(span, key)
    JSON.parse(attrs(span).fetch("gen_ai.#{key}"))
  end
end
