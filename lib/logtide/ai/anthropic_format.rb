# frozen_string_literal: true

module Logtide
  module AI
    # What to read from the `anthropic` gem's requests, answers and stream events.
    module AnthropicFormat
      PROVIDER = "anthropic"
      BASE_CLIENT = "Anthropic::Internal::Transport::BaseClient"
      UTIL = "Anthropic::Internal::Util"
      TOOL_USES = %w[tool_use server_tool_use mcp_tool_use].freeze
      COUNTS = %w[input_tokens output_tokens cache_read_input_tokens cache_creation_input_tokens].freeze

      module_function

      def endpoint(method, path)
        :messages if method == :post && path == "v1/messages"
      end

      def operation(_endpoint)
        "chat"
      end

      def conversation_id(_body)
        nil
      end

      def request_content(_endpoint, body)
        messages = Array(body["messages"]).filter_map do |message|
          Safe.run { { "role" => message["role"].to_s, "parts" => parts(message["content"]) } }
        end
        out = { input_messages: messages }
        system = body["system"] || body["system_"]
        out[:system_instructions] = parts(system) if system
        out
      end

      def response(call, _endpoint, data)
        usage(call, data["usage"]) if data["usage"]
        reason = data["stop_reason"]
        output = call.capture_content? ? answer(data, reason) : nil
        call.record_response(model: data["model"], id: data["id"], finish_reasons: [reason], output_messages: output)
      end

      def answer(data, reason)
        parts = parts(data["content"])
        return [] if parts.empty?

        [{ "role" => "assistant", "parts" => parts, "finish_reason" => reason }.compact]
      end

      # Anthropic counts cached tokens apart from `input_tokens`. With
      # `iterations` the top level leaves some out: the entries are the total.
      def usage(call, usage)
        entries = usage["iterations"]
        entries = [usage] if !entries.is_a?(Array) || entries.grep(Hash).empty?
        entries = entries.grep(Hash)
        input, output, read, written = COUNTS.map { |key| total(entries, key) }
        input += read.to_i + written.to_i if input
        call.record_usage(input_tokens: input, output_tokens: output, cache_read_input_tokens: read,
                          cache_write_input_tokens: written)
      end

      def total(entries, key)
        values = entries.filter_map { |entry| entry[key] }.grep(Integer)
        values.sum unless values.empty?
      end

      def parts(content)
        return Content.text_parts(content) if content.is_a?(String)

        Array(content).compact.flat_map { |block| Safe.run { part(block) } || [] }
      end

      def part(block)
        type = block["type"].to_s
        case type
        when "text" then Content.text_parts(block["text"])
        when "thinking" then thinking(block["thinking"])
        when *TOOL_USES then [Content.tool_call(block["id"], block["name"], block["input"])]
        when "tool_result", "mcp_tool_result" then [result(block)]
        when "image", "document" then [file(type, block["source"] || {})]
        # redacted thinking, server tool results and the like: only their kind
        else [{ "type" => type }]
        end
      end

      def thinking(text)
        text.to_s.empty? ? [] : [{ "type" => "reasoning", "content" => text }]
      end

      def result(block)
        content = block["content"]
        content = parts(content) if content.is_a?(Array)
        Content.tool_response(block["tool_use_id"], content)
      end

      # An image or document block.
      def file(modality, source)
        case source["type"]
        when "base64" then Content.blob(modality, source["media_type"], source["data"])
        when "text"
          { "type" => "blob", "modality" => modality, "mime_type" => source["media_type"],
            "size" => source["data"].to_s.bytesize }
        when "url" then { "type" => "uri", "modality" => modality }
        when "file" then { "type" => "file", "modality" => modality }
        else { "type" => "blob", "modality" => modality }
        end
      end

      def accumulator(_endpoint, capture)
        Stream.new(capture)
      end

      # Collects stream events into the shape of a message.
      class Stream
        DELTAS = {
          "text_delta" => %w[text text], "thinking_delta" => %w[thinking thinking],
          "input_json_delta" => %w[partial_json json]
        }.freeze

        def initialize(capture)
          @capture = capture
          @data = {}
          @usage = {}
          @blocks = {}
        end

        def add(event)
          case event["type"]
          when "message_start" then start(event["message"])
          when "message_delta"
            stop = event.dig("delta", "stop_reason")
            @data["stop_reason"] = stop if stop
            merge_usage(event["usage"])
          when "content_block_start" then @blocks[event["index"]] = event["content_block"].dup if @capture
          when "content_block_delta" then delta(@blocks[event["index"]], event["delta"]) if @capture
          end
        end

        def result
          content = @blocks.sort.map do |_, block|
            block["json"] ? block.except("json").merge("input" => block["json"]) : block
          end
          @data.merge("content" => content, "usage" => (@usage unless @usage.empty?))
        end

        private

        # The output count of message_start is a placeholder until a later event.
        def start(message)
          @data.merge!(message.slice("id", "model"))
          merge_usage(message["usage"]&.except("output_tokens", "iterations"))
        end

        def merge_usage(usage)
          @usage.merge!(usage.compact) if usage
        end

        def delta(block, delta)
          from, into = DELTAS[delta["type"]]
          return unless block && from

          block[into] = "#{block[into]}#{delta[from]}"
        end
      end
    end
  end
end
