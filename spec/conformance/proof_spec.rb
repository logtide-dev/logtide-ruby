# frozen_string_literal: true

require "json"
require "socket"

# What a real server received wrong: text in binary strings, the host name,
# large integers, an environment nobody set, warnings for a refused key.
RSpec.describe "what reaches the server" do
  let(:server) { FlakyServer.new }
  let(:clients) { [] }

  after do
    clients.each { |c| c.close(0.2) }
    server.stop
  end

  def client(**options)
    config = Logtide::Configuration.new(
      api_url: server.url, api_key: "lp_k", service: "s", flush_interval: 60, **options
    )
    Logtide::Client.new(config).tap { |c| clients << c }
  end

  # The entries of a client's one log and one span, as the server got them.
  def sent(sdk)
    sdk.flush
    server.received.partition { |entry| entry.key?("message") }
  end

  def binary(text)
    text.dup.force_encoding(Encoding::BINARY)
  end

  def attributes(span)
    span["attributes"].to_h { |a| [a["key"], a["value"]] }
  end

  describe "binary strings holding UTF-8 are text" do
    it "the host name, as the system returns it" do
      allow(Socket).to receive(:gethostname).and_return(binary("web-01.lan"))
      sdk = client
      sdk.capture_log("info", "m")

      logs, = sent(sdk)

      expect(logs.first["hostname"]).to eq("web-01.lan")
      expect(logs.first["metadata"]).to include("hostname" => "web-01.lan", "server_name" => "web-01.lan")
    end

    it "messages, keys and values of logs" do
      sdk = client
      sdk.capture_log("info", binary("héllo 🚀"), { binary("chiavé") => binary("valoré"), "raw" => "\x00\xFF".b })

      logs, = sent(sdk)

      expect(logs.first["message"]).to eq("héllo 🚀")
      expect(logs.first["metadata"]).to include("chiavé" => "valoré", "raw" => "[binary 2 bytes]")
    end

    it "function names and messages of an exception" do
      sdk = client
      error = RuntimeError.new(binary("errorè"))
      location = instance_double(Thread::Backtrace::Location, absolute_path: binary("/app/à.rb"), path: "x",
                                                              label: binary("block in <main>"), lineno: 3)
      allow(error).to receive_messages(backtrace_locations: [location], backtrace: ["/app/à.rb:3", binary("é:1")])

      sdk.capture_exception(error)
      logs, = sent(sdk)

      exception = logs.first["metadata"]["exception"]
      expect(exception["message"]).to eq("errorè")
      expect(exception["stacktrace"].first).to include("function" => "block in <main>", "file" => "/app/à.rb")
      expect(exception["raw"]).to include("é:1")
    end

    it "names, attributes and events of spans" do
      sdk = client
      span = sdk.start_span(binary("opé"), attributes: { binary("ké") => binary("vé"), "raw" => "\xFF".b,
                                                         "list" => [binary("é")] })
      span.add_event(binary("évento"), { "k" => binary("é") })
      span.finish

      _, spans = sent(sdk)

      sent_span = spans.first
      expect(sent_span["name"]).to eq("opé")
      expect(attributes(sent_span)).to include("ké" => { "stringValue" => "vé" },
                                               "raw" => { "stringValue" => "[binary 1 bytes]" },
                                               "list" => { "arrayValue" => { "values" => [{ "stringValue" => "é" }] } })
      expect(sent_span["events"].first["name"]).to eq("évento")
    end
  end

  describe "the host name" do
    def host_of(**options)
      sdk = client(**options)
      sdk.start_span("op").finish
      sdk.capture_log("info", "m")
      logs, = sent(sdk)
      [logs.first["hostname"], logs.first["metadata"]["hostname"], server.resource["host.name"]]
    end

    it "is the hostname option: top level and metadata of logs, host.name of spans" do
      expect(host_of(hostname: "web-01")).to eq(%w[web-01 web-01 web-01])
    end

    it "takes server_name as an alias" do
      expect(host_of(server_name: "old-01")).to eq(%w[old-01 old-01 old-01])
    end

    it "prefers hostname to server_name" do
      expect(host_of(hostname: "web-01", server_name: "old-01")).to eq(%w[web-01 web-01 web-01])
    end

    [{ hostname: "" }, { server_name: "" }, { hostname: "", server_name: "old-01" }].each do |options|
      it "is sent nowhere with #{options}" do
        sdk = client(**options)
        sdk.start_span("op").finish
        sdk.capture_log("info", "m")
        logs, = sent(sdk)

        expect(logs.first).not_to have_key("hostname")
        expect(logs.first["metadata"].keys).not_to include("hostname", "server_name")
        expect(server.resource).not_to have_key("host.name")
      end
    end

    it "lets an entry name another host, within 255 characters at the top level" do
      sdk = client(hostname: "web-01")
      sdk.capture_log("info", "m", { "hostname" => "h" * 300 })
      logs, = sent(sdk)

      expect(logs.first["hostname"]).to eq("h" * 255)
      expect(logs.first["metadata"]["hostname"]).to eq("h" * 300)
      expect(logs.first).to comply_with_wire_schema
    end
  end

  it "sends integers beyond 2^53 as strings" do
    sdk = client
    sdk.capture_log("info", "m", { "at" => 2**53, "over" => (2**53) + 1, "under" => -(2**53) - 1, "list" => [2**80] })
    sdk.start_span("op", attributes: { "at" => 2**53, "over" => (2**53) + 1 }).finish

    logs, spans = sent(sdk)

    expect(logs.first["metadata"]).to include("at" => 2**53, "over" => "9007199254740993",
                                              "under" => "-9007199254740993", "list" => [(2**80).to_s])
    expect(attributes(spans.first)).to include("at" => { "intValue" => 2**53 },
                                               "over" => { "stringValue" => "9007199254740993" })
  end

  it "sends no environment when none was set" do
    sdk = client
    sdk.capture_log("info", "m")
    sdk.start_span("op").finish

    logs, = sent(sdk)

    expect(logs.first["metadata"]).not_to have_key("environment")
    expect(server.resource).not_to have_key("deployment.environment")
  end

  it "warns once for a refused key, over logs, spans and batches" do
    server.mode = 401
    sdk = client(debug: true)
    warnings = []
    allow(sdk).to receive(:warn) { |message| warnings << message }

    3.times do
      sdk.capture_log("info", "m")
      sdk.start_span("op").finish
      sdk.flush
    end

    expect(warnings.size).to eq(1)
    expect(warnings.first).to include("authentication failed (401)")
  end
end
