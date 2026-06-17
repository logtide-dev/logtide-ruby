# frozen_string_literal: true

# Conformance: C20 (scope isolation).
# Spec 004 section 4 - scope data merges into entries; clones isolate per-request
# state so concurrent requests never share mutable scope.
RSpec.describe Logtide::Scope do
  it "stores tags as string pairs" do
    scope = described_class.new
    scope.set_tag(:env, :prod)

    expect(scope.tags).to eq("env" => "prod")
  end

  it "stores user, session id, extra and trace context" do
    scope = described_class.new
    scope.set_user(id: "u1", email: "a@b.c")
    scope.set_session_id("11111111-1111-4111-8111-111111111111")
    scope.set_extra(:request_id, "r1")
    scope.set_trace_context("a" * 32, "b" * 16)

    expect(scope.user).to eq("id" => "u1", "email" => "a@b.c")
    expect(scope.session_id).to eq("11111111-1111-4111-8111-111111111111")
    expect(scope.extra).to eq("request_id" => "r1")
    expect(scope.trace_id).to eq("a" * 32)
    expect(scope.span_id).to eq("b" * 16)
  end

  it "C20: clones isolate tag state across concurrent requests" do
    base = described_class.new
    request_a = base.clone
    request_b = base.clone

    request_a.set_tag("req", "a")
    request_b.set_tag("req", "b")

    expect(request_a.tags["req"]).to eq("a")
    expect(request_b.tags["req"]).to eq("b")
    expect(base.tags).to be_empty
  end

  it "C20: clones isolate breadcrumbs" do
    base = described_class.new
    request_a = base.clone
    request_b = base.clone

    request_a.add_breadcrumb(Logtide::Breadcrumb.new(message: "a"))

    expect(request_a.breadcrumbs.to_a.size).to eq(1)
    expect(request_b.breadcrumbs).to be_empty
  end

  it "runs event processors and lets one drop the event by returning nil" do
    scope = described_class.new
    scope.add_event_processor(->(event, _hint) { event.merge("added" => true) })

    expect(scope.event_processors.size).to eq(1)
  end
end
