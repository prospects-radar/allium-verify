# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe Allium::RuleMethodResolver do
  def rule_decl(name)
    ast = Allium.parse("rule #{name} {}")
    ast.declarations.first
  end

  def model_with_methods(*method_names)
    klass = Class.new
    method_names.each do |m|
      klass.define_method(m) { }
    end
    klass
  end

  describe ".to_snake_case" do
    it "converts simple CamelCase" do
      expect(described_class.to_snake_case("CreateUser")).to eq("create_user")
    end

    it "converts multi-word CamelCase" do
      expect(described_class.to_snake_case("ProcessInboundEmail")).to eq("process_inbound_email")
    end

    it "handles consecutive uppercase letters" do
      expect(described_class.to_snake_case("GenerateHTMLReport")).to eq("generate_html_report")
    end

    it "handles already snake_case" do
      expect(described_class.to_snake_case("already_snake")).to eq("already_snake")
    end

    it "handles single word" do
      expect(described_class.to_snake_case("Activate")).to eq("activate")
    end
  end

  describe ".resolve" do
    context "direct snake_case conversion" do
      it "resolves method when snake_case version exists" do
        model = model_with_methods("create_user")
        result = described_class.resolve(rule_decl("CreateUser"), model, annotations: {})
        expect(result).to eq("create_user")
      end

      it "resolves bang method when snake_case! version exists" do
        model = model_with_methods("activate!")
        result = described_class.resolve(rule_decl("Activate"), model, annotations: {})
        expect(result).to eq("activate!")
      end
    end

    context "prefix stripping" do
      it "strips Create prefix and finds base method" do
        model = model_with_methods("user")
        result = described_class.resolve(rule_decl("CreateUser"), model, annotations: {})
        expect(result).to eq("user")
      end

      it "strips Update prefix" do
        model = model_with_methods("update_score")
        result = described_class.resolve(rule_decl("UpdateScore"), model, annotations: {})
        # 'update_score' matches direct snake_case conversion first
        expect(result).to eq("update_score")
      end

      it "strips Process prefix and finds bang method" do
        model = model_with_methods("inbound_email!")
        result = described_class.resolve(rule_decl("ProcessInboundEmail"), model, annotations: {})
        expect(result).to eq("inbound_email!")
      end

      it "strips Delete prefix" do
        model = model_with_methods("account")
        result = described_class.resolve(rule_decl("DeleteAccount"), model, annotations: {})
        expect(result).to eq("account")
      end

      it "strips Record prefix" do
        model = model_with_methods("failure!")
        result = described_class.resolve(rule_decl("RecordFailure"), model, annotations: {})
        expect(result).to eq("failure!")
      end

      it "strips Complete prefix" do
        model = model_with_methods("complete_order")
        result = described_class.resolve(rule_decl("CompleteOrder"), model, annotations: {})
        # direct snake_case matches
        expect(result).to eq("complete_order")
      end
    end

    context "@method annotation override" do
      it "uses @method annotation when present and method exists" do
        model = model_with_methods("custom_action")
        annotations = { 1 => { "method" => "custom_action" } }
        result = described_class.resolve(rule_decl("CreateSomething"), model, annotations: annotations)
        expect(result).to eq("custom_action")
      end

      it "tries bang variant of annotated method" do
        model = model_with_methods("custom_action!")
        annotations = { 1 => { "method" => "custom_action" } }
        result = described_class.resolve(rule_decl("CreateSomething"), model, annotations: annotations)
        expect(result).to eq("custom_action!")
      end

      it "returns nil when annotated method does not exist on model" do
        model = model_with_methods("other_method")
        annotations = { 1 => { "method" => "nonexistent_method" } }
        result = described_class.resolve(rule_decl("CreateSomething"), model, annotations: annotations)
        expect(result).to be_nil
      end
    end

    context "when method does not exist" do
      it "returns nil when no matching method can be found" do
        model = Class.new  # no methods defined
        result = described_class.resolve(rule_decl("CreateSomething"), model, annotations: {})
        expect(result).to be_nil
      end
    end

    context "priority" do
      it "prefers direct snake_case match over prefix stripping" do
        model = model_with_methods("create_user", "user")
        result = described_class.resolve(rule_decl("CreateUser"), model, annotations: {})
        expect(result).to eq("create_user")
      end

      it "prefers annotation over all other strategies" do
        model = model_with_methods("create_user", "annotated_method")
        annotations = { 1 => { "method" => "annotated_method" } }
        result = described_class.resolve(rule_decl("CreateUser"), model, annotations: annotations)
        expect(result).to eq("annotated_method")
      end
    end
  end
end
