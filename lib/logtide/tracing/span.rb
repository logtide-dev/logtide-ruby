# frozen_string_literal: true

module Logtide
  module Tracing
    # A span in the SDK tracing API, exported as OTLP/JSON (spec 005 section 3).
    class Span
      KINDS = { internal: 1, server: 2, client: 3, producer: 4, consumer: 5 }.freeze
      STATUS = { unset: 0, ok: 1, error: 2 }.freeze

      attr_reader :name, :trace_id, :span_id, :parent_span_id, :kind

      def initialize(name:, trace_id:, span_id:, parent_span_id: nil,
                     kind: :internal, sampled: true, start_time: nil, reporter: nil)
        @name = name
        @trace_id = trace_id
        @span_id = span_id
        @parent_span_id = parent_span_id
        @kind = kind
        @sampled = sampled
        @start_time = start_time || now_nano
        @reporter = reporter
        @attributes = {}
        @events = []
        @status = :unset
        @end_time = nil
        @finished = false
      end

      def sampled? = @sampled
      def recording? = @sampled

      def set_attribute(key, value)
        @attributes[key.to_s] = value
        self
      end

      def add_event(name)
        @events << { name: name, time: now_nano }
        self
      end

      def finish(status = :ok)
        return self if @finished

        @finished = true
        @end_time = now_nano
        @status = status
        # Unsampled spans are no-ops: cheap, never exported (spec 005 section 5).
        @reporter.call(self) if @sampled && @reporter
        self
      end

      def to_otlp
        otlp = {
          "traceId" => @trace_id,
          "spanId" => @span_id,
          "name" => @name,
          "kind" => KINDS.fetch(@kind, 1),
          "startTimeUnixNano" => @start_time.to_s,
          "endTimeUnixNano" => (@end_time || @start_time).to_s,
          "attributes" => @attributes.map { |key, value| otlp_attribute(key, value) },
          "events" => @events.map { |event| { "name" => event[:name], "timeUnixNano" => event[:time].to_s } },
          "status" => { "code" => STATUS.fetch(@status, 0) }
        }
        otlp["parentSpanId"] = @parent_span_id if @parent_span_id
        otlp
      end

      private

      def otlp_attribute(key, value)
        { "key" => key, "value" => otlp_value(value) }
      end

      def otlp_value(value)
        case value
        when Integer then { "intValue" => value }
        when Float then { "doubleValue" => value }
        when true, false then { "boolValue" => value }
        else { "stringValue" => value.to_s }
        end
      end

      def now_nano
        Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)
      end
    end
  end
end
