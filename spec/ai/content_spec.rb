# frozen_string_literal: true

AI_MARK = "XMARKERX"

RSpec.describe "ai content" do
  include_context "with ai"

  let(:tools) { [{ type: :function, function: { name: "weather", parameters: { type: "object" } } }] }

  def marked_history
    [{ role: :system, content: "system #{AI_MARK}" },
     { role: :user, content: "question #{AI_MARK}" },
     { role: :assistant, tool_calls: [AIFixtures.chat_tool_call(arguments: %({"q":"#{AI_MARK}"}))] },
     { role: :tool, tool_call_id: "call_1", content: "result #{AI_MARK}" }]
  end

  describe "A06 tool calls" do
    it "OpenAI chat, plain and streamed" do
      first = AIFixtures.chat_tool_call(arguments: "").merge(index: 0)
      streamed = [AIFixtures.chunk({ role: "assistant", tool_calls: [first] }),
                  AIFixtures.chunk({ tool_calls: [{ index: 0, function: { arguments: '{"city":"Rome"}' } }] }),
                  AIFixtures.chunk({}, finish: "tool_calls"), [nil, "[DONE]"]]
      calls = [AIFixtures.chat_tool_call]
      provider.reply_with({ json: AIFixtures.chat(content: nil, tool_calls: calls, finish: "tool_calls") },
                          { sse: streamed })
      client = Logtide.wrap_openai(openai, capture_content: true)

      client.chat.completions.create(ask.merge(tools: tools))
      client.chat.completions.stream_raw(ask.merge(tools: tools)).to_a

      expect(spans.size).to eq(2)
      spans.each do |s|
        expect(content(s, "output.messages").first["parts"]).to eq(
          [{ "type" => "tool_call", "id" => "call_1", "name" => "weather", "arguments" => { "city" => "Rome" } }]
        )
        expect(attrs(s)["gen_ai.response.finish_reasons"]).to eq(["tool_calls"])
      end
    end

    it "Anthropic, plain and streamed" do
      provider.reply_with({ json: AIFixtures.message(content: [AIFixtures.tool_use], stop: "tool_use") },
                          AIFixtures.message_stream(content: [AIFixtures.tool_use], stop: "tool_use"))
      client = Logtide.wrap_anthropic(anthropic, capture_content: true)

      client.messages.create(claude_ask)
      client.messages.stream_raw(claude_ask).to_a

      spans.each do |s|
        expect(content(s, "output.messages").first["parts"]).to eq(
          [{ "type" => "tool_call", "id" => "toolu_1", "name" => "weather", "arguments" => { "city" => "Rome" } }]
        )
      end
    end

    it "OpenAI responses function calls" do
      call = { type: "function_call", id: "fc_1", call_id: "call_1", name: "weather",
               arguments: '{"city":"Rome"}', status: "completed" }
      provider.reply_with(json: AIFixtures.response(output: [call]))

      Logtide.wrap_openai(openai, capture_content: true).responses.create(model: "gpt-test", input: "x")

      expect(content(span, "output.messages").first["parts"].first).to include("name" => "weather")
    end

    it "a tool run by the application is a manual internal span" do
      Logtide.start_ai_call(operation: "execute_tool", tool_name: "weather", capture_content: true,
                            tool_arguments: { city: "Rome" })
             .record_response(tool_result: { temp: 21 }).finish
      Logtide.start_ai_call(operation: "execute_tool", tool_name: "weather", tool_arguments: AI_MARK)
             .record_response(tool_result: AI_MARK).finish

      with, without = spans
      expect(with).to include("name" => "execute_tool weather", "kind" => 1)
      expect(attrs(with)).to include("gen_ai.operation.name" => "execute_tool", "gen_ai.tool.name" => "weather")
      expect(content(with, "tool.call.arguments")).to eq("city" => "Rome")
      expect(content(with, "tool.call.result")).to eq("temp" => 21)
      expect(attrs(without).keys.grep(/arguments|result/)).to be_empty
      expect(export).not_to include(AI_MARK)
    end
  end

  describe "A08 content off: the marker appears nowhere in the export" do
    it "prompts, answers, tool arguments and results, both providers, plain and streamed" do
      provider.reply_with(
        { json: AIFixtures.chat(content: AI_MARK,
                                tool_calls: [AIFixtures.chat_tool_call(arguments: %({"q":"#{AI_MARK}"}))]) },
        AIFixtures.chat_stream(texts: [AI_MARK]),
        { json: AIFixtures.response(text: AI_MARK) },
        { json: AIFixtures.message(content: [{ type: "text", text: AI_MARK },
                                             AIFixtures.tool_use(input: { q: AI_MARK })]) },
        AIFixtures.message_stream(content: [{ type: "text", text: AI_MARK },
                                            AIFixtures.tool_use(input: { q: AI_MARK })])
      )
      client = Logtide.wrap_openai(openai)
      claude = Logtide.wrap_anthropic(anthropic)

      client.chat.completions.create(model: "gpt-test", messages: marked_history)
      client.chat.completions.stream_raw(model: "gpt-test", messages: marked_history).to_a
      client.responses.create(model: "gpt-test", input: AI_MARK, instructions: AI_MARK)
      claude.messages.create(claude_ask.merge(system: AI_MARK, messages: [{ role: :user, content: AI_MARK }]))
      claude.messages.stream(claude_ask.merge(system: AI_MARK)).accumulated_message

      expect(spans.size).to eq(5)
      expect(export).not_to include(AI_MARK)
    end

    it "provider error messages, plain and midway through a stream" do
      broken = AIFixtures.failing(AIFixtures.message_stream, keep: 2, message: AI_MARK)
      provider.reply_with(AIFixtures.error(400, AI_MARK), broken,
                          AIFixtures.failing(AIFixtures.chat_stream, keep: 1, message: AI_MARK, openai: true),
                          { json: AIFixtures.response(status: "failed", output: [],
                                                      extra: { error: { code: AI_MARK, message: AI_MARK } }) })
      client = Logtide.wrap_openai(openai)
      claude = Logtide.wrap_anthropic(anthropic)

      expect { claude.messages.create(claude_ask) }.to raise_error(/#{AI_MARK}/o)
      expect { claude.messages.stream(claude_ask).until_done }.to raise_error(Anthropic::Errors::APIError)
      expect { client.chat.completions.stream_raw(ask).to_a }.to raise_error(OpenAI::Errors::APIError)
      client.responses.create(model: "gpt-test", input: "x")

      expect(spans.map { |s| failed?(s) }).to eq([true, true, true, true])
      expect(export).not_to include(AI_MARK)
    end

    it "a manual call" do
      call = Logtide.start_ai_call(model: "m", input_messages: [{ role: "user", parts: [AI_MARK] }],
                                   system_instructions: AI_MARK)
      call.record_response(output_messages: [{ role: "assistant", content: AI_MARK }])
      call.record_error(RuntimeError.new(AI_MARK))
      call.finish

      expect(export).not_to include(AI_MARK)
    end
  end

  describe "A09 content on" do
    let(:png) { "iVBORw0KGgo" * 40 }

    it "messages in the OpenTelemetry shape, files replaced by type and size, URLs removed" do
      provider.reply_with(json: AIFixtures.chat)
      image = { type: :image_url, image_url: { url: "data:image/png;base64,#{png}" } }
      remote = { type: :image_url, image_url: { url: "https://x.test/a.png?token=abc" } }

      Logtide.wrap_openai(openai, capture_content: true).chat.completions.create(
        model: "gpt-test",
        messages: [{ role: :system, content: "be brief" },
                   { role: :user, content: [{ type: :text, text: "see https://x.test/p?q=1" }, image, remote] }]
      )

      input = content(span, "input.messages")
      expect(input.first).to eq("role" => "system", "parts" => [{ "type" => "text", "content" => "be brief" }])
      expect(input.last["parts"]).to eq(
        [{ "type" => "text", "content" => "see https://x.test/p?q=1" },
         { "type" => "blob", "modality" => "image", "mime_type" => "image/png", "size" => 330 },
         { "type" => "uri", "modality" => "image" }]
      )
      expect(content(span, "output.messages")).to eq(
        [{ "role" => "assistant", "parts" => [{ "type" => "text", "content" => "hi" }], "finish_reason" => "stop" }]
      )
      expect(export).not_to include("iVBORw0KGgoiVBOR", "token=abc")
    end

    it "Anthropic system instructions, and files nested in tool results" do
      provider.reply_with(json: AIFixtures.message)
      source = { type: :base64, media_type: "image/png", data: png }
      nested = { files: [{ type: "image", data: png, mimeType: "image/png" },
                         { type: "resource_link", uri: "https://x.test/?token=abc" }],
                 note: "see https://x.test/kept" }.to_json

      Logtide.wrap_anthropic(anthropic, capture_content: true).messages.create(
        claude_ask.merge(system: "be brief", messages: [
                           { role: :user, content: [
                             { type: :tool_result, tool_use_id: "t", content: [{ type: :image, source: source }] },
                             { type: :tool_result, tool_use_id: "u", content: nested },
                             { type: :document, source: { type: :url, url: "https://x.test/d.pdf?token=abc" } }
                           ] }
                         ])
      )

      expect(content(span, "system_instructions")).to eq([{ "type" => "text", "content" => "be brief" }])
      parts = content(span, "input.messages").first["parts"]
      expect(parts[0]["response"]).to eq(
        [{ "type" => "blob", "modality" => "image", "mime_type" => "image/png", "size" => 330 }]
      )
      expect(parts[2]).to eq("type" => "uri", "modality" => "document")
      expect(parts[1]["response"]).to include("https://x.test/kept")
      expect(export).not_to include("iVBORw0KGgoiVBOR", "token=abc")
    end

    it "manual content loses files and links at any depth" do
      nested = [{ type: "blob", modality: "image", content: png },
                { more: [{ type: "uri", modality: "image", uri: "https://x.test/?token=abc" }] },
                { type: "image_url", image_url: { url: "https://x.test/?token=abc" } },
                { raw: "\xFF\xFE".b * 10, io: StringIO.new("token=abc"), big: png }]
      Logtide.start_ai_call(model: "m", capture_content: true,
                            input_messages: [{ role: "tool", parts: [
                              { type: "tool_call_response", id: "1", response: nested }
                            ] }]).finish
      Logtide.start_ai_call(operation: "execute_tool", tool_name: "f", capture_content: true)
             .record_response(tool_result: { images: nested }).finish

      expect(export).not_to include("iVBORw0KGgoiVBOR", "token=abc")
      expect(spans.size).to eq(2)
    end

    it "stays under the size limit, drops the oldest messages first and stays JSON" do
      provider.reply_with(json: AIFixtures.chat(content: "a" * 30_000))
      history = (1..40).map { |i| { role: :user, content: "message #{i} #{"x" * 1000}" } }

      Logtide.wrap_openai(openai, capture_content: true)
             .chat.completions.create(model: "gpt-test", messages: history)

      %w[input.messages output.messages].each do |key|
        expect(attrs(span)["gen_ai.#{key}"].length).to be <= 10_240
      end
      input = content(span, "input.messages")
      expect(input.first["parts"].first["content"]).to include("earlier messages omitted")
      expect(input.last["parts"].first["content"]).to start_with("message 40 ")
    end

    it "keeps links written in text and in tool arguments" do
      link = "https://x.test/page?q=1"
      call = Logtide.start_ai_call(operation: "execute_tool", tool_name: "f", capture_content: true,
                                   tool_arguments: { type: "url", url: link })
      call.record_response(tool_result: { url: link, note: "read #{link}" }).finish

      expect(content(span, "tool.call.arguments")).to eq("type" => "url", "url" => link)
      expect(content(span, "tool.call.result")).to eq("url" => link, "note" => "read #{link}")
    end

    it "records the error message with content on" do
      provider.reply_with(AIFixtures.error(400, "the prompt was rejected"))

      expect do
        Logtide.wrap_anthropic(anthropic, capture_content: true).messages.create(claude_ask)
      end.to raise_error(Anthropic::Errors::BadRequestError)

      expect(span["status"]["message"]).to include("the prompt was rejected")
    end
  end

  describe "A14 manual helper" do
    it "gives up the oldest open calls beyond 1000, without exporting them" do
      calls = (0..1000).map { |i| Logtide.start_ai_call(model: "m#{i}") }
      calls.each(&:finish)

      names = spans.map { |s| s["name"] }
      expect(names.size).to eq(1000)
      expect(names).not_to include("chat m0")
    end

    it "records a call to any provider; finish is idempotent" do
      call = Logtide.start_ai_call(provider: "mistral", model: "mistral-large", conversation_id: "c1")
      call.record_usage(input_tokens: 5, output_tokens: 2)
      call.record_response(model: "mistral-large-2", id: "r1", finish_reasons: ["stop"])
      call.finish
      call.record_usage(input_tokens: 99)
      call.finish

      expect(span).to include("name" => "chat mistral-large", "kind" => 3)
      expect(attrs(span)).to include(
        "gen_ai.provider.name" => "mistral", "gen_ai.conversation.id" => "c1",
        "gen_ai.usage.input_tokens" => 5, "gen_ai.response.model" => "mistral-large-2"
      )
    end

    it "with a block, finishes and records what was raised" do
      expect { Logtide.start_ai_call(model: "m") { |_call| raise KeyError, "nope" } }.to raise_error(KeyError)
      expect(Logtide.start_ai_call(model: "m") { 42 }).to eq(42)

      expect(spans.map { |s| failed?(s) }).to eq([true, false])
      expect(attrs(spans.first)["error.type"]).to eq("KeyError")
    end

    it "takes an OpenTelemetry context or a given scope as parent" do
      scope = Logtide::Scope.new.set_trace_context("a" * 32, "b" * 16, sampled: true)
      Logtide.start_ai_call(model: "m", scope: scope).finish

      expect(span).to include("traceId" => "a" * 32, "parentSpanId" => "b" * 16)
    end
  end
end
