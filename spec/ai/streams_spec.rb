# frozen_string_literal: true

# leaving a stream with `break` is what is tested
# rubocop:disable-next Lint/UnreachableLoop
RSpec.describe "ai streams" do
  include_context "with ai"

  let(:client) { Logtide.wrap_openai(openai, capture_content: true) }
  let(:claude) { Logtide.wrap_anthropic(anthropic, capture_content: true) }

  def answer(span)
    content(span, "output.messages").first["parts"].first["content"]
  end

  describe "A02 to the end" do
    it "OpenAI chat stream_raw, without adding stream options" do
      usage = { prompt_tokens: 9, completion_tokens: 2, total_tokens: 11 }
      provider.reply_with(AIFixtures.chat_stream(usage: usage))

      texts = client.chat.completions.stream_raw(ask).filter_map { |c| c.choices.first&.delta&.content }

      expect(texts.join).to eq("hello")
      expect(provider.requests.first[:body]).not_to have_key("stream_options")
      expect(attrs(span)).to include("gen_ai.usage.input_tokens" => 9, "gen_ai.usage.output_tokens" => 2,
                                     "gen_ai.response.finish_reasons" => ["stop"])
      expect(answer(span)).to eq("hello")
    end

    it "OpenAI without usage from the provider records none" do
      provider.reply_with(AIFixtures.chat_stream)
      client.chat.completions.stream_raw(ask).to_a

      expect(attrs(span).keys.grep(/usage/)).to be_empty
    end

    it "OpenAI chat.completions.stream" do
      provider.reply_with(AIFixtures.chat_stream)
      stream = client.chat.completions.stream(ask)

      expect(stream.get_output_text).to eq("hello")
      expect(answer(span)).to eq("hello")
    end

    it "OpenAI responses stream_raw and stream" do
      provider.reply_with(AIFixtures.response_stream)

      client.responses.stream_raw(model: "gpt-test", input: "x").to_a
      expect(client.responses.stream(model: "gpt-test", input: "x").get_output_text).to eq("hi")

      expect(spans.size).to eq(2)
      spans.each do |s|
        expect(attrs(s)).to include("gen_ai.usage.input_tokens" => 20, "gen_ai.response.id" => "resp_1")
        expect(answer(s)).to eq("hi")
      end
    end

    it "Anthropic stream_raw, stream and the text enumerator" do
      provider.reply_with(AIFixtures.message_stream)

      claude.messages.stream_raw(claude_ask).to_a
      expect(claude.messages.stream(claude_ask).accumulated_text).to eq("hi")
      expect(claude.beta.messages.stream(claude_ask).text.to_a).to eq(["hi"])

      expect(spans.size).to eq(3)
      spans.each do |s|
        expect(attrs(s)).to include("gen_ai.usage.input_tokens" => 10, "gen_ai.usage.output_tokens" => 4)
        expect(answer(s)).to eq("hi")
      end
    end

    it "hands over each chunk as it arrives" do
      gate = Thread::Queue.new
      provider.reply_with(AIFixtures.chat_stream.merge(gate: gate))
      seen = 0

      client.chat.completions.stream_raw(ask).each do
        seen += 1
        gate << true
      end

      expect(seen).to eq(4)
    end

    it "a response that reports failure in the stream is an error" do
      failure = AIFixtures.response(status: "failed", output: [],
                                    extra: { error: { code: "server_error", message: "m" } })
      provider.reply_with(AIFixtures.response_stream(final: failure))

      client.responses.stream_raw(model: "gpt-test", input: "x").to_a

      expect(attrs(span)["error.type"]).to eq("server_error")
    end
  end

  describe "A03 abandoned" do
    before { provider.reply_with(AIFixtures.chat_stream) }

    def expect_abandoned
      expect(failed?(span)).to be(false)
      expect(attrs(span)).not_to have_key("error.type")
    end

    it "break out of a raw stream keeps what was received" do
      client.chat.completions.stream_raw(ask).each { |c| break if c.choices.first.delta.content == "hel" }

      expect_abandoned
      expect(answer(span)).to eq("hel")
    end

    it "first, through Enumerable" do
      client.chat.completions.stream_raw(ask).first
      expect_abandoned
    end

    it "an external enumerator abandoned early ends on close" do
      stream = client.chat.completions.stream_raw(ask)
      events = stream.to_enum
      events.next
      events.next
      expect(spans).to be_empty

      stream.close

      expect_abandoned
      expect(answer(span)).to eq("hel")
    end

    it "closed without being read" do
      client.chat.completions.stream_raw(ask).close
      expect_abandoned
    end

    it "the stream helper left with break, or closed unread" do
      client.chat.completions.stream(ask).each { break }
      client.chat.completions.stream(ask).close
      client.responses.stream_raw(model: "gpt-test", input: "x")

      expect(spans.size).to eq(2)
      expect(spans.none? { |s| failed?(s) }).to be(true)
    end

    it "the consumer's own exception is not a call error" do
      expect { client.chat.completions.stream_raw(ask).each { raise KeyError, "mine" } }.to raise_error(KeyError)
      expect_abandoned
    end

    it "Anthropic: break, text enumerator closed, message_start output tokens not recorded" do
      provider.reply_with(AIFixtures.message_stream)

      claude.messages.stream_raw(claude_ask).each { break }
      stream = claude.messages.stream(claude_ask)
      stream.text.next
      stream.close

      expect(spans.size).to eq(2)
      spans.each do |s|
        expect(failed?(s)).to be(false)
        expect(attrs(s)).to include("gen_ai.usage.input_tokens" => 10)
        expect(attrs(s)).not_to have_key("gen_ai.usage.output_tokens")
      end
    end

    it "interrupted before the first byte is not an error" do
      provider.reply_with(lambda { |_|
        sleep 2
        AIFixtures.chat_stream
      })

      # not a StandardError, so the gem does not turn it into its own timeout error
      stop = Class.new(Exception) # rubocop:disable Lint/InheritException

      expect { Timeout.timeout(0.2, stop) { client.chat.completions.stream_raw(ask) } }.to raise_error(stop)
      expect_abandoned
    end
  end

  describe "A04 fails midway" do
    it "OpenAI: the provider's error event" do
      provider.reply_with(AIFixtures.failing(AIFixtures.chat_stream, keep: 2, openai: true))

      expect { client.chat.completions.stream_raw(ask).to_a }.to raise_error(OpenAI::Errors::APIError)
      expect(failed?(span)).to be(true)
      expect(answer(span)).to eq("hel")
    end

    it "Anthropic: the provider's error event, raw and helper" do
      provider.reply_with(AIFixtures.failing(AIFixtures.message_stream, keep: 3))

      expect { claude.messages.stream_raw(claude_ask).to_a }.to raise_error(Anthropic::Errors::APIStatusError)
      expect { claude.messages.stream(claude_ask).until_done }.to raise_error(Anthropic::Errors::APIStatusError)

      expect(spans.size).to eq(2)
      expect(spans.all? { |s| failed?(s) && answer(s) == "hi" }).to be(true)
    end

    it "a dropped connection, same error as without the wrapper" do
      provider.reply_with({ sse: AIFixtures.chat_stream[:sse].first(2), cut: true })
      plain = raised { openai.chat.completions.stream_raw(ask).to_a }
      wrapped = raised { client.chat.completions.stream_raw(ask).to_a }

      expect(wrapped.class).to eq(plain.class)
      expect(wrapped).not_to be_nil
      expect(failed?(span)).to be(true)
    end

    def raised
      yield
      nil
    rescue StandardError => e
      e
    end
  end
end
