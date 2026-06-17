# frozen_string_literal: true

# Conformance: C15 (traceparent inbound), C25 (traceparent outbound).
# Spec 005 sections 1-2 - W3C trace context, 32/16 hex ids, not all-zero.
RSpec.describe Logtide::Tracing do
  describe ".generate_trace_id" do
    it "is 32 lowercase hex chars and not all zero" do
      id = described_class.generate_trace_id

      expect(id).to match(/\A[a-f0-9]{32}\z/)
      expect(id).not_to match(/\A0+\z/)
    end
  end

  describe ".generate_span_id" do
    it "is 16 lowercase hex chars and not all zero" do
      id = described_class.generate_span_id

      expect(id).to match(/\A[a-f0-9]{16}\z/)
      expect(id).not_to match(/\A0+\z/)
    end
  end
end

RSpec.describe Logtide::Tracing::Propagation do
  describe ".parse_traceparent" do
    it "C15: extracts trace id, parent span id and sampled flag" do
      result = described_class.parse_traceparent("00-#{"a" * 32}-#{"b" * 16}-01")

      expect(result.trace_id).to eq("a" * 32)
      expect(result.parent_span_id).to eq("b" * 16)
      expect(result.sampled).to be(true)
    end

    it "reads an unsampled flag" do
      result = described_class.parse_traceparent("00-#{"a" * 32}-#{"b" * 16}-00")

      expect(result.sampled).to be(false)
    end

    it "returns nil for malformed, wrong-length, non-hex or all-zero ids" do
      expect(described_class.parse_traceparent(nil)).to be_nil
      expect(described_class.parse_traceparent("garbage")).to be_nil
      expect(described_class.parse_traceparent("00-#{"a" * 31}-#{"b" * 16}-01")).to be_nil
      expect(described_class.parse_traceparent("00-#{"z" * 32}-#{"b" * 16}-01")).to be_nil
      expect(described_class.parse_traceparent("00-#{"0" * 32}-#{"b" * 16}-01")).to be_nil
      expect(described_class.parse_traceparent("00-#{"a" * 32}-#{"0" * 16}-01")).to be_nil
    end
  end

  describe ".format_traceparent" do
    it "C25: builds a sampled traceparent header" do
      header = described_class.format_traceparent(trace_id: "a" * 32, span_id: "b" * 16, sampled: true)

      expect(header).to eq("00-#{"a" * 32}-#{"b" * 16}-01")
    end

    it "builds an unsampled traceparent header" do
      header = described_class.format_traceparent(trace_id: "a" * 32, span_id: "b" * 16, sampled: false)

      expect(header).to eq("00-#{"a" * 32}-#{"b" * 16}-00")
    end
  end
end
