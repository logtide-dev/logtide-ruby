# frozen_string_literal: true

require "rails/railtie"
require_relative "../rack/middleware"

module Logtide
  module Rails
    # Wires the Rack middleware into the Rails stack. Placed after
    # ActionDispatch::ShowExceptions so unhandled exceptions are captured and
    # then re-raised to Rails' own error handling.
    #
    # It also reports the matched route template to the middleware once a
    # controller starts processing, prefixed with the mount point of an engine
    # when there is one (the router restores the mount point when it returns,
    # so the middleware cannot see it afterwards).
    #
    # Call Logtide.init(...) from an initializer; this railtie only installs the
    # middleware.
    class Railtie < ::Rails::Railtie
      initializer "logtide.middleware" do |app|
        app.middleware.insert_after(
          ActionDispatch::ShowExceptions,
          Logtide::Rack::Middleware
        )
      end

      initializer "logtide.route" do
        ActiveSupport::Notifications.subscribe("start_processing.action_controller") do |*, payload|
          Logtide::Rails.record_route(payload[:request])
        end
      end
    end

    # Stores the route template (mount prefix included) in the request env.
    def self.record_route(request)
      return unless request.respond_to?(:route_uri_pattern)

      pattern = request.route_uri_pattern
      request.env["logtide.route"] = "#{request.script_name}#{pattern}" if pattern
    rescue StandardError
      nil
    end
  end
end
