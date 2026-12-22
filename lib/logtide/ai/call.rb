# frozen_string_literal: true

module Logtide
  module AI
    # One model call, or one tool run, recorded as a span. Every method is safe
    # to call at any time and does nothing once the call is finished.
    class Call
      USAGE = {
        input_tokens: "gen_ai.usage.input_tokens",
        output_tokens: "gen_ai.usage.output_tokens",
        cache_read_input_tokens: "gen_ai.usage.cache_read.input_tokens",
        cache_write_input_tokens: "gen_ai.usage.cache_write.input_tokens"
      }.freeze

      # Calls that are never finished are not exported. Beyond this many open
      # ones the oldest is given up, so they cannot pile up.
      MAX_OPEN = 1000
      @open = {}.compare_by_identity
      @lock = Mutex.new

      class << self
        def opened(call)
          oldest = @lock.synchronize do
            @open[call] = true
            @open.shift.first if @open.size > MAX_OPEN
          end
          oldest&.discard
        end

        def closed(call)
          @lock.synchronize { @open.delete(call) }
        end

        # Ends the streams of `client` that are still open, with what they received.
        def finish_open(client)
          calls = @lock.synchronize { @open.keys }
          calls.each { |call| Safe.run { call.abandon(client) } }
        end
      end

      # A span for the current client, or nil when the SDK is not initialised.
      def self.start(parent: nil, operation: "chat", provider: nil, model: nil, conversation_id: nil,
                     tool_name: nil, capture_content: false, input_messages: nil, system_instructions: nil,
                     tool_arguments: nil)
        client = Logtide.current_hub.client
        return nil unless client

        operation = operation.to_s
        tool = operation == "execute_tool"
        subject = tool ? tool_name : model
        attributes = {
          "gen_ai.operation.name" => operation,
          "gen_ai.provider.name" => provider,
          "gen_ai.request.model" => model,
          "gen_ai.tool.name" => tool_name,
          "gen_ai.conversation.id" => conversation_id || Context.effective_conversation_id
        }.filter_map { |key, value| [key, clean(value)] if clean(value) }.to_h
        span = client.start_span(
          clean(subject) ? "#{operation} #{clean(subject)}" : operation,
          scope: parent && Scope.new.set_trace_context(parent[:trace_id], parent[:span_id],
                                                       sampled: parent[:sampled], tracestate: parent[:tracestate]),
          kind: tool ? :internal : :client, attributes: attributes
        )
        call = new(span, capture_content == true, client)
        opened(call)
        call.record_request(input_messages, system_instructions, tool_arguments)
        call
      end

      def self.clean(value)
        text = value.to_s
        return nil if text.empty?

        text.dup.force_encoding(Encoding::UTF_8).scrub
      end

      def initialize(span, capture_content, client = nil)
        @client = client
        @process = Process.pid
        @span = span
        @capture_content = capture_content
        @done = span.nil?
        @failed = false
      end

      def capture_content?
        @capture_content
      end

      def record_request(input_messages, system_instructions, tool_arguments)
        return unless @capture_content

        record { set("gen_ai.input.messages", Content.messages_json(messages(input_messages))) if input_messages }
        record do
          set("gen_ai.system_instructions", Content.parts_json(parts(system_instructions))) if system_instructions
        end
        record_arguments(tool_arguments) unless tool_arguments.nil?
      end

      def record_usage(input_tokens: nil, output_tokens: nil, cache_read_input_tokens: nil,
                       cache_write_input_tokens: nil)
        given = { input_tokens: input_tokens, output_tokens: output_tokens,
                  cache_read_input_tokens: cache_read_input_tokens,
                  cache_write_input_tokens: cache_write_input_tokens }
        record do
          given.each { |name, count| set(USAGE[name], count) if count.is_a?(Integer) && !count.negative? }
        end
      end

      def record_response(model: nil, id: nil, finish_reasons: nil, output_messages: nil, tool_result: nil)
        record do
          set("gen_ai.response.model", self.class.clean(model))
          set("gen_ai.response.id", self.class.clean(id))
          reasons = Array(finish_reasons).filter_map { |reason| self.class.clean(reason) }
          set("gen_ai.response.finish_reasons", reasons) unless reasons.empty?
          record_output(output_messages, tool_result) if @capture_content
        end
      end

      def record_error(error)
        record do
          status = error.status if error.respond_to?(:status)
          set("http.response.status_code", status) if status.is_a?(Integer)
          details = @capture_content ? error_details(error) : {}
          fail_with(error.class.name || "Error", details)
        end
      end

      # Marks the call failed. `details` holds what may quote the prompt.
      def fail_with(type, details = {})
        record do
          next if @failed

          @failed = true
          set("error.type", type)
          @span.add_event("exception", { "exception.type" => type }.merge(details))
          @span.set_status(:error, details["exception.message"] || type)
        end
      end

      def finish(end_time: nil)
        return self if @done

        @done = true
        Call.closed(self)
        Safe.run { end_time ? @span.finish(end_time: end_time) : @span.finish }
        self
      end
      alias end finish

      # What ends this call if the SDK closes before it does.
      def on_abandon(&block)
        @abandon = block
      end

      # A forked child leaves its parent's streams alone.
      def abandon(client)
        @abandon&.call if @client.equal?(client) && @process == Process.pid
      end

      # Given up without being exported.
      def discard
        @done = true
        @abandon = nil
      end

      # Which attempt this is, when one call of the application takes several requests.
      def record_resend(count)
        record { set("http.request.resend_count", count) if count.positive? }
      end

      # The handle given out when nothing is recorded.
      NONE = new(nil, false)

      private

      def record_arguments(arguments)
        record { set("gen_ai.tool.call.arguments", Content.value_json(arguments, parts: false)) }
      end

      def record
        Safe.run { yield unless @done }
        self
      end

      def set(key, value)
        @span.set_attribute(key, value) unless value.nil?
      end

      def record_output(output_messages, tool_result)
        if output_messages && !output_messages.empty?
          set("gen_ai.output.messages", Content.messages_json(messages(output_messages)))
        end
        set("gen_ai.tool.call.result", Content.value_json(tool_result)) unless tool_result.nil?
      end

      def error_details(error)
        details = { "exception.message" => Content.text(error.message) }
        trace = error.backtrace&.map { |line| Text.readable(line) }
        details["exception.stacktrace"] = Content.text(trace.join("\n")) if trace
        details
      end

      # Messages written by hand may use `content` for plain text.
      def messages(list)
        Array(list).map do |message|
          message = message.to_h.transform_keys(&:to_s)
          content = message.delete("content")
          message["parts"] = parts(message["parts"] || content)
          message
        end
      end

      def parts(list)
        list = [list] if list.is_a?(String) || list.is_a?(Hash)
        Array(list).flat_map { |part| part.is_a?(String) ? Content.text_parts(part) : [part] }
      end
    end
  end
end
