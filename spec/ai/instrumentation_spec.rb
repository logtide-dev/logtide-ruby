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

    def call(**traces)
      provider.reply_with(json: AIFixtures.message)
      client = Anthropic::Client.new(api_key: "k", base_url: provider.url,
                                     open_telemetry: { tracer_provider: tracer_provider, **traces })
      Logtide.wrap_anthropic(client).messages.create(claude_ask)
    end

    it "would count the call twice if left on" do
      call

      expect(exporter.finished_spans.size).to eq(1)
      expect(spans.size).to eq(1)
    end

    it "are turned off per client, leaving ours" do
      call(traces: { enabled: false })

      expect(exporter.finished_spans).to be_empty
      expect(spans.size).to eq(1)
    end

    it "are turned off by ANTHROPIC_OPEN_TELEMETRY=false" do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("ANTHROPIC_OPEN_TELEMETRY").and_return("false")
      allow(OpenTelemetry).to receive(:tracer_provider).and_return(tracer_provider)
      provider.reply_with(json: AIFixtures.message)
      client = Anthropic::Client.new(api_key: "k", base_url: provider.url)
      Logtide.wrap_anthropic(client).messages.create(claude_ask)

      expect(exporter.finished_spans).to be_empty
      expect(spans.size).to eq(1)
    end
  end
end
