# frozen_string_literal: true

require_relative "lib/logtide/version"

Gem::Specification.new do |spec|
  spec.name = "logtide"
  spec.version = Logtide::VERSION
  spec.authors = ["LogTide"]
  spec.email = ["hello@logtide.dev"]

  spec.summary = "Official LogTide SDK for Ruby"
  spec.description = "Log management, tracing and error tracking for Ruby and Rails. " \
                     "Captures logs, exceptions and spans and ships them to a LogTide instance."
  spec.homepage = "https://github.com/Polliog/logtide-ruby"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.1.0"

  spec.metadata["homepage_uri"] = spec.homepage
  spec.metadata["source_code_uri"] = spec.homepage
  spec.metadata["changelog_uri"] = "#{spec.homepage}/blob/main/CHANGELOG.md"
  spec.metadata["rubygems_mfa_required"] = "true"

  spec.files = Dir.glob("lib/**/*.rb") + ["README.md", "CHANGELOG.md", "CONFORMANCE.md", "LICENSE"]
  spec.require_paths = ["lib"]

  # Runtime uses only the standard library (net/http, json, securerandom, zlib, logger).
end
