# frozen_string_literal: true

# Conformance: C14 (DSN parsing and configuration).
# Spec 002 section 3 - DSN grammar scheme://apiKey@host[path], base path
# preserved, /api/v1/ingest never duplicated, invalid DSN fails at init.
RSpec.describe "C14 DSN and configuration" do
  describe Logtide::DSN do
    it "parses key, host and base path" do
      dsn = described_class.parse("https://lp_k@h/base")

      expect(dsn.api_key).to eq("lp_k")
      expect(dsn.base_url).to eq("https://h/base")
    end

    it "parses a DSN without a base path" do
      dsn = described_class.parse("https://lp_abc@logs.example.com")

      expect(dsn.api_key).to eq("lp_abc")
      expect(dsn.base_url).to eq("https://logs.example.com")
    end

    it "preserves a port" do
      dsn = described_class.parse("http://lp_k@localhost:4000/x")

      expect(dsn.base_url).to eq("http://localhost:4000/x")
    end

    it "raises on an invalid scheme" do
      expect { described_class.parse("ftp://lp_k@h") }.to raise_error(Logtide::ConfigurationError)
    end

    it "raises when the api key is missing" do
      expect { described_class.parse("https://h/base") }.to raise_error(Logtide::ConfigurationError)
    end

    it "raises on a malformed DSN" do
      expect { described_class.parse("not a url") }.to raise_error(Logtide::ConfigurationError)
    end
  end

  describe Logtide::Configuration do
    it "builds the ingest url from a DSN and exposes the api key" do
      config = described_class.new(dsn: "https://lp_k@h/base", service: "s")

      expect(config.api_key).to eq("lp_k")
      expect(config.ingest_url).to eq("https://h/base/api/v1/ingest")
    end

    it "supports explicit api_url and api_key" do
      config = described_class.new(api_url: "https://logs.example.com", api_key: "lp_k", service: "s")

      expect(config.ingest_url).to eq("https://logs.example.com/api/v1/ingest")
    end

    it "does not duplicate an api_url that already ends in /api/v1/ingest" do
      config = described_class.new(api_url: "https://h/api/v1/ingest", api_key: "lp_k", service: "s")

      expect(config.ingest_url).to eq("https://h/api/v1/ingest")
    end

    it "exposes the OTLP traces url, preserving the base path" do
      config = described_class.new(dsn: "https://lp_k@h/base", service: "s")

      expect(config.otlp_traces_url).to eq("https://h/base/v1/otlp/traces")
    end

    it "raises when neither dsn nor api_url is given" do
      expect { described_class.new(service: "s") }.to raise_error(Logtide::ConfigurationError)
    end

    it "raises when service is missing" do
      expect { described_class.new(dsn: "https://lp_k@h") }.to raise_error(Logtide::ConfigurationError)
    end

    it "applies the exact spec defaults (004 section 2)" do
      config = described_class.new(dsn: "https://lp_k@h", service: "s")

      expect(config.batch_size).to eq(100)
      expect(config.flush_interval).to eq(5)
      expect(config.max_buffer_size).to eq(20_000)
      expect(config.max_buffer_bytes).to eq(16 * 1024 * 1024)
      expect(config.max_batch_bytes).to eq(5 * 1024 * 1024)
      expect(config.request_timeout).to eq(30)
      expect(config.max_retries).to eq(30)
      expect(config.retry_delay).to eq(1)
      expect(config.max_backoff).to eq(10)
      expect(config.circuit_breaker_threshold).to eq(5)
      expect(config.circuit_breaker_reset).to eq(10)
      expect(config.flush_timeout).to eq(10)
      expect(config.max_breadcrumbs).to eq(100)
      expect(config.sample_rate).to eq(1.0)
      expect(config.traces_sample_rate).to eq(1.0)
      expect(config.attach_stacktrace).to be(true)
      expect(config.send_default_pii).to be(false)
      expect(config.environment).to eq("production")
      expect(config.debug).to be(false)
      expect(config.global_metadata).to eq({})
    end

    it "defaults server_name to the hostname" do
      config = described_class.new(dsn: "https://lp_k@h", service: "s")

      expect(config.server_name).to be_a(String)
      expect(config.server_name).not_to be_empty
    end
  end
end
