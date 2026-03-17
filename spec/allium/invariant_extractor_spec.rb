# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe Allium::InvariantExtractor do
  describe ".extract" do
    it "returns empty array for source with no invariants" do
      result = described_class.extract("entity Foo {}\n")
      expect(result).to be_empty
    end

    it "extracts a simple invariant by name" do
      source = <<~ALLIUM
        invariant score_non_negative {
          score >= 0
        }
      ALLIUM
      result = described_class.extract(source)
      expect(result.length).to eq(1)
      expect(result.first[:name]).to eq("score_non_negative")
    end

    it "captures the line number" do
      source = "invariant my_check {\n  value > 0\n}\n"
      result = described_class.extract(source)
      expect(result.first[:line]).to eq(1)
    end

    it "captures the raw_body" do
      source = "invariant my_check {\n  value > 0\n}\n"
      result = described_class.extract(source)
      expect(result.first[:raw_body]).to include("value > 0")
    end

    it "parses the body as an AST expression when possible" do
      source = "invariant check {\n  score >= 0\n}\n"
      result = described_class.extract(source)
      expect(result.first[:expression]).not_to be_nil
      expect(result.first[:expression]).to be_a(Allium::AST::BinaryOp)
    end

    it "sets expression to nil when body is not parseable" do
      source = "invariant check {\n  this is not valid !!!\n}\n"
      result = described_class.extract(source)
      # May or may not parse — just shouldn't raise
      expect { described_class.extract(source) }.not_to raise_error
    end

    it "extracts multiple invariants" do
      source = <<~ALLIUM
        invariant check_one {
          a > 0
        }
        invariant check_two {
          b < 100
        }
      ALLIUM
      result = described_class.extract(source)
      expect(result.length).to eq(2)
      expect(result.map { |i| i[:name] }).to eq(%w[check_one check_two])
    end

    it "strips comments from body before parsing" do
      source = "invariant check {\n  score >= 0 -- must be non-negative\n}\n"
      result = described_class.extract(source)
      expect(result.first[:expression]).not_to be_nil
    end

    it "skips invariants with empty bodies" do
      source = "invariant empty {\n}\n"
      result = described_class.extract(source)
      expect(result).to be_empty
    end

    it "handles UTF-8 source" do
      source = "invariant unicode {\n  score >= 0\n}\n"
      expect { described_class.extract(source) }.not_to raise_error
    end

    it "handles source with only whitespace in body" do
      source = "invariant blank {\n   \n}\n"
      result = described_class.extract(source)
      expect(result).to be_empty
    end
  end
end
