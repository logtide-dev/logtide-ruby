# frozen_string_literal: true

# Conformance: C21 (breadcrumb ring).
# Spec 003 section 5 - breadcrumbs are oldest-first, capped at max_breadcrumbs.
RSpec.describe Logtide::Breadcrumb do
  describe "#to_h" do
    it "produces the wire shape with an RFC 3339 timestamp" do
      crumb = described_class.new(
        type: "http", category: "request", message: "GET /cart",
        data: { "status_code" => 200 }, level: "info",
        timestamp: Time.utc(2026, 6, 17, 10, 29, 59)
      )

      expect(crumb.to_h).to eq(
        "type" => "http",
        "category" => "request",
        "message" => "GET /cart",
        "data" => { "status_code" => 200 },
        "level" => "info",
        "timestamp" => "2026-06-17T10:29:59.000Z"
      )
    end

    it "defaults type to custom and level to info" do
      crumb = described_class.new(message: "hi")

      expect(crumb.to_h["type"]).to eq("custom")
      expect(crumb.to_h["level"]).to eq("info")
    end
  end
end

RSpec.describe Logtide::BreadcrumbBuffer do
  def crumb(message)
    Logtide::Breadcrumb.new(message: message)
  end

  it "C21: keeps at most max_breadcrumbs, evicting oldest, in chronological order" do
    buffer = described_class.new(3)
    (1..8).each { |i| buffer.add(crumb("c#{i}")) }

    messages = buffer.to_a.map { |c| c.to_h["message"] }
    expect(messages).to eq(%w[c6 c7 c8])
  end

  it "clears its contents" do
    buffer = described_class.new(10)
    buffer.add(crumb("a"))
    buffer.clear

    expect(buffer).to be_empty
  end
end
