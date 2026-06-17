# frozen_string_literal: true

require "logger"

# Conformance: C28 (logging-bridge mapping).
# Spec 004 section 7 - bridge maps native levels per 003 section 1 and routes
# records through the same client with scope enrichment.
RSpec.describe Logtide::LoggerBridge do
  subject(:logger) { described_class.new(hub: hub) }

  let(:batcher) { FakeBatcher.new }
  let(:client) { Logtide::Client.new(Logtide::Configuration.new(dsn: "https://lp_k@h", service: "svc"), batcher: batcher) }
  let(:hub) { Logtide::Hub.new(client) }

  it "C28: maps ruby severities to the five levels (fatal -> critical)" do
    logger.debug("d")
    logger.info("i")
    logger.warn("w")
    logger.error("e")
    logger.fatal("f")

    expect(batcher.events.map { |event| event["level"] }).to eq(%w[debug info warn error critical])
  end

  it "C28: carries scope context" do
    hub.configure_scope { |scope| scope.set_tag("component", "auth") }
    logger.info("hello")

    expect(batcher.events.last["metadata"]["tags"]).to eq("component" => "auth")
  end

  it "supports the block form" do
    logger.error { "lazy message" }

    expect(batcher.events.last["message"]).to eq("lazy message")
  end

  it "records the progname as logger metadata" do
    logger.info("AuthService") { "logged in" }

    event = batcher.events.last
    expect(event["message"]).to eq("logged in")
    expect(event["metadata"]["logger"]).to eq("AuthService")
  end

  it "respects the level threshold" do
    logger.level = Logger::WARN
    logger.info("skip")
    logger.warn("keep")

    expect(batcher.events.map { |event| event["message"] }).to eq(["keep"])
  end
end
