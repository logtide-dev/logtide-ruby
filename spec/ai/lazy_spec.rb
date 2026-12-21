# frozen_string_literal: true

RSpec.describe "ai conversations and lazy helpers" do
  include_context "with ai"

  let(:client) { Logtide.wrap_openai(openai) }
  let(:claude) { Logtide.wrap_anthropic(anthropic) }

  def conversations
    spans.map { |s| attrs(s)["gen_ai.conversation.id"] }
  end

  describe "conversation id across concurrent calls" do
    before { provider.reply_with(json: AIFixtures.chat) }

    it "threads and fibers keep their own, and inherit it" do
      wrapped = client
      threads = (1..4).map do |i|
        Thread.new do
          Logtide.with_conversation("thread-#{i}") do
            sleep 0.01
            Thread.new { wrapped.chat.completions.create(ask.merge(model: "thread-#{i}")) }.join
          end
        end
      end
      threads.each(&:join)
      fibers = (1..2).map do |i|
        Fiber.new do
          Logtide.with_conversation("fiber-#{i}") do
            Fiber.yield
            wrapped.chat.completions.create(ask.merge(model: "fiber-#{i}"))
          end
        end
      end
      fibers.each(&:resume)
      fibers.each(&:resume)
      wrapped.chat.completions.create(ask.merge(model: "none"))

      spans.each do |s|
        model = attrs(s)["gen_ai.request.model"]
        expect(attrs(s)["gen_ai.conversation.id"]).to eq(model == "none" ? nil : model)
      end
      expect(spans.size).to eq(7)
    end

    it "manual id, then with_conversation, then the wrapper option, then the request" do
      provider.reply_with(json: AIFixtures.response)
      optioned = Logtide.wrap_openai(openai, conversation_id: "option")
      ask = { model: "gpt-test", input: "x", conversation: "conv_req" }

      Logtide.with_conversation("block") do
        Logtide.start_ai_call(model: "m", conversation_id: "manual").finish
        optioned.responses.create(ask)
      end
      optioned.responses.create(ask)
      client.responses.create(ask)

      expect(conversations).to eq(%w[manual block option conv_req])
    end

    it "is captured when the stream is asked for, not when it is read" do
      provider.reply_with(AIFixtures.chat_stream)
      stream = Logtide.with_conversation("c") { Logtide.start_span("turn") { client.chat.completions.stream_raw(ask) } }
      stream.to_a

      call = spans.find { |s| s["name"] == "chat gpt-test" }
      turn = spans.find { |s| s["name"] == "turn" }
      expect(attrs(call)["gen_ai.conversation.id"]).to eq("c")
      expect(call["parentSpanId"]).to eq(turn["spanId"])
    end
  end

  describe "lazy helpers" do
    before do
      stub_const("WeatherInput", Class.new(Anthropic::BaseModel) { required :city, String })
      stub_const("Weather", Class.new(Anthropic::BaseTool) do
        input_schema WeatherInput

        def call(_input) = "sunny"
      end)
    end

    let(:runner_ask) { claude_ask.merge(tools: [Weather.new]) }
    let(:turns) do
      tool = AIFixtures.tool_use
      use = AIFixtures.message(content: [tool], stop: "tool_use")
      { plain: [{ json: use }, { json: AIFixtures.message(id: "msg_2") }],
        stream: [AIFixtures.message_stream(content: [tool], stop: "tool_use"), AIFixtures.message_stream(id: "msg_2")] }
    end

    # builds the runner inside a span and a conversation, runs it outside both
    def made_inside(&block)
      Logtide.with_conversation("conv") { Logtide.start_span("agent", &->(_) { block.call }) }
    end

    def expect_two_calls_of_agent
      agent = spans.find { |s| s["name"] == "agent" }
      calls = spans - [agent]
      expect(calls.size).to eq(2)
      expect(provider.requests.size).to eq(2)
      expect(calls.map { |s| attrs(s)["gen_ai.conversation.id"] }).to eq(%w[conv conv])
      expect(calls.map { |s| s["parentSpanId"] }).to eq([agent["spanId"]] * 2)
    end

    {
      "next_message" => [:plain, ->(r) { 2.times { r.next_message } }],
      "each_message" => [:plain, ->(r) { r.each_message { nil } }],
      "each_streaming" => [:stream, ->(r) { r.each_streaming { |s| s.text.to_a } }],
      "run_until_finished" => [:stream, lambda(&:run_until_finished)]
    }.each do |name, (kind, run)|
      [true, false].each do |threaded|
        it "tool_runner #{name}#{" without a thread" unless threaded}: one span per request" do
          provider.reply_with(*turns[kind])
          params = threaded ? runner_ask : runner_ask.merge(thread: false)
          runner = made_inside { claude.beta.messages.tool_runner(params) }

          run.call(runner)

          expect_two_calls_of_agent
        end

        it "tool_runner #{name}#{" without a thread" unless threaded}: provider error" do
          provider.reply_with(AIFixtures.error(400))
          params = threaded ? runner_ask : runner_ask.merge(thread: false)
          runner = made_inside { claude.beta.messages.tool_runner(params) }

          expect { run.call(runner) }.to raise_error(Anthropic::Errors::BadRequestError)

          call = spans.find { |s| s["name"] != "agent" }
          expect(spans.size).to eq(2)
          expect(failed?(call)).to be(true)
          expect(attrs(call)["gen_ai.conversation.id"]).to eq("conv")
        end
      end
    end

    it "a call made by the application between turns does not inherit the runner's context" do
      provider.reply_with(turns[:plain][0], { json: AIFixtures.message }, turns[:plain][1])
      runner = made_inside { claude.beta.messages.tool_runner(runner_ask) }
      first = true
      runner.each_message do
        claude.messages.create(claude_ask.merge(model: "mine")) if first
        first = false
      end

      mine = spans.find { |s| s["name"] == "chat mine" }
      expect(attrs(mine)).not_to have_key("gen_ai.conversation.id")
    end

    it "tools run by the runner see its conversation and parent" do
      stub_const("Weather", Class.new(Anthropic::BaseTool) do
        input_schema WeatherInput

        def call(_input)
          Logtide.start_ai_call(operation: "execute_tool", tool_name: "weather").finish
          "sunny"
        end
      end)
      provider.reply_with(*turns[:plain])
      runner = made_inside { claude.beta.messages.tool_runner(claude_ask.merge(tools: [Weather.new])) }

      runner.each_message { nil }

      agent = spans.find { |s| s["name"] == "agent" }
      tool = spans.find { |s| s["name"] == "execute_tool weather" }
      expect(tool).to include("parentSpanId" => agent["spanId"])
      expect(attrs(tool)["gen_ai.conversation.id"]).to eq("conv")
    end

    it "a request the thread replays is counted on the second span" do
      lost = { status: 404, json: { type: "error", error: { type: "not_found_error", message: "gone",
                                                            details: { error_code: "thread_not_found" } } } }
      provider.reply_with({ json: AIFixtures.message }, lost, { json: AIFixtures.message(id: "msg_2") })
      thread = claude.beta.messages.thread(claude_ask.except(:messages))

      thread.send_message({ role: :user, content: "a" })
      thread.send_message({ role: :user, content: "b" })

      expect(spans.map { |s| attrs(s)["http.request.resend_count"] }).to eq([nil, nil, 1])
    end

    it "thread.send_message and thread.stream keep the conversation and parent of the thread" do
      provider.reply_with({ json: AIFixtures.message }, AIFixtures.message_stream(id: "msg_2"))
      made_inside do
        thread = claude.beta.messages.thread(claude_ask.except(:messages))
        thread.send_message({ role: :user, content: "a" })
        thread.stream({ role: :user, content: "b" }).until_done
      end

      expect_two_calls_of_agent
    end

    it "the conversation of the send wins over the thread's, and a fork keeps it" do
      provider.reply_with(json: AIFixtures.message)
      made_inside do
        thread = claude.beta.messages.thread(claude_ask.except(:messages))
        Logtide.with_conversation("later") { thread.send_message({ role: :user, content: "a" }) }
        thread.fork.send_message({ role: :user, content: "b" })
      end

      expect(conversations.compact).to eq(%w[later conv])
    end

    it "thread.tool_runner" do
      provider.reply_with(*turns[:plain])
      thread = claude.beta.messages.thread(runner_ask.except(:tools).merge(tools: [Weather.new]))
      runner = made_inside { thread.tool_runner }

      runner.each_message { nil }

      expect_two_calls_of_agent
    end

    it "thread errors and abandoned streams end their spans" do
      provider.reply_with(AIFixtures.error(400), AIFixtures.message_stream, AIFixtures.message_stream)
      thread = claude.beta.messages.thread(claude_ask.except(:messages))

      expect { thread.send_message({ role: :user, content: "a" }) }.to raise_error(Anthropic::Errors::BadRequestError)
      thread.stream({ role: :user, content: "b" }).first
      thread.stream({ role: :user, content: "c" }).close

      expect(spans.map { |s| failed?(s) }).to eq([true, false, false])
    end

    describe "OpenAI run_tools" do
      let(:run) do
        lambda do |client|
          client.chat.completions.run_tools(
            model: "gpt-test", messages: ask[:messages],
            tools: [{ type: :function, function: { name: "weather", parameters: { type: "object" } } }],
            tool_handlers: { "weather" => ->(_) { "sunny" } }
          )
        end
      end

      before { skip "no run_tools in this openai version" unless openai.chat.completions.respond_to?(:run_tools) }

      it "one span per request, with usage" do
        provider.reply_with(
          { json: AIFixtures.chat(content: nil, tool_calls: [AIFixtures.chat_tool_call],
                                  finish: "tool_calls") }, { json: AIFixtures.chat }
        )

        result = Logtide.with_conversation("conv") { run.call(client) }

        expect(result.choices.first.message.content).to eq("hi")
        expect(conversations).to eq(%w[conv conv])
        expect(spans.map { |s| attrs(s)["gen_ai.usage.input_tokens"] }).to eq([11, 11])
      end

      it "provider error" do
        provider.reply_with(AIFixtures.error(400))

        expect { run.call(client) }.to raise_error(OpenAI::Errors::BadRequestError)
        expect(failed?(span)).to be(true)
      end
    end

    describe "stream helpers" do
      {
        "OpenAI chat.completions.stream" => [
          :openai, ->(c, ask) { c.chat.completions.stream(ask).until_done }, -> { AIFixtures.chat_stream }
        ],
        "OpenAI responses.stream" => [
          :openai, ->(c, _) { c.responses.stream(model: "gpt-test", input: "x").until_done },
          -> { AIFixtures.response_stream }
        ],
        "Anthropic messages.stream" => [
          :claude, ->(c, ask) { c.messages.stream(ask).until_done }, -> { AIFixtures.message_stream }
        ],
        "Anthropic beta.messages.stream" => [
          :claude, ->(c, ask) { c.beta.messages.stream(ask).accumulated_message }, -> { AIFixtures.message_stream }
        ]
      }.each do |name, (who, run, reply)|
        def run_helper(who, run)
          who == :openai ? run.call(client, ask) : run.call(claude, claude_ask)
        end

        it "#{name}: one span with the conversation" do
          provider.reply_with(reply.call)

          Logtide.with_conversation("conv") { run_helper(who, run) }

          expect(conversations).to eq(["conv"])
          expect(attrs(span)).to have_key("gen_ai.usage.input_tokens") unless name.include?("chat")
        end

        it "#{name}: provider error" do
          provider.reply_with(AIFixtures.error(400))

          expect { Logtide.with_conversation("conv") { run_helper(who, run) } }.to raise_error(StandardError, /400/)

          expect(failed?(span)).to be(true)
          expect(conversations).to eq(["conv"])
        end
      end
    end

    it "the parse alias and structured outputs are recorded once" do
      provider.reply_with(json: AIFixtures.message(content: [{ type: "text", text: '{"city":"Rome"}' }]))

      result = claude.messages.parse(claude_ask.merge(output_config: { format: WeatherInput }))

      expect(result.parsed_output.city).to eq("Rome")
      expect(spans.size).to eq(1)
    end
  end
end
