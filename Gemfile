# frozen_string_literal: true

source "https://rubygems.org"

gemspec

group :development, :test do
  gem "json_schemer", "~> 2.3"
  # the official provider clients, only to test the AI helpers (they need Ruby 3.2)
  install_if -> { Gem::Version.new(RUBY_VERSION) >= Gem::Version.new("3.2") } do
    gem "anthropic", require: false
    gem "openai", require: false
  end
  gem "opentelemetry-exporter-otlp", require: false # only for the optional logtide/opentelemetry preset
  gem "opentelemetry-sdk", require: false
  gem "rake", "~> 13.0"
  gem "rspec", "~> 3.13"
  gem "rubocop", "~> 1.60", require: false
  gem "rubocop-rspec", "~> 3.0", require: false
end
