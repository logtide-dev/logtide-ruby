# frozen_string_literal: true

module Logtide
  module AI
    # The gems' helpers that send their requests later. Each module is added to
    # one object of a wrapped client, never to a class.
    module Lazy
      # `openai`: closing a stream helper that was never read does not reach the
      # raw stream, so the call is ended here.
      module StreamHelper
        def close
          super
        ensure
          Safe.run { @raw_stream.instance_variable_get(:@logtide_finish)&.call }
        end
      end

      module StreamResource
        def stream(...)
          helper = super
          Safe.run { helper.extend(StreamHelper) }
          helper
        end
      end

      # `anthropic` tool runner: every step of its loop (requests and tool runs)
      # happens in the context captured when it was made. The application's own
      # block does not.
      module Runner
        attr_writer :logtide_captured

        private

        def fold(&)
          Context.with_captured(@logtide_captured) { super(&) }
        end

        def in_app(&)
          Context.outside { super(&) }
        end
      end

      # `anthropic` message thread.
      module MessageThread
        attr_accessor :logtide_captured, :logtide_scope

        def send_message(...)
          Context.with_captured(logtide_captured) { super }
        end

        def stream(...)
          Context.with_captured(logtide_captured) { super }
        end

        def fork
          Lazy.follow_thread(super, logtide_captured, logtide_scope)
        end

        def tool_runner(...)
          runner = super
          Safe.run do
            captured = Context.capture(logtide_scope, pinned: true)
            captured.conversation_id ||= logtide_captured&.conversation_id
            captured.parent ||= logtide_captured&.parent
            Lazy.follow_runner(runner, captured)
          end
          runner
        end

        private

        # The thread replays a request the server could not continue.
        def send_request(...)
          Context.counting_attempts { super }
        end
      end

      module BetaMessages
        attr_writer :logtide_scope

        def thread(...)
          thread = super
          Safe.run do
            Lazy.follow_thread(thread, Context.capture(@logtide_scope, pinned: false), @logtide_scope)
          end
          thread
        end

        def tool_runner(...)
          runner = super
          Safe.run { Lazy.follow_runner(runner, Context.capture(@logtide_scope, pinned: true)) }
          runner
        end
      end

      module_function

      def follow_thread(thread, captured, scope)
        Safe.run do
          thread.extend(MessageThread)
          thread.logtide_captured = captured
          thread.logtide_scope = scope
        end
        thread
      end

      def follow_runner(runner, captured)
        runner.extend(Runner)
        runner.logtide_captured = captured
      end
    end
  end
end
