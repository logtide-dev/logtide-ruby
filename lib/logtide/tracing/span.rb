# frozen_string_literal: true

module Logtide
  module Tracing
    # A span in the SDK tracing API, exported as OTLP/JSON.
    class Span
      KINDS = { internal: 1, server: 2, client: 3, producer: 4, consumer: 5 }.freeze
      STATUS = { unset: 0, ok: 1, error: 2 }.freeze

      attr_reader :name, :trace_id, :span_id, :parent_span_id, :kind, :tracestate, :status

      def initialize(name:, trace_id:, span_id:, parent_span_id: nil,
                     kind: :internal, sampled: true, start_time: nil, reporter: nil,
                     attributes: nil, links: nil, tracestate: nil)
        @name = name
        @trace_id = trace_id
        @span_id = span_id
        @parent_span_id = parent_span_id
        @kind = kind
        @sampled = sampled
        @tracestate = tracestate
        @start_time = start_time || now_nano
        @reporter = reporter
        @attributes = {}
        @events = []
        @links = Array(links).filter_map { |link| normalize_link(link) }
        @status = :unset
        @status_message = nil
        @end_time = nil
        @finished = false
        @finish_callbacks = []
        attributes&.each { |key, value| set_attribute(key, value) }
      end

      def sampled? = @sampled
      def recording? = @sampled && !@finished
      def finished? = @finished

      def set_attribute(key, value)
        @attributes[key.to_s] = value
        self
      end

      def set_name(name)
        @name = name.to_s
        self
      end

      def add_event(name, attributes = nil, time: nil)
        attributes = {} unless attributes.respond_to?(:each_pair)
        @events << { name: name.to_s, time: time || now_nano, attributes: attributes.to_h }
        self
      end

      # Adds an `exception` event (type, message, stacktrace) and sets status ERROR.
      def record_exception(error, attributes = nil)
        return self unless error.is_a?(Exception)

        message = Text.readable(error.message.to_s)
        details = { "exception.type" => error.class.name.to_s, "exception.message" => message }
        details["exception.stacktrace"] = error.backtrace.map { |l| Text.readable(l) }.join("\n") if error.backtrace
        details.merge!(attributes.to_h) if attributes.respond_to?(:to_h)
        add_event("exception", details)
        set_status(:error, message)
      end

      def set_status(status, message = nil)
        @status = status
        @status_message = message
        self
      end

      # Runs the block once when the span finishes, whether or not it is sampled.
      def on_finish(&block)
        @finish_callbacks << block
        self
      end

      # Ends the span. Without an explicit status an error status set earlier
      # (record_exception, set_status) is kept; otherwise the span ends OK.
      def finish(status = nil, end_time: nil)
        return self if @finished

        @finished = true
        @end_time = end_time || now_nano
        @status = status || (@status == :error ? :error : :ok)
        @status_message = nil unless @status == :error
        run_finish_hooks
        self
      end

      def to_otlp
        otlp = {
          "traceId" => @trace_id,
          "spanId" => @span_id,
          "name" => Text.readable(@name.to_s),
          "kind" => KINDS.fetch(@kind.to_s.downcase.to_sym, 1),
          "startTimeUnixNano" => @start_time.to_s,
          "endTimeUnixNano" => (@end_time || @start_time).to_s,
          "attributes" => otlp_attributes(@attributes),
          "events" => @events.map { |event| otlp_event(event) },
          "status" => otlp_status
        }
        otlp["parentSpanId"] = @parent_span_id if @parent_span_id
        otlp["traceState"] = @tracestate if @tracestate
        otlp["links"] = @links.map { |link| otlp_link(link) } unless @links.empty?
        otlp
      end

      private

      def run_finish_hooks
        # Unsampled spans are no-ops: cheap, never exported.
        safely { @reporter.call(self) } if @sampled && @reporter
        @finish_callbacks.each { |callback| safely { callback.call(self) } }
      end

      def safely
        yield
      rescue StandardError
        nil
      end

      def otlp_status
        status = { "code" => STATUS.fetch(@status, 0) }
        status["message"] = Text.readable(@status_message.to_s) if @status_message && @status == :error
        status
      end

      def otlp_event(event)
        { "name" => Text.readable(event[:name]), "timeUnixNano" => event[:time].to_s,
          "attributes" => otlp_attributes(event[:attributes]) }
      end

      def otlp_link(link)
        { "traceId" => link[:trace_id], "spanId" => link[:span_id], "attributes" => otlp_attributes(link[:attributes]) }
      end

      def normalize_link(link)
        return nil unless link.respond_to?(:key?)

        trace_id = link_field(link, :trace_id, "traceId")
        span_id = link_field(link, :span_id, "spanId")
        return nil unless trace_id && span_id

        attributes = link_field(link, :attributes, "attributes") || {}
        { trace_id: trace_id.to_s, span_id: span_id.to_s, attributes: attributes }
      end

      def link_field(link, symbol, camel)
        [symbol, symbol.to_s, camel, camel.to_sym].each { |key| return link[key] if link.key?(key) }
        nil
      end

      def otlp_attributes(attributes)
        attributes.map { |key, value| { "key" => Text.readable(key.to_s), "value" => otlp_value(value) } }
      end

      def otlp_value(value)
        case value
        when Integer then otlp_integer(value)
        when Float then value.finite? ? { "doubleValue" => value } : { "stringValue" => value.to_s }
        when true, false then { "boolValue" => value }
        when Array then { "arrayValue" => { "values" => value.map { |item| otlp_value(item) } } }
        else { "stringValue" => Text.readable(value.to_s) }
        end
      end

      def otlp_integer(value)
        exact = Text.integer(value)
        exact.is_a?(Integer) ? { "intValue" => exact } : { "stringValue" => exact }
      end

      def now_nano
        Process.clock_gettime(Process::CLOCK_REALTIME, :nanosecond)
      end
    end
  end
end
