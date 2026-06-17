# frozen_string_literal: true

require_relative "scope"

module Logtide
  # Binds a Client to a stack of Scopes (spec 001 terminology, 004 section 4).
  # Captures merge the current scope; with_scope/clone provide isolation.
  class Hub
    def initialize(client, scope = Scope.new)
      @client = client
      @scope_stack = [scope]
    end

    attr_reader :client

    def current_scope
      @scope_stack.last
    end

    def push_scope
      @scope_stack.push(current_scope.clone)
      current_scope
    end

    def pop_scope
      @scope_stack.pop if @scope_stack.size > 1
    end

    def with_scope
      push_scope
      yield current_scope
    ensure
      pop_scope
    end

    def configure_scope
      yield current_scope
      self
    end

    def clone
      Hub.new(@client, current_scope.clone)
    end

    def capture_log(level, message, metadata = nil, **opts)
      return unless @client

      @client.capture_log(level, message, metadata, scope: current_scope, **opts)
    end

    def capture_exception(exception, **opts)
      return unless @client

      @client.capture_exception(exception, scope: current_scope, **opts)
    end

    def add_breadcrumb(breadcrumb)
      current_scope.add_breadcrumb(breadcrumb)
    end

    def flush(timeout = nil)
      @client&.flush(*[timeout].compact)
    end

    def close(timeout = nil)
      @client&.close(*[timeout].compact)
    end
  end
end
