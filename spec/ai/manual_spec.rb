# frozen_string_literal: true

# Needs no provider gem, so it also runs on Ruby 3.1.
RSpec.describe "ai manual helper without the provider gems" do
  let(:ingest) { MockIngestServer.new }

  before { Logtide.init(api_url: ingest.base_url, api_key: "lp_k", service: "ai-spec", flush_interval: 60) }

  after do
    Logtide.close
    Logtide.reset!
    ingest.stop
  end

  it "records a call with its conversation, parent and usage" do
    Logtide.with_conversation("c1") do
      Logtide.start_span("request") do
        Logtide.start_ai_call(provider: "mistral", model: "m", capture_content: true,
                              input_messages: [{ role: "user", content: "hi" }]) do |call|
          call.record_usage(input_tokens: 3, cache_write_input_tokens: 1)
        end
      end
    end
    Logtide.flush

    spans = JSON.parse(ingest.requests.last.body)["resourceSpans"][0]["scopeSpans"][0]["spans"]
    call, request = spans
    keys = call["attributes"].map { |a| a["key"] }
    expect(call).to include("name" => "chat m", "parentSpanId" => request["spanId"])
    expect(keys).to include("gen_ai.conversation.id", "gen_ai.input.messages",
                            "gen_ai.usage.cache_write.input_tokens")
    expect(Logtide::AI::Context.conversation_id).to be_nil
  end
end
