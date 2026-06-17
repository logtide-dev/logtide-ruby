# frozen_string_literal: true

# Spec section 006: every captured body must validate against
# schemas/log-entry.schema.json, in addition to the per-scenario assertions.
RSpec.describe "wire schema conformance" do
  let(:batcher) { FakeBatcher.new }

  def client(**options)
    Logtide::Client.new(
      Logtide::Configuration.new(dsn: "https://lp_k@h", service: "svc", **options),
      batcher: batcher
    )
  end

  it "a basic log complies with the schema" do
    client.capture_log("info", "hello", { "k" => "v" }, scope: Logtide::Scope.new)

    expect(batcher.events.last).to comply_with_wire_schema
  end

  it "a fully populated entry complies with the schema" do
    scope = Logtide::Scope.new
    scope.set_tag("env", "prod")
    scope.set_user(id: "u1", email: "a@b.c")
    scope.set_session_id("11111111-1111-4111-8111-111111111111")
    scope.set_trace_context("a" * 32, "b" * 16)
    scope.add_breadcrumb(Logtide::Breadcrumb.new(type: "http", category: "request", message: "GET /"))

    client(release: "1.2.3").capture_log("warn", "boom", { "extra" => 1 }, scope: scope)

    expect(batcher.events.last).to comply_with_wire_schema
  end

  it "an exception entry complies with the schema" do
    error =
      begin
        raise ArgumentError, "kaboom"
      rescue ArgumentError => e
        e
      end

    client.capture_exception(error, scope: Logtide::Scope.new)

    expect(batcher.events.last).to comply_with_wire_schema
  end

  it "a maxed-out Event.to_wire complies with the schema" do
    event = Logtide::Event.new(
      service: "s", level: "critical", message: "m",
      metadata: { "k" => "v" }, tags: { "a" => "b" }, user: { "id" => "u" },
      breadcrumbs: [Logtide::Breadcrumb.new(message: "x").to_h],
      exception: { "type" => "E", "message" => "x", "language" => "ruby" },
      event_id: "a" * 32, release: "1.0", environment: "production", server_name: "host",
      trace_id: "a" * 32, span_id: "b" * 16, session_id: "11111111-1111-4111-8111-111111111111"
    )

    expect(event.to_wire).to comply_with_wire_schema
  end
end
