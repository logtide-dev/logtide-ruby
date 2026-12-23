# frozen_string_literal: true

RSpec.describe "ai lifecycle" do
  include_context "with ai"

  let(:client) { Logtide.wrap_openai(openai, capture_content: true) }
  let(:claude) { Logtide.wrap_anthropic(anthropic) }

  let(:turns) do
    [{ json: AIFixtures.message(content: [AIFixtures.tool_use], stop: "tool_use") },
     { json: AIFixtures.message(id: "msg_2") }]
  end

  before do
    stub_const("WeatherInput", Class.new(Anthropic::BaseModel) { required :city, String })
    stub_const("Weather", Class.new(Anthropic::BaseTool) do
      input_schema WeatherInput

      def call(_input)
        Logtide.start_span("lookup") do
          Logtide.start_ai_call(model: "inside-tool").finish
          Logtide.with_conversation("tool-own") { Logtide.start_ai_call(model: "own").finish }
        end
        "sunny"
      end
    end)
  end

  def conversation(span)
    attrs(span)["gen_ai.conversation.id"]
  end

  def named(name)
    spans.select { |s| s["name"] == name }
  end

  describe "a tool runner keeps the conversation of where it was made" do
    it "when iterated inside another one" do
      provider.reply_with(*turns)
      runner = Logtide.with_conversation("A") do
        claude.beta.messages.tool_runner(claude_ask.merge(tools: [Weather.new]))
      end

      Logtide.with_conversation("B") do
        runner.each_message { claude.beta.messages.thread(claude_ask.except(:messages)) }
        Logtide.start_ai_call(model: "after").finish
      end

      expect(named("chat claude-test").map { |s| conversation(s) }).to eq(%w[A A])
      expect(named("chat inside-tool").map { |s| conversation(s) }).to eq(["A"])
      expect(named("chat own").map { |s| conversation(s) }).to eq(["tool-own"])
      expect(conversation(named("chat after").first)).to eq("B")
    end

    it "when it was made outside any conversation" do
      provider.reply_with(*turns)
      runner = claude.beta.messages.tool_runner(claude_ask.merge(tools: [Weather.new]))

      Logtide.with_conversation("B") { runner.each_message { nil } }

      expect(named("chat claude-test").map { |s| conversation(s) }).to eq([nil, nil])
    end

    it "keeps the spans a tool starts as parents of its calls" do
      provider.reply_with(*turns)
      runner = Logtide.start_span("agent") { claude.beta.messages.tool_runner(claude_ask.merge(tools: [Weather.new])) }

      runner.each_message { nil }

      agent = named("agent").first
      expect(named("chat claude-test").map { |s| s["parentSpanId"] }).to eq([agent["spanId"]] * 2)
      expect(named("chat inside-tool").first["parentSpanId"]).to eq(named("lookup").first["spanId"])
    end
  end

  describe "objects and threads kept after their request" do
    before { provider.reply_with(json: AIFixtures.message) }

    it "a thread made inside a conversation loses it when the block ends" do
      wrapped = claude
      go = Thread::Queue.new
      worker = nil
      Logtide.with_conversation("request-1") do
        worker = Thread.new do
          wrapped.messages.create(claude_ask.merge(model: "during"))
          go.pop
          wrapped.messages.create(claude_ask.merge(model: "later"))
        end
        sleep 0.01 until provider.requests.size == 1
      end
      go << true
      worker.join

      expect(conversation(named("chat during").first)).to eq("request-1")
      expect(conversation(named("chat later").first)).to be_nil
    end

    it "work in an inner block that ended falls back to the block still open" do
      wrapped = claude
      go = Thread::Queue.new
      Logtide.with_conversation("outer") do
        worker = Logtide.with_conversation("inner") do
          Thread.new do
            go.pop
            wrapped.messages.create(claude_ask)
          end
        end
        go << true
        worker.join
      end

      expect(conversation(span)).to eq("outer")
    end

    it "a message thread kept for later requests carries neither conversation nor parent" do
      kept = nil
      Logtide.with_conversation("request-1") do
        Logtide.start_span("first") { kept = claude.beta.messages.thread(claude_ask.except(:messages)) }
      end

      kept.send_message({ role: :user, content: "a" })

      call = named("chat claude-test").first
      expect(conversation(call)).to be_nil
      expect(call).not_to have_key("parentSpanId")
    end
  end

  describe "which context wins" do
    before { provider.reply_with(json: AIFixtures.message) }

    it "a tool runner made outside any span stays a root when iterated inside one" do
      provider.reply_with(*turns)
      runner = claude.beta.messages.tool_runner(claude_ask.merge(tools: [Weather.new]))

      Logtide.start_span("elsewhere") { runner.each_message { nil } }

      expect(named("chat claude-test").map { |s| s["parentSpanId"] }).to eq([nil, nil])
    end

    it "a message thread's context is not mixed with another request's" do
      Logtide.with_conversation("A") do
        Logtide.start_span("first") do
          thread = claude.beta.messages.thread(claude_ask.except(:messages))
          Thread.new do
            Logtide.current_hub = Logtide::Hub.new(Logtide.main_hub.client)
            Logtide.with_conversation("B") { thread.send_message({ role: :user, content: "a" }) }
          end.join
        end
      end

      call = named("chat claude-test").first
      expect(conversation(call)).to eq("B")
      expect(call["parentSpanId"]).to be_nil
    end
  end

  describe "streams still open on close and at exit" do
    before { provider.reply_with(AIFixtures.chat_stream) }

    def now
      Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)
    end

    def exported
      ingest.requests.select { |r| r.path == "/v1/otlp/traces" }.flat_map do |request|
        JSON.parse(request.body)["resourceSpans"][0]["scopeSpans"][0]["spans"]
      end
    end

    it "close exports them with what was received, ended at the last event" do
      events = client.chat.completions.stream_raw(ask).to_enum
      events.next
      events.next
      last = now
      sleep 0.05
      unread = client.chat.completions.stream(ask)

      Logtide.close

      expect(exported.size).to eq(2)
      first = exported.first
      expect(failed?(first)).to be(false)
      expect(content(first, "output.messages").first["parts"].first["content"]).to eq("hel")
      expect(first["endTimeUnixNano"].to_i).to be <= last
      expect { unread.close }.not_to raise_error
      expect(exported.size).to eq(2)
    end

    it "an enumerator closed long after ends at its last event" do
      stream = client.chat.completions.stream_raw(ask)
      stream.to_enum.next
      last = now
      sleep 0.05
      stream.close

      expect(span["endTimeUnixNano"].to_i).to be <= last
    end

    [["with Logtide.close", "Logtide.close"], ["without closing anything", ""]].each do |name, closing|
      it "at process end, #{name}" do
        script = <<~RUBY
          require "logtide"
          require "openai"
          Logtide.init(api_url: ARGV[0], api_key: "lp_k", service: "x", flush_interval: 60)
          client = Logtide.wrap_openai(OpenAI::Client.new(api_key: "k", base_url: ARGV[1], max_retries: 0))
          $events = client.chat.completions.stream_raw(model: "m", messages: [{ role: :user, content: "hi" }]).to_enum
          $events.next
          #{closing}
        RUBY
        lib = File.expand_path("../../lib", __dir__)

        ok = system(RbConfig.ruby, "-I", lib, "-e", script, ingest.base_url, "#{provider.url}/v1")

        expect(ok).to be(true)
        expect(exported.map { |s| s["name"] }).to eq(["chat m"])
      end
    end

    it "left by throw" do
      # rubocop:disable-next Lint/UnreachableLoop
      catch(:enough) { client.chat.completions.stream_raw(ask).each { throw :enough } }

      expect(failed?(span)).to be(false)
      expect(attrs(span)["gen_ai.response.id"]).to eq("chatcmpl-1")
    end

    it "in a thread that is killed" do
      reading = Thread::Queue.new
      wrapped = client
      worker = Thread.new do
        wrapped.chat.completions.stream_raw(ask).each do
          reading << true
          sleep
        end
      end
      reading.pop
      worker.kill.join

      expect(failed?(span)).to be(false)
      expect(attrs(span)["gen_ai.response.id"]).to eq("chatcmpl-1")
    end
  end

  it "iterations in message_start do not override the final count" do
    usage = { input_tokens: 10, output_tokens: 50, iterations: nil }
    stream = AIFixtures.message_stream(usage: usage.compact)
    stream[:sse].first.last[:message][:usage][:iterations] = [{ type: "message", input_tokens: 10, output_tokens: 1 }]
    provider.reply_with(stream)

    claude.messages.stream_raw(claude_ask).to_a

    expect(attrs(span)).to include("gen_ai.usage.output_tokens" => 50, "gen_ai.usage.input_tokens" => 10)
  end

  describe "unusual values drop at most themselves" do
    it "in request content" do
      provider.reply_with(json: AIFixtures.chat)
      odd = [{ type: "image_url", image_url: "not-a-hash" }, { type: %w[text null], text: "a" },
             { type: "text", text: "kept" }]

      client.chat.completions.create(model: "gpt-test", messages: [{ role: :user, content: odd },
                                                                   { role: :assistant, tool_calls: ["odd"] },
                                                                   { role: :user, content: "also kept" }])

      expect(content(span, "input.messages").to_s).to include("kept", "also kept")
      expect(content(span, "output.messages").to_s).to include("hi")
    end

    it "in usage and answers" do
      usage = { prompt_tokens: 5, completion_tokens: ["?"], total_tokens: 1, prompt_tokens_details: "odd" }
      provider.reply_with(json: AIFixtures.chat(usage: usage))

      client.chat.completions.create(ask)

      expect(attrs(span)).to include("gen_ai.usage.input_tokens" => 5, "gen_ai.response.id" => "chatcmpl-1")
      expect(content(span, "output.messages").to_s).to include("hi")
    end
  end

  describe "SDK not initialised" do
    before do
      Logtide.close
      Logtide.reset!
    end

    it "Anthropic message thread, tool runner and streams behave as unwrapped" do
      provider.reply_with({ json: AIFixtures.message }, AIFixtures.message_stream, *turns,
                          AIFixtures.message_stream)
      thread = claude.beta.messages.thread(claude_ask.except(:messages))

      expect(thread.send_message({ role: :user, content: "a" }).id).to eq("msg_1")
      expect(thread.stream({ role: :user, content: "b" }).accumulated_text).to eq("hi")
      runner = claude.beta.messages.tool_runner(claude_ask.merge(tools: [Weather.new]))
      expect { |block| runner.each_message(&block) }.to yield_control.twice
      expect(claude.messages.stream(claude_ask).accumulated_text).to eq("hi")
      expect(ingest.requests).to be_empty
    end
  end
end
