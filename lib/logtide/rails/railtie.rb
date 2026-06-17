# frozen_string_literal: true

require "rails/railtie"
require_relative "../rack/middleware"

module Logtide
  module Rails
    # Wires the Rack middleware into the Rails stack. Placed after
    # ActionDispatch::ShowExceptions so unhandled exceptions are captured and
    # then re-raised to Rails' own error handling (spec 004 section 6).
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
    end
  end
end
