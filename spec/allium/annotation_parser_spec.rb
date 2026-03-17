# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe Allium::AnnotationParser do
  describe ".parse" do
    it "returns empty hash for source with no annotations" do
      result = described_class.parse("entity Foo {}\n")
      expect(result).to be_empty
    end

    it "parses a trailing inline annotation" do
      source = "active: enabled = true  -- @rails: enabled?\n"
      result = described_class.parse(source)
      expect(result[1]).to include("rails" => "enabled?")
    end

    it "parses a preceding-line annotation" do
      source = "-- @rails: enabled?\nactive: enabled = true\n"
      result = described_class.parse(source)
      expect(result[1]).to include("rails" => "enabled?")
    end

    it "parses @model annotation" do
      source = "entity Prospect {}  -- @model: ProspectRecord\n"
      result = described_class.parse(source)
      expect(result[1]["model"]).to eq("ProspectRecord")
    end

    it "parses @validates annotation" do
      source = "-- @validates: AddonPrice\nrule ValidateAddonPricing {}\n"
      result = described_class.parse(source)
      expect(result[1]["validates"]).to eq("AddonPrice")
    end

    it "parses @unique annotation" do
      source = "require stripe_price_id unique  -- @unique: global\n"
      result = described_class.parse(source)
      expect(result[1]["unique"]).to eq("global")
    end

    it "parses @implies annotation" do
      source = "require provider_type = smtp implies smtp_host exists  -- @implies: provider_type=smtp\n"
      result = described_class.parse(source)
      expect(result[1]["implies"]).to eq("provider_type=smtp")
    end

    it "parses @transition annotation" do
      source = "-- @transition: pending -> processing\nrule ProcessEmail {}\n"
      result = described_class.parse(source)
      expect(result[1]["transition"]).to eq("pending -> processing")
    end

    it "normalizes annotation keys to lowercase" do
      source = "entity Foo {}  -- @Rails: something\n"
      result = described_class.parse(source)
      expect(result[1]).to have_key("rails")
    end

    it "strips whitespace from annotation values" do
      source = "entity Foo {}  -- @rails:  my_method  \n"
      result = described_class.parse(source)
      expect(result[1]["rails"]).to eq("my_method")
    end

    it "parses multiple annotations on different lines" do
      source = "line1 -- @rails: foo\nline2 -- @model: Bar\n"
      result = described_class.parse(source)
      expect(result[1]["rails"]).to eq("foo")
      expect(result[2]["model"]).to eq("Bar")
    end

    it "handles multi-line source with annotations on specific lines" do
      source = <<~ALLIUM
        entity Foo {
          active: enabled = true  -- @rails: active?
        }
      ALLIUM
      result = described_class.parse(source)
      line2_annotation = result[2]
      expect(line2_annotation).to include("rails" => "active?")
    end
  end

  describe ".lookup" do
    let(:annotations) do
      {
        5  => { "rails" => "my_method" },
        10 => { "model" => "MyModel" }
      }
    end

    it "returns the annotation on the exact line" do
      expect(described_class.lookup(annotations, 5, "rails")).to eq("my_method")
    end

    it "falls back to the preceding line" do
      # Line 6 has nothing, but line 5 has 'rails'
      expect(described_class.lookup(annotations, 6, "rails")).to eq("my_method")
    end

    it "returns nil when no annotation for the key exists" do
      expect(described_class.lookup(annotations, 3, "rails")).to be_nil
    end

    it "returns nil when line is nil" do
      expect(described_class.lookup(annotations, nil, "rails")).to be_nil
    end

    it "checks own line before preceding line" do
      annotations_with_both = {
        4 => { "rails" => "preceding_method" },
        5 => { "rails" => "exact_method" }
      }
      expect(described_class.lookup(annotations_with_both, 5, "rails")).to eq("exact_method")
    end
  end
end
