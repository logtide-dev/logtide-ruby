# frozen_string_literal: true

require "json"

module Logtide
  module AI
    # One request of a wrapped client, from the moment it leaves until its
    # answer, its error or the end of its stream.
    class Exchange
      # nil when this request is not one to record.
      def self.start(settings, request)
        format = settings.format
        path = Array(request[:path])
        endpoint = path.size == 1 && format.endpoint(request[:method], path.first)
        return nil unless endpoint

        body = request[:body].to_h
        call = Call.start(
          parent: Context.call_parent(settings.scope), operation: format.operation(endpoint),
          provider: settings.provider || format::PROVIDER, model: body[:model] || body["model"],
          conversation_id: conversation_id(settings, body),
          capture_content: settings.capture_content == true
        )
        return nil unless call

        call.record_resend(Context.next_attempt)
        record_content(call, format, endpoint, body)
        new(format, endpoint, call, !request[:stream].nil?)
      end

      # Read now: the caller may change the request afterwards.
      def self.record_content(call, format, endpoint, body)
        return unless call.capture_content?

        Safe.run do
          content = format.request_content(endpoint, Plain.plain(body))
          call.record_request(content[:input_messages], content[:system_instructions], nil)
        end
      end

      def self.conversation_id(settings, body)
        Context.effective_conversation_id || settings.conversation_id ||
          Safe.run { settings.format.conversation_id(body) }
      end

      def initialize(format, endpoint, call, streaming)
        @format = format
        @endpoint = endpoint
        @call = call
        @streaming = streaming
      end

      # Runs the request and hands back exactly what it returned or raised.
      def around
        settled = false
        begin
          result = yield
          settled = true
        rescue Exception => e # rubocop:disable Lint/RescueException
          settled = true
          interrupted(e)
          raise
        ensure
          # left by `throw` or a killed thread
          interrupted(nil) unless settled
        end
        Safe.run { observe(result) }
        result
      end

      private

      # A stream given up on before it started is abandoned, not failed.
      def interrupted(error)
        Safe.run do
          if @streaming && !error.is_a?(StandardError)
            next
          elsif error
            @call.record_error(error)
          else
            @call.fail_with("aborted")
          end
        end
        @call.finish
      end

      def observe(result)
        if @streaming
          observing = follow_stream?(result)
        else
          data = result.is_a?(StringIO) ? JSON.parse(result.string) : Plain.plain(result)
          @format.response(@call, @endpoint, data)
        end
      ensure
        @call.finish unless observing
      end

      # Follows the stream's own iterator, the one `each`, `to_enum`, `close` and
      # the gem's stream helpers all go through. Events are handed on one by one
      # as they arrive. True when the stream now ends the call.
      def follow_stream?(stream)
        source = stream.instance_variable_get(:@iterator)
        return false unless source.is_a?(Enumerator)

        util = Object.const_get(@format::UTIL)
        collected = @format.accumulator(@endpoint, @call.capture_content?)
        received = [now]
        finish = finisher(collected, received)
        observed = util.fused_enum(follow(source, collected, received, finish)) do
          util.close_fused!(source)
        ensure
          finish.call
        end
        stream.instance_variable_set(:@logtide_finish, finish)
        stream.instance_variable_set(:@iterator, observed)
        @call.on_abandon(&finish)
        true
      end

      # A stream that did not run to its end or fail was abandoned: it ended
      # with the last event received.
      def finisher(collected, received)
        done = false
        lambda do |error = nil, complete: false|
          next if done

          done = true
          Safe.run { @format.response(@call, @endpoint, collected.result) }
          @call.record_error(error) if error
          @call.finish(end_time: (received.first unless complete || error))
        end
      end

      def follow(source, collected, received, finish)
        Enumerator.new do |yielder|
          theirs = false
          begin
            source.each do |event|
              received[0] = now
              Safe.run { collected.add(Plain.plain(event)) }
              begin
                yielder << event
              rescue StandardError
                # raised by the consumer's own code: not a failure of the call
                theirs = true
                raise
              end
            end
            finish.call(complete: true)
          rescue StandardError => e
            finish.call(theirs ? nil : e)
            raise
          end
        end
      end

      def now
        Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)
      end
    end
  end
end
