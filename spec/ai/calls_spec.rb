# frozen_string_literal: true

RSpec.describe "ai calls" do
  include_context "with ai"

  describe "A01 plain call" do
    it "OpenAI chat: same result, one client span" do
      provider.reply_with(json: AIFixtures.chat)
      client = Logtide.wrap_openai(openai)

      result = client.chat.completions.create(ask)

      expect(result).to be_a(OpenAI::Chat::ChatCompletion)
      expect(result.choices.first.message.content).to eq("hi")
      expect(span).to include("name" => "chat gpt-test", "kind" => 3)
      expect(attrs(span)).to include(
        "gen_ai.operation.name" => "chat", "gen_ai.provider.name" => "openai",
        "gen_ai.request.model" => "gpt-test", "gen_ai.response.model" => "gpt-test-1",
        "gen_ai.response.id" => "chatcmpl-1", "gen_ai.response.finish_reasons" => ["stop"],
        "gen_ai.usage.input_tokens" => 11, "gen_ai.usage.output_tokens" => 3
      )
      expect(attrs(span).keys.grep(/messages|instructions|cache|conversation/)).to be_empty
    end

    it "OpenAI responses: status is the finish reason" do
      provider.reply_with(json: AIFixtures.response)

      result = Logtide.wrap_openai(openai).responses.create(model: "gpt-test", input: "hello")

      expect(result.output_text).to eq("hi")
      expect(attrs(span)).to include("gen_ai.response.finish_reasons" => ["completed"],
                                     "gen_ai.usage.input_tokens" => 20,
                                     "gen_ai.usage.cache_read.input_tokens" => 8)
    end

    it "Anthropic messages and beta messages" do
      provider.reply_with(json: AIFixtures.message)
      client = Logtide.wrap_anthropic(anthropic)

      expect(client.messages.create(claude_ask).content.first.text).to eq("hi")
      expect(client.beta.messages.create(claude_ask).content.first.text).to eq("hi")

      expect(spans.map { |s| s["name"] }).to eq(["chat claude-test", "chat claude-test"])
      expect(attrs(spans.first)).to include("gen_ai.provider.name" => "anthropic",
                                            "gen_ai.response.finish_reasons" => ["end_turn"])
    end

    it "keeps the class, leaves the original alone and does not double a wrapped client" do
      provider.reply_with(json: AIFixtures.chat)
      wrapped = Logtide.wrap_openai(openai)
      twice = Logtide.wrap_openai(wrapped, provider: "azure")

      expect(wrapped).to be_a(OpenAI::Client)
      openai.chat.completions.create(ask)
      expect(spans).to be_empty
      twice.chat.completions.create(ask)
      expect(attrs(span)["gen_ai.provider.name"]).to eq("azure")
    end

    it "records calls of a client copied with with_options" do
      skip "no with_options in this openai version" unless openai.respond_to?(:with_options)

      provider.reply_with(json: AIFixtures.chat)
      Logtide.wrap_openai(openai).with_options(max_retries: 0).chat.completions.create(ask)

      expect(span["name"]).to eq("chat gpt-test")
    end

    it "is a child of the active span" do
      provider.reply_with(json: AIFixtures.chat)
      client = Logtide.wrap_openai(openai)
      Logtide.start_span("request") { client.chat.completions.create(ask) }

      call, request = spans
      expect(call).to include("traceId" => request["traceId"], "parentSpanId" => request["spanId"])
    end

    it "starts a new trace per call without a span" do
      provider.reply_with(json: AIFixtures.chat)
      client = Logtide.wrap_openai(openai)
      2.times { client.chat.completions.create(ask) }

      expect(spans.map { |s| s["traceId"] }.uniq.size).to eq(2)
      expect(spans.map { |s| s["parentSpanId"] }).to eq([nil, nil])
    end

    it "leaves other endpoints alone" do
      provider.reply_with(json: { input_tokens: 3 })
      Logtide.wrap_anthropic(anthropic).messages.count_tokens(model: "claude-test", messages: [])

      expect(spans).to be_empty
    end
  end

  describe "A05 provider error" do
    it "OpenAI: the same error reaches the caller after one request" do
      provider.reply_with(AIFixtures.error(400))
      client = Logtide.wrap_openai(openai)

      expect { client.chat.completions.create(ask) }.to raise_error(OpenAI::Errors::BadRequestError)
      expect(provider.requests.size).to eq(1)
      expect(failed?(span)).to be(true)
      expect(attrs(span)).to include("error.type" => "OpenAI::Errors::BadRequestError",
                                     "http.response.status_code" => 400)
      expect(span["events"].map { |e| e["name"] }).to eq(["exception"])
    end

    it "Anthropic: same error object" do
      provider.reply_with(AIFixtures.error(429))
      raised = nil
      begin
        Logtide.wrap_anthropic(anthropic).messages.create(claude_ask)
      rescue Anthropic::Errors::RateLimitError => e
        raised = e
      end

      expect(raised.status).to eq(429)
      expect(attrs(span)["http.response.status_code"]).to eq(429)
    end

    it "a failure reported inside a successful responses answer uses the provider code" do
      failure = AIFixtures.response(status: "failed", output: [],
                                    extra: { error: { code: "server_error", message: "boom" } })
      provider.reply_with(json: failure)

      Logtide.wrap_openai(openai).responses.create(model: "gpt-test", input: "hello")

      expect(failed?(span)).to be(true)
      expect(attrs(span)["error.type"]).to eq("server_error")
    end

    it "a call that is aborted is an error" do
      provider.reply_with(lambda { |_|
        sleep 2
        { json: AIFixtures.chat }
      })
      client = Logtide.wrap_openai(openai)

      stop = Class.new(Exception) # rubocop:disable Lint/InheritException

      expect { Timeout.timeout(0.2, stop) { client.chat.completions.create(ask) } }.to raise_error(stop)
      expect(failed?(span)).to be(true)
    end
  end

  describe "A07 cached tokens" do
    let(:cached) do
      { input_tokens: 10, output_tokens: 4, cache_read_input_tokens: 100, cache_creation_input_tokens: 7 }
    end

    it "Anthropic: input includes cache read and creation, plain and streamed" do
      provider.reply_with({ json: AIFixtures.message(usage: cached) }, AIFixtures.message_stream(usage: cached))
      client = Logtide.wrap_anthropic(anthropic)

      client.messages.create(claude_ask)
      client.messages.stream(claude_ask).accumulated_message

      expect(spans.size).to eq(2)
      spans.each do |s|
        expect(attrs(s)).to include(
          "gen_ai.usage.input_tokens" => 117, "gen_ai.usage.output_tokens" => 4,
          "gen_ai.usage.cache_read.input_tokens" => 100, "gen_ai.usage.cache_write.input_tokens" => 7
        )
      end
    end

    it "OpenAI: nothing is added" do
      usage = { prompt_tokens: 50, completion_tokens: 2, total_tokens: 52,
                prompt_tokens_details: { cached_tokens: 40 } }
      provider.reply_with(json: AIFixtures.chat(usage: usage))

      Logtide.wrap_openai(openai).chat.completions.create(ask)

      expect(attrs(span)).to include("gen_ai.usage.input_tokens" => 50,
                                     "gen_ai.usage.cache_read.input_tokens" => 40)
      expect(attrs(span)).not_to have_key("gen_ai.usage.cache_write.input_tokens")
    end

    it "adds up usage.iterations when present" do
      iterations = [
        { type: "compaction", input_tokens: 100, output_tokens: 20, cache_read_input_tokens: 5,
          cache_creation_input_tokens: 0 },
        { type: "message", input_tokens: 10, output_tokens: 4, cache_read_input_tokens: 0,
          cache_creation_input_tokens: 0 }
      ]
      provider.reply_with(json: AIFixtures.message(usage: { input_tokens: 10, output_tokens: 4,
                                                            iterations: iterations }))

      Logtide.wrap_anthropic(anthropic).beta.messages.create(claude_ask)

      expect(attrs(span)).to include("gen_ai.usage.input_tokens" => 115, "gen_ai.usage.output_tokens" => 24)
    end
  end

  describe "A11 SDK not initialised" do
    it "behaves like the client and records nothing" do
      Logtide.close
      Logtide.reset!
      provider.reply_with({ json: AIFixtures.chat }, AIFixtures.chat_stream, AIFixtures.error(400))
      client = Logtide.wrap_openai(openai)

      expect(client.chat.completions.create(ask).id).to eq("chatcmpl-1")
      expect(client.chat.completions.stream_raw(ask).to_a.size).to eq(4)
      expect { client.chat.completions.create(ask) }.to raise_error(OpenAI::Errors::BadRequestError)
      call = Logtide.start_ai_call(model: "m")
      expect { call.record_error(RuntimeError.new).finish }.not_to raise_error
      expect(ingest.requests).to be_empty
    end
  end

  describe "A12 the helper fails internally" do
    before { provider.reply_with({ json: AIFixtures.chat }, AIFixtures.chat_stream, AIFixtures.error(400)) }

    def exercise(client)
      expect(client.chat.completions.create(ask).id).to eq("chatcmpl-1")
      expect(client.chat.completions.stream_raw(ask).to_a.size).to eq(4)
      expect { client.chat.completions.create(ask) }.to raise_error(OpenAI::Errors::BadRequestError)
    end

    it "when the span cannot be started" do
      allow(Logtide.current_hub.client).to receive(:start_span).and_raise("broken")
      exercise(Logtide.wrap_openai(openai, capture_content: true))
      expect(spans).to be_empty
    end

    it "when results cannot be read" do
      allow(Logtide::AI::Plain).to receive(:plain).and_raise("broken")
      exercise(Logtide.wrap_openai(openai, capture_content: true))
      expect(spans.size).to eq(3)
    end

    it "when the span cannot be finished" do
      allow_any_instance_of(Logtide::Tracing::Span).to receive(:finish).and_raise("broken") # rubocop:disable RSpec/AnyInstance
      exercise(Logtide.wrap_openai(openai))
      expect(spans).to be_empty
    end

    it "when a stream cannot be observed" do
      allow(OpenAI::Internal::Util).to receive(:fused_enum).and_wrap_original do |original, *args, **opts, &blk|
        raise "broken" if caller(1..1).first.include?("lib/logtide")

        original.call(*args, **opts, &blk)
      end
      exercise(Logtide.wrap_openai(openai))
      expect(spans.size).to eq(3)
    end

    it "returns a client it does not know as it is" do
      thing = Object.new
      expect(Logtide.wrap_openai(thing)).to equal(thing)
    end
  end

  describe "A13 embeddings" do
    it "records input tokens and never the input" do
      provider.reply_with(json: AIFixtures.embeddings)

      result = Logtide.wrap_openai(openai, capture_content: true)
                      .embeddings.create(model: "embed-test", input: "SECRET-INPUT")

      expect(result.data.first.embedding).to eq([0.25, 0.5])
      expect(span["name"]).to eq("embeddings embed-test")
      expect(attrs(span)).to include("gen_ai.operation.name" => "embeddings", "gen_ai.usage.input_tokens" => 7)
      expect(export).not_to include("SECRET-INPUT")
    end
  end

  it "does not load the provider gems" do
    lib = File.expand_path("../../lib", __dir__)
    script = 'require "logtide"; Logtide.wrap_openai(Object.new); print [defined?(OpenAI), defined?(Anthropic)].compact'
    expect(IO.popen([RbConfig.ruby, "-I", lib, "-e", script], &:read)).to eq("[]")
  end
end
