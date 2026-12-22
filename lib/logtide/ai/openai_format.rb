# frozen_string_literal: true

module Logtide
  module AI
    # What to read from the `openai` gem's requests, answers and stream events.
    module OpenAIFormat
      PROVIDER = "openai"
      BASE_CLIENT = "OpenAI::Internal::Transport::BaseClient"
      UTIL = "OpenAI::Internal::Util"
      ENDPOINTS = {
        "chat/completions" => :chat, "completions" => :completion,
        "responses" => :responses, "embeddings" => :embeddings
      }.freeze
      OPERATIONS = { chat: "chat", completion: "text_completion", responses: "chat", embeddings: "embeddings" }.freeze

      module_function

      def endpoint(method, path)
        ENDPOINTS[path] if method == :post
      end

      def operation(endpoint)
        OPERATIONS.fetch(endpoint)
      end

      # The provider's own conversation id in the request.
      def conversation_id(body)
        found = body[:conversation] || body["conversation"]
        found.respond_to?(:to_h) && !found.is_a?(String) ? Plain.plain(found)["id"] : found
      end

      def request_content(endpoint, body)
        case endpoint
        when :chat then { input_messages: each_safely(body["messages"]) { |message| chat_message(message) } }
        when :completion then { input_messages: prompt(body["prompt"]) }
        when :responses then responses_request(body)
        else {} # the input of an embedding is never recorded
        end
      end

      def prompt(value)
        parts = Array(value).flat_map { |text| Content.text_parts(text) }
        [{ "role" => "user", "parts" => parts }]
      end

      def responses_request(body)
        input = body["input"]
        messages = input.is_a?(String) ? prompt(input) : each_safely(input) { |item| item(item) }
        out = { input_messages: messages }
        out[:system_instructions] = Content.text_parts(body["instructions"]) if body["instructions"]
        out
      end

      def response(call, endpoint, data)
        case endpoint
        when :responses then responses_response(call, data)
        when :embeddings
          call.record_usage(input_tokens: data.dig("usage", "prompt_tokens"))
          call.record_response(model: data["model"])
        else chat_response(call, data)
        end
      end

      def chat_response(call, data)
        usage = hash(data["usage"])
        details = hash(usage["prompt_tokens_details"])
        call.record_usage(input_tokens: usage["prompt_tokens"], output_tokens: usage["completion_tokens"],
                          cache_read_input_tokens: details["cached_tokens"],
                          cache_write_input_tokens: details["cache_write_tokens"])
        choices = list(data["choices"])
        call.record_response(model: data["model"], id: data["id"],
                             finish_reasons: choices.map { |choice| choice["finish_reason"] },
                             output_messages: call.capture_content? ? outputs(choices) : nil)
      end

      def outputs(choices)
        each_safely(choices) do |choice|
          message = choice["message"] || (choice["text"] && { "content" => choice["text"] })
          next unless message

          out = chat_message({ "role" => "assistant" }.merge(message.compact))
          next if out["parts"].empty?

          out.merge({ "finish_reason" => choice["finish_reason"] }.compact)
        end
      end

      def responses_response(call, data)
        usage = hash(data["usage"])
        details = hash(usage["input_tokens_details"])
        call.record_usage(input_tokens: usage["input_tokens"], output_tokens: usage["output_tokens"],
                          cache_read_input_tokens: details["cached_tokens"],
                          cache_write_input_tokens: details["cache_write_tokens"])
        reason = finish_reason(data)
        call.record_response(model: data["model"], id: data["id"], finish_reasons: [reason],
                             output_messages: call.capture_content? ? answer(data, reason) : nil)
        failure(call, data) if data["status"] == "failed" || data["error"]
      end

      # The API has no finish reason: an incomplete answer says why, a finished one that it is.
      def finish_reason(data)
        case data["status"]
        when "incomplete" then data.dig("incomplete_details", "reason") || "incomplete"
        when "completed" then "completed"
        end
      end

      def answer(data, reason)
        parts = each_safely(data["output"]) { |entry| item(entry)["parts"] }.flatten(1)
        return [] if parts.empty?

        [{ "role" => "assistant", "parts" => parts, "finish_reason" => reason }.compact]
      end

      # A failure reported inside a successful answer. Only something that looks
      # like a code is recorded as one: anything else could be free text.
      def failure(call, data)
        code = data.dig("error", "code")
        type = code.is_a?(String) && code.match?(/\A[a-z0-9_]{1,64}\z/) ? code : "response_failed"
        message = data.dig("error", "message")
        details = call.capture_content? && message ? { "exception.message" => Content.text(message) } : {}
        call.fail_with(type, details)
      end

      def list(value)
        value.is_a?(Array) ? value.compact : []
      end

      # A value of an unexpected shape is left out, not the ones around it.
      def each_safely(value)
        list(value).filter_map { |entry| Safe.run { yield entry } }
      end

      def hash(value)
        value.is_a?(Hash) ? value : {}
      end

      def parts(content)
        content.is_a?(String) ? Content.text_parts(content) : each_safely(content) { |block| part(block) }.flatten(1)
      end

      # A content part of the chat completions or responses API.
      def part(block)
        case block["type"]
        when "text", "input_text", "output_text" then Content.text_parts(block["text"])
        when "refusal" then Content.text_parts(block["refusal"])
        when "image_url" then [Content.url_part("image", block.dig("image_url", "url"))]
        when "input_image" then [image(block["image_url"])]
        when "input_audio"
          [Content.blob("audio", "audio/#{block.dig("input_audio", "format")}", block.dig("input_audio", "data"))]
        when "file", "input_file" then [file(block)]
        else [{ "type" => block["type"].to_s }]
        end
      end

      def image(url)
        url ? Content.url_part("image", url) : { "type" => "file", "modality" => "image" }
      end

      def file(block)
        data = block.dig("file", "file_data") || block["file_data"]
        return { "type" => block["file_url"] ? "uri" : "file", "modality" => "file" } unless data.is_a?(String)

        data.start_with?("data:") ? Content.url_part("file", data) : Content.blob("file", nil, data)
      end

      def chat_message(message)
        role = message["role"].to_s
        if %w[tool function].include?(role)
          content = message["content"]
          content = parts(content) if content.is_a?(Array)
          return { "role" => role, "parts" => [Content.tool_response(message["tool_call_id"] || message["name"],
                                                                     content)] }
        end

        out = parts(message["content"]) + Content.text_parts(message["refusal"])
        out.concat(audio(message["audio"])) if message["audio"]
        { "role" => role, "parts" => out + tool_calls(message) }
      end

      def tool_calls(message)
        calls = each_safely(message["tool_calls"]) do |call|
          function = hash(call["function"] || call["custom"])
          Content.tool_call(call["id"], function["name"], function["arguments"] || function["input"])
        end
        legacy = message["function_call"]
        legacy ? calls << Content.tool_call(nil, legacy["name"], legacy["arguments"]) : calls
      end

      def audio(value)
        return [{ "type" => "file", "modality" => "audio" }] unless value["data"]

        [Content.blob("audio", nil, value["data"])] + Content.text_parts(value["transcript"])
      end

      # An item of the responses API input or output.
      def item(entry)
        case entry["type"]
        when nil, "message" then { "role" => entry["role"].to_s, "parts" => parts(entry["content"]) }
        when "function_call", "custom_tool_call"
          arguments = entry["arguments"] || entry["input"]
          { "role" => "assistant", "parts" => [Content.tool_call(entry["call_id"], entry["name"], arguments)] }
        when "function_call_output", "custom_tool_call_output"
          output = entry["output"]
          output = parts(output) if output.is_a?(Array)
          { "role" => "tool", "parts" => [Content.tool_response(entry["call_id"], output)] }
        when "reasoning" then reasoning(entry)
        else
          # other tools and references: only their kind
          { "role" => "assistant", "parts" => [{ "type" => entry["type"].to_s }] }
        end
      end

      def reasoning(entry)
        summaries = list(entry["summary"]).filter_map { |s| s["text"] }
        { "role" => "assistant", "parts" => summaries.map { |text| { "type" => "reasoning", "content" => text } } }
      end

      def accumulator(endpoint, capture)
        endpoint == :responses ? ResponsesStream.new(capture) : ChatStream.new(capture)
      end

      # Collects chat (and legacy completion) chunks into the shape of an answer.
      class ChatStream
        def initialize(capture)
          @capture = capture
          @data = {}
          @choices = {}
        end

        def add(chunk)
          %w[id model usage].each { |key| @data[key] = chunk[key] if chunk[key] }
          OpenAIFormat.list(chunk["choices"]).each { |choice| add_choice(choice) }
        end

        def result
          @data.merge("choices" => @choices.sort.map(&:last))
        end

        private

        def add_choice(chunk)
          choice = (@choices[chunk["index"].to_i] ||= { "message" => {} })
          choice["finish_reason"] = chunk["finish_reason"] if chunk["finish_reason"]
          return unless @capture

          message = choice["message"]
          append(message, "content", chunk["text"])
          delta = chunk["delta"] || {}
          append(message, "content", delta["content"])
          append(message, "refusal", delta["refusal"])
          OpenAIFormat.list(delta["tool_calls"]).each { |call| add_tool_call(message, call) }
        end

        def append(hash, key, text)
          (hash[key] ||= +"") << text if text.is_a?(String)
        end

        def add_tool_call(message, delta)
          calls = (message["tool_calls"] ||= [])
          index = delta["index"].to_i
          call = calls.find { |c| c["index"] == index }
          calls << (call = { "index" => index, "function" => {} }) unless call
          call["id"] = delta["id"] if delta["id"]
          call["function"]["name"] = delta.dig("function", "name") if delta.dig("function", "name")
          append(call["function"], "arguments", delta.dig("function", "arguments"))
        end
      end

      # Keeps the latest response object of a responses stream and, with content
      # on, the output built so far for streams that do not finish.
      class ResponsesStream
        TEXT = {
          "response.output_text.delta" => %w[output_text text],
          "response.refusal.delta" => %w[refusal refusal]
        }.freeze

        def initialize(capture)
          @capture = capture
          @response = {}
          @items = {}
        end

        def add(event)
          if event["response"]
            @response = event["response"]
          elsif event["type"] == "error"
            @response = @response.merge("status" => "failed", "error" => event)
          end
          collect(event) if @capture
        end

        def result
          return @response unless OpenAIFormat.list(@response["output"]).empty?

          @response.merge("output" => @items.sort.map(&:last))
        end

        private

        def collect(event)
          index = event["output_index"]
          case event["type"]
          when "response.output_item.added", "response.output_item.done" then @items[index] = event["item"].dup
          when *TEXT.keys then add_text(index, event, *TEXT[event["type"]])
          when "response.function_call_arguments.delta"
            item = @items[index]
            item["arguments"] = "#{item["arguments"]}#{event["delta"]}" if item
          end
        end

        def add_text(index, event, type, field)
          item = (@items[index] ||= { "type" => "message", "role" => "assistant" })
          content = (item["content"] = Array(item["content"]).dup)
          block = (content[event["content_index"].to_i] ||= { "type" => type, field => "" })
          content[event["content_index"].to_i] = block.merge(field => "#{block[field]}#{event["delta"]}")
        end
      end
    end
  end
end
