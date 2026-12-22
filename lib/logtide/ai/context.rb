# frozen_string_literal: true

module Logtide
  module AI
    # Which conversation and parent span a call belongs to.
    module Context
      # Held by a lazy helper for the requests it sends later. A tool runner's is
      # pinned: it has the conversation and parent of where it was made. A
      # message thread's only lasts as long as the block and span it was made in.
      Captured = Struct.new(:conversation_id, :token, :parent, :span, :pinned, :entry) do
        def live_parent
          parent unless span&.finished?
        end
      end

      # One `with_conversation` block. Fibers and threads started inside keep the
      # token, which stops being valid when the block exits.
      Token = Struct.new(:id, :open, :outer) do
        def current
          open ? id : outer&.current
        end
      end

      CONVERSATION = :logtide_ai_conversation
      CAPTURED = :logtide_ai_captured
      OUTSIDE = :logtide_ai_outside
      ATTEMPTS = :logtide_ai_attempts
      # Fiber storage (Ruby 3.2) is inherited by new fibers and threads.
      STORE = Fiber.respond_to?(:[]) ? Fiber : Thread.current.class

      module_function

      def token
        STORE == Fiber ? Fiber[CONVERSATION] : Thread.current[CONVERSATION]
      end

      def token=(token)
        if STORE == Fiber
          Fiber[CONVERSATION] = token
        else
          Thread.current[CONVERSATION] = token
        end
      end

      def conversation_id
        token&.current
      end

      def with_conversation(id)
        previous = token
        mine = Token.new(id.to_s, true, previous) unless id.nil? || id.to_s.empty?
        self.token = mine if mine
        begin
          yield
        ensure
          mine&.open = false
          self.token = previous
        end
      end

      # Inside a message thread's call the conversation it was made in applies
      # too, unless the current context belongs to another request.
      def effective_conversation_id
        return conversation_id if conversation_id || !captured&.token

        other_request = parent && parent[:trace_id] != captured.live_parent&.dig(:trace_id)
        other_request ? nil : captured.token.current
      end

      # The parent of a new call: a tool runner's captured one, unless a span was
      # started since its step began; else the current one, else a thread's.
      def call_parent(scope = nil)
        held = captured
        now = parent(scope)
        return now == held.entry ? held.parent : now if held&.pinned

        now || thread_parent(held)
      end

      def captured
        Thread.current[CAPTURED]
      end

      # A context captured in part is not completed with another request's: the
      # thread's span only goes with no conversation or with its own.
      def thread_parent(held)
        return nil unless held
        return nil if conversation_id && conversation_id != held.token&.current

        held.live_parent
      end

      def capture_runner(scope)
        Captured.new(effective_conversation_id, nil, call_parent(scope), nil, true)
      end

      def capture_thread(scope)
        span = Logtide.current_hub.current_scope.span
        Captured.new(nil, token, (parent(scope) if span), span, false)
      end

      # A message thread's call. The outermost helper wins: a tool runner over
      # the thread it sends through.
      def with_thread(held)
        return yield if captured

        begin
          Thread.current[CAPTURED] = held
          yield
        ensure
          Thread.current[CAPTURED] = nil
        end
      end

      # One step of a tool runner, in the context it was made in.
      def within(held)
        return yield unless held

        before = [captured, token, Thread.current[OUTSIDE]]
        mine = held.conversation_id && Token.new(held.conversation_id, true, nil)
        begin
          Thread.current[OUTSIDE] = before
          Thread.current[CAPTURED] = held.dup.tap { |copy| copy.entry = parent }
          self.token = mine
          yield
        ensure
          mine&.open = false
          Thread.current[CAPTURED], self.token, Thread.current[OUTSIDE] = before
        end
      end

      # Runs the application's own code from inside a helper, without its context.
      def outside
        return yield unless Thread.current[OUTSIDE]

        inside = [captured, token]
        begin
          Thread.current[CAPTURED], self.token = Thread.current[OUTSIDE]
          yield
        ensure
          Thread.current[CAPTURED], self.token = inside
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
