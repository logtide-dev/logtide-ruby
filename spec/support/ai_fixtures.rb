# frozen_string_literal: true

# Provider answers in their wire shape, as the fake server sends them.
module AIFixtures
  module_function

  def chat(content: "hi", tool_calls: nil, finish: "stop", usage: nil, model: "gpt-test-1")
    message = { role: "assistant", content: content }
    message[:tool_calls] = tool_calls if tool_calls
    { id: "chatcmpl-1", object: "chat.completion", created: 1, model: model,
      choices: [{ index: 0, message: message, finish_reason: finish, logprobs: nil }],
      usage: usage || { prompt_tokens: 11, completion_tokens: 3, total_tokens: 14 } }
  end

  def chat_tool_call(arguments: '{"city":"Rome"}', name: "weather", id: "call_1")
    { id: id, type: "function", function: { name: name, arguments: arguments } }
  end

  def chunk(delta, finish: nil, usage: nil)
    out = { id: "chatcmpl-1", object: "chat.completion.chunk", created: 1, model: "gpt-test-1",
            choices: delta ? [{ index: 0, delta: delta, finish_reason: finish }] : [] }
    out[:usage] = usage if usage
    [nil, out]
  end

  def chat_stream(texts: %w[hel lo], usage: nil)
    events = [chunk({ role: "assistant", content: "" })]
    events += texts.map { |text| chunk({ content: text }) }
    events << chunk({}, finish: "stop")
    events << chunk(nil, usage: usage) if usage
    events << [nil, "[DONE]"]
    { sse: events }
  end

  def response(text: "hi", status: "completed", output: nil, extra: {})
    output ||= [{ type: "message", id: "msg_1", status: "completed", role: "assistant",
                  content: [{ type: "output_text", text: text, annotations: [] }] }]
    { id: "resp_1", object: "response", created_at: 1, model: "gpt-test-1", status: status, output: output,
      parallel_tool_calls: true, tool_choice: "auto", tools: [], error: nil, incomplete_details: nil,
      usage: { input_tokens: 20, output_tokens: 5, total_tokens: 25,
               input_tokens_details: { cached_tokens: 8 },
               output_tokens_details: { reasoning_tokens: 0 } } }.merge(extra)
  end

  def response_stream(text: "hi", final: nil)
    item = { type: "message", id: "msg_1", status: "in_progress", role: "assistant", content: [] }
    part = { type: "output_text", text: "", annotations: [] }
    events = [
      { type: "response.created", response: response(output: [], status: "in_progress").merge(usage: nil) },
      { type: "response.output_item.added", output_index: 0, item: item },
      { type: "response.content_part.added", output_index: 0, content_index: 0, item_id: "msg_1", part: part },
      { type: "response.output_text.delta", output_index: 0, content_index: 0, item_id: "msg_1", delta: text,
        logprobs: [] },
      { type: "response.completed", response: final || response(text: text) }
    ]
    { sse: events.each_with_index.map { |event, i| [event[:type], event.merge(sequence_number: i)] } }
  end

  def embeddings
    { object: "list", model: "embed-test", usage: { prompt_tokens: 7, total_tokens: 7 },
      data: [{ object: "embedding", index: 0, embedding: [0.25, 0.5] }] }
  end

  def message(content: nil, stop: "end_turn", usage: nil, id: "msg_1")
    { id: id, type: "message", role: "assistant", model: "claude-test-1",
      content: content || [{ type: "text", text: "hi" }], stop_reason: stop, stop_sequence: nil,
      usage: usage || { input_tokens: 10, output_tokens: 4 } }
  end

  def tool_use(input: { city: "Rome" }, name: "weather", id: "toolu_1")
    { type: "tool_use", id: id, name: name, input: input }
  end

  # The event stream of the same message.
  def message_stream(content: nil, stop: "end_turn", usage: nil, id: "msg_1")
    full = message(content: content, stop: stop, usage: usage, id: id)
    final_usage = full[:usage]
    start = full.merge(content: [], stop_reason: nil, usage: final_usage.merge(output_tokens: 1))
    events = [{ type: "message_start", message: start }]
    full[:content].each_with_index { |block, index| events.concat(block_events(block, index)) }
    events << { type: "message_delta", delta: { stop_reason: stop, stop_sequence: nil },
                usage: { output_tokens: final_usage[:output_tokens] } }
    events << { type: "message_stop" }
    { sse: events.map { |event| [event[:type], event] } }
  end

  def block_events(block, index)
    empty, delta =
      if block[:type] == "tool_use"
        [block.merge(input: {}), { type: "input_json_delta", partial_json: JSON.generate(block[:input]) }]
      else
        [block.merge(text: ""), { type: "text_delta", text: block[:text] }]
      end
    [{ type: "content_block_start", index: index, content_block: empty },
     { type: "content_block_delta", index: index, delta: delta },
     { type: "content_block_stop", index: index }]
  end

  def error(status, message = "bad request")
    { status: status, json: { type: "error", error: { type: "invalid_request_error", message: message } } }
  end

  # The first `keep` events of a stream, then a provider error event.
  def failing(stream, keep:, message: "overloaded", openai: false)
    body = { error: { type: "overloaded_error", message: message } }
    failure = openai ? [nil, body] : ["error", body.merge(type: "error")]
    { sse: stream[:sse].first(keep) + [failure] }
  end
end
