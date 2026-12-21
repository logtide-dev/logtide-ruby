# frozen_string_literal: true

require_relative "ai/safe"
require_relative "ai/context"
require_relative "ai/plain"
require_relative "ai/content"
require_relative "ai/call"
require_relative "ai/openai_format"
require_relative "ai/anthropic_format"
require_relative "ai/lazy"
require_relative "ai/exchange"
require_relative "ai/wrapper"

module Logtide
  # Records calls to language models as spans. Nothing here requires a provider
  # gem: the wrappers work on the client they are handed.
  module AI
    # The entry points on `Logtide` itself.
    module Delegators
      # A copy of an `openai` gem client that behaves the same and records its calls.
      def wrap_openai(client, **options)
        AI.wrap_openai(client, **options)
      end

      # The same for an `anthropic` gem client.
      def wrap_anthropic(client, **options)
        AI.wrap_anthropic(client, **options)
      end

      # Record a call to any other provider, or a tool run. Returns a handle to
      # finish; with a block, yields it and finishes it.
      def start_ai_call(**info, &)
        AI.start_call(**info, &)
      end

      # AI calls made inside the block carry this conversation id.
      def with_conversation(id, &)
        AI.with_conversation(id, &)
      end
    end

    module_function

    def wrap_openai(client, capture_content: false, conversation_id: nil, provider: nil, scope: nil)
      Wrapper.wrap(client, Settings.new(OpenAIFormat, capture_content, conversation_id, provider, scope))
    end

    def wrap_anthropic(client, capture_content: false, conversation_id: nil, provider: nil, scope: nil)
      Wrapper.wrap(client, Settings.new(AnthropicFormat, capture_content, conversation_id, provider, scope))
    end

    # See Logtide.start_ai_call.
    def start_call(scope: nil, **info)
      call = Safe.run { Call.start(parent: Context.call_parent(scope), **info) } || Call::NONE
      return call unless block_given?

      begin
        yield call
      rescue Exception => e # rubocop:disable Lint/RescueException
        call.record_error(e)
        raise
      ensure
        call.finish
      end
    end

    def with_conversation(id, &)
      Context.with_conversation(id, &)
    end
  end
end
