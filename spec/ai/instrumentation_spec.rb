# frozen_string_literal: true

RSpec.describe "ai retries and other instrumentation" do
  include_context "with ai"

  it "one span per call, retries included" do
    provider.reply_with(AIFixtures.error(500), AIFixtures.error(500), { json: AIFixtures.chat })
    retrying = OpenAI::Client.new(api_key: "k", base_url: "#{provider.url}/v1", max_retries: 2,
                                  initial_retry_delay: 0.01, max_retry_delay: 0.02)

    Logtide.wrap_openai(retrying).chat.completions.create(ask)

    expect(provider.requests.size).to eq(3)
    expect(failed?(span)).to be(false)
  end

  # the `anthropic` gem emits its own OpenTelemetry spans when OpenTelemetry is loaded
  describe "the anthropic gem's own spans" do
    before do
      require "opentelemetry/sdk"
    rescue LoadError
      skip "opentelemetry-sdk is not installed"
    end

    let(:exporter) { OpenTelemetry::SDK::Trace::Export::InMemorySpanExporter.new }
    let(:tracer_provider) do
      OpenTelemetry::SDK::Trace::TracerProvider.new.tap do |tracer_provider|
        tracer_provider.add_span_processor(OpenTelemetry::SDK::Trace::Export::SimpleSpanProcessor.new(exporter))
      end
    end

    def client
      Anthropic::Client.new(api_key: "k", base_url: provider.url,
                            open_telemetry: { tracer_provider: tracer_provider })
    end

    before { provider.reply_with(json: AIFixtures.message) }

    it "are off on the wrapped copy, so the call is counted once" do
      Logtide.wrap_anthropic(client).messages.create(claude_ask)

      expect(exporter.finished_spans).to be_empty
      expect(spans.size).to eq(1)
    end

    it "stay on for the caller's own client" do
      original = client
      Logtide.wrap_anthropic(original)
      original.messages.create(claude_ask)

      expect(exporter.finished_spans.size).to eq(1)
      expect(spans).to be_empty
    end

    it "stay on with keep_client_telemetry" do
      Logtide.wrap_anthropic(client, keep_client_telemetry: true).messages.create(claude_ask)

      expect(exporter.finished_spans.size).to eq(1)
      expect(spans.size).to eq(1)
    end

    it "stay on while the SDK is not initialised" do
      wrapped = Logtide.wrap_anthropic(client)
      Logtide.close
      Logtide.reset!
      wrapped.messages.create(claude_ask)

      expect(exporter.finished_spans.size).to eq(1)
    end

    it "are off for streams, threads and tool runners too" do
      provider.reply_with(AIFixtures.message_stream, { json: AIFixtures.message })
      wrapped = Logtide.wrap_anthropic(client)

      wrapped.messages.stream(claude_ask).until_done
      wrapped.beta.messages.thread(claude_ask.except(:messages)).send_message({ role: :user, content: "a" })
      wrapped.beta.messages.tool_runner(claude_ask).each_message { nil }

      expect(exporter.finished_spans).to be_empty
      expect(spans.size).to eq(3)
    end
  end
end
