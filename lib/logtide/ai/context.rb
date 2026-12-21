# frozen_string_literal: true

module Logtide
  module AI
    # Which conversation and parent span a call belongs to.
    module Context
      # Captured when a lazy helper is created, for the requests it sends later.
      # A pinned parent wins over the span active when the request leaves.
      Captured = Struct.new(:conversation_id, :parent, :pinned)

      CONVERSATION = :logtide_ai_conversation
      CAPTURED = :logtide_ai_captured
      ATTEMPTS = :logtide_ai_attempts
      # Fiber storage (Ruby 3.2) is inherited by new fibers and threads.
      STORE = Fiber.respond_to?(:[]) ? Fiber : Thread.current.class

      module_function

      def conversation_id
        STORE == Fiber ? Fiber[CONVERSATION] : Thread.current[CONVERSATION]
      end

      def conversation_id=(id)
        if STORE == Fiber
          Fiber[CONVERSATION] = id
        else
          Thread.current[CONVERSATION] = id
        end
      end

      # Inside a lazy helper the conversation it was made in applies too.
      def effective_conversation_id
        conversation_id || captured&.conversation_id
      end

      # The parent of a new call: a helper's captured one first when pinned.
      def call_parent(scope = nil)
        held = captured
        return held.parent if held&.pinned && held.parent

        parent(scope) || held&.parent
      end

      # Runs the application's own code from inside a helper, without its context.
      def outside
        previous = Thread.current[CAPTURED]
        begin
          Thread.current[CAPTURED] = nil
          yield
        ensure
          Thread.current[CAPTURED] = previous
        end
      end

      # The requests made inside are attempts of one call.
      def counting_attempts
        previous = Thread.current[ATTEMPTS]
        begin
          Thread.current[ATTEMPTS] = [0]
          yield
        ensure
          Thread.current[ATTEMPTS] = previous
        end
      end

      def next_attempt
        counter = Thread.current[ATTEMPTS]
        return 0 unless counter

        counter[0] += 1
        counter[0] - 1
      end

      def with_conversation(id)
        previous = conversation_id
        self.conversation_id = id.to_s unless id.nil? || id.to_s.empty?
        begin
          yield
        ensure
          self.conversation_id = previous
        end
      end

      def captured
        Thread.current[CAPTURED]
      end

      # The outermost helper wins: a tool runner over the thread it sends through.
      def with_captured(captured)
        return yield if Thread.current[CAPTURED]

        begin
          Thread.current[CAPTURED] = captured
          yield
        ensure
          Thread.current[CAPTURED] = nil
        end
      end

      def capture(scope, pinned:)
        Captured.new(effective_conversation_id, call_parent(scope), pinned)
      end

      # The span a new call is a child of, as trace context: the given scope's,
      # an OpenTelemetry span's, the current scope's, else nil (a new trace).
      def parent(scope = nil)
        of_scope(scope) || of_external || of_scope(Logtide.current_hub.current_scope)
      end

      def of_scope(scope)
        return nil unless scope

        span = scope.span
        return trace(span.trace_id, span.span_id, span.sampled?, span.tracestate) if span
        return nil unless scope.trace_id && scope.span_id

        trace(scope.trace_id, scope.span_id, scope.sampled, scope.tracestate)
      end

      def of_external
        found = Tracing::OtelBridge.current_context
        found && trace(found.trace_id, found.span_id, found.sampled, found.tracestate)
      end

      def trace(trace_id, span_id, sampled, tracestate)
        { trace_id: trace_id, span_id: span_id, sampled: sampled, tracestate: tracestate }
      end
    end
  end
end
