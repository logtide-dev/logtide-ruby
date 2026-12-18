# frozen_string_literal: true

require_relative "breadcrumb"

module Logtide
  # Per-request/per-task context merged into every entry captured while active
  # (spec 004 section 4). Cloned per request so concurrent work never shares
  # mutable state.
  class Scope
    attr_reader :tags, :user, :session_id, :extra, :trace_id, :span_id, :sampled, :tracestate, :breadcrumbs, :span

    def initialize(max_breadcrumbs: 100)
      @tags = {}
      @user = nil
      @session_id = nil
      @extra = {}
      @trace_id = nil
      @span_id = nil
      @sampled = nil
      @tracestate = nil
      @span = nil
      @breadcrumbs = BreadcrumbBuffer.new(max_breadcrumbs)
      @event_processors = []
    end

    def set_span(span)
      @span = span
      self
    end

    def set_tag(key, value)
      @tags[key.to_s] = value.to_s
      self
    end

    def remove_tag(key)
      @tags.delete(key.to_s)
      self
    end

    def set_user(user)
      @user = user.nil? ? nil : stringify(user)
      self
    end

    def set_session_id(session_id)
      @session_id = session_id
      self
    end

    def set_extra(key, value)
      @extra[key.to_s] = value
      self
    end

    # Sets a remote trace context (e.g. from an inbound traceparent). `span_id`
    # is the remote parent, `sampled` the inbound flag (nil when unknown) and
    # `tracestate` the inbound tracestate, kept as is.
    def set_trace_context(trace_id, span_id, sampled: nil, tracestate: nil)
      @trace_id = trace_id
      @span_id = span_id
      @sampled = sampled
      @tracestate = tracestate
      self
    end

    def add_breadcrumb(breadcrumb)
      @breadcrumbs.add(breadcrumb)
      self
    end

    def clear_breadcrumbs
      @breadcrumbs.clear
      self
    end

    def add_event_processor(processor)
      @event_processors << processor
      self
    end

    def event_processors
      @event_processors.dup
    end

    def initialize_copy(other)
      super
      @tags = other.tags.dup
      @extra = other.extra.dup
      @user = other.user&.dup
      @breadcrumbs = other.breadcrumbs.dup
      @event_processors = other.event_processors
    end

    private

    def stringify(hash)
      hash.each_with_object({}) { |(k, v), out| out[k.to_s] = v }
    end
  end
end
