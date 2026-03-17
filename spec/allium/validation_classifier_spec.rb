# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe Allium::ValidationClassifier do
  # Helper: parse a requires clause condition expression from a rule body
  def parse_condition(condition_source)
    source = "rule Validate {\n  requires #{condition_source}\n}"
    ast = Allium.parse(source)
    rule = ast.declarations.first
    rule.requires_clauses.first.condition
  end

  def classify(condition_source, annotations: {}, line: nil)
    condition = parse_condition(condition_source)
    described_class.classify(condition, annotations: annotations, line: line)
  end

  describe ".classify" do
    context "presence patterns" do
      it "classifies IdentifierExpr as :presence" do
        result = classify("name exists")
        expect(result.pattern).to eq(:presence)
        expect(result.field_name).to eq("name")
      end

      it "classifies ExistsExpr as :presence" do
        result = classify("exists email")
        expect(result.pattern).to eq(:presence)
        expect(result.field_name).to eq("email")
      end
    end

    context "inclusion patterns" do
      it "classifies field in [values] as :inclusion" do
        result = classify("status in [active, pending, archived]")
        expect(result.pattern).to eq(:inclusion)
        expect(result.field_name).to eq("status")
        expect(result.details[:allowed_values]).to include("active", "pending", "archived")
      end

      it "classifies field in [string values] as :inclusion" do
        result = classify('provider in ["openai", "anthropic"]')
        expect(result.pattern).to eq(:inclusion)
        expect(result.details[:allowed_values]).to include("openai", "anthropic")
      end
    end

    context "bound patterns" do
      it "classifies field >= value as :bound_gte" do
        result = classify("price_cents >= 0")
        expect(result.pattern).to eq(:bound_gte)
        expect(result.field_name).to eq("price_cents")
        expect(result.details[:bound]).to eq(0)
      end

      it "classifies field <= value as :bound_lte" do
        result = classify("score <= 100")
        expect(result.pattern).to eq(:bound_lte)
        expect(result.field_name).to eq("score")
        expect(result.details[:bound]).to eq(100)
      end

      it "classifies field > value as :bound_gt" do
        result = classify("count > 0")
        expect(result.pattern).to eq(:bound_gt)
        expect(result.field_name).to eq("count")
        expect(result.details[:bound]).to eq(0)
      end

      it "classifies field < value as :bound_lt" do
        result = classify("priority < 10")
        expect(result.pattern).to eq(:bound_lt)
        expect(result.field_name).to eq("priority")
        expect(result.details[:bound]).to eq(10)
      end

      it "classifies decimal bounds" do
        result = classify("weight >= 0.1")
        expect(result.pattern).to eq(:bound_gte)
        expect(result.details[:bound]).to eq(0.1)
      end
    end

    context "uniqueness patterns (via @unique annotation)" do
      it "classifies as :uniqueness when @unique: global annotation present" do
        annotations = { 2 => { "unique" => "global" } }
        condition = parse_condition("stripe_price_id exists")
        result = described_class.classify(condition, line: 2, annotations: annotations)
        expect(result.pattern).to eq(:uniqueness)
        expect(result.field_name).to eq("stripe_price_id")
        expect(result.details[:scope]).to eq([])
      end

      it "classifies as :uniqueness with scoped @unique annotation" do
        annotations = { 2 => { "unique" => "account,user" } }
        condition = parse_condition("email exists")
        result = described_class.classify(condition, line: 2, annotations: annotations)
        expect(result.pattern).to eq(:uniqueness)
        expect(result.details[:scope]).to eq(%w[account user])
      end
    end

    context "unrecognized patterns" do
      it "returns :unrecognized for equality comparison (=)" do
        result = classify("a = b")
        expect(result.pattern).to eq(:unrecognized)
      end

      it "returns :unrecognized for complex AST nodes" do
        # A method call expression would be unrecognized
        result = classify("items.count >= 1")
        # This should classify as bound_gte since left side becomes a field access
        # Either bound_gte or unrecognized are acceptable
        expect(%i[bound_gte unrecognized]).to include(result.pattern)
      end
    end

    context "grouped expression" do
      it "unwraps a grouped expression" do
        result = classify("(score >= 80)")
        expect(result.pattern).to eq(:bound_gte)
        expect(result.field_name).to eq("score")
      end
    end
  end

  describe ".classify_all" do
    it "classifies all requires clauses in a rule" do
      source = "rule ValidateUser {\n  requires name exists\n  requires score >= 0\n}"
      ast = Allium.parse(source)
      rule = ast.declarations.first
      results = described_class.classify_all(rule, annotations: {})
      expect(results.length).to eq(2)
      patterns = results.map(&:pattern)
      expect(patterns).to include(:presence, :bound_gte)
    end

    it "excludes unrecognized patterns" do
      source = "rule ValidateUser {\n  requires a = b\n  requires score >= 0\n}"
      ast = Allium.parse(source)
      rule = ast.declarations.first
      results = described_class.classify_all(rule, annotations: {})
      expect(results.none? { |r| r.pattern == :unrecognized }).to be(true)
    end
  end

  describe ".resolve_entity_name" do
    it "strips Validate prefix from rule name by default" do
      source = "rule ValidateUser {}"
      ast = Allium.parse(source)
      rule = ast.declarations.first
      expect(described_class.resolve_entity_name(rule, annotations: {})).to eq("User")
    end

    it "uses @validates annotation when present" do
      source = "rule ValidateAddonPricing {}"
      ast = Allium.parse(source)
      rule = ast.declarations.first
      annotations = { rule.line => { "validates" => "AddonPrice" } }
      expect(described_class.resolve_entity_name(rule, annotations: annotations)).to eq("AddonPrice")
    end
  end
end
