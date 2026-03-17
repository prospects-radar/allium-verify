# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe Allium::Parser do
  def parse(source)
    Allium.parse(source)
  end

  def declarations(source)
    parse(source).declarations
  end

  def first_decl(source)
    declarations(source).first
  end

  describe "entity declarations" do
    it "parses a minimal entity" do
      decl = first_decl("entity Foo {}")
      expect(decl).to be_a(Allium::AST::EntityDecl)
      expect(decl.name).to eq("Foo")
    end

    it "parses entity with a string field" do
      decl = first_decl("entity User {\n  name: String\n}")
      expect(decl.fields.length).to eq(1)
      expect(decl.fields.first.name).to eq("name")
      expect(decl.fields.first.type_expr).to be_a(Allium::AST::SimpleType)
      expect(decl.fields.first.type_expr.name).to eq("String")
    end

    it "parses optional field with ?" do
      decl = first_decl("entity User {\n  bio: String?\n}")
      field = decl.fields.first
      expect(field.optional).to be(true)
      expect(field.type_expr).to be_a(Allium::AST::OptionalType)
    end

    it "parses a derived value" do
      decl = first_decl("entity User {\n  active: status = \"active\"\n}")
      expect(decl.derived_values.length).to eq(1)
      dv = decl.derived_values.first
      expect(dv.name).to eq("active")
    end

    it "parses external entity" do
      decl = first_decl("external entity Account {}")
      expect(decl.external).to be(true)
    end

    it "parses inline enum type (union type)" do
      decl = first_decl("entity Prospect {\n  status: pending | active | archived\n}")
      field = decl.fields.first
      expect(field.type_expr).to be_a(Allium::AST::UnionType)
      expect(field.type_expr.members).to include("pending", "active", "archived")
    end

    it "parses collection types" do
      decl = first_decl("entity Company {\n  tags: List<String>\n}")
      field = decl.fields.first
      expect(field.type_expr).to be_a(Allium::AST::CollectionType)
      expect(field.type_expr.collection_kind).to eq("List")
    end
  end

  describe "value declarations" do
    it "parses a value declaration" do
      decl = first_decl("value ContactInfo {\n  email: Email\n}")
      expect(decl).to be_a(Allium::AST::ValueDecl)
      expect(decl.name).to eq("ContactInfo")
    end

    it "parses value with derived values" do
      source = "value Score {\n  raw: Integer\n  normalized: raw / 100\n}"
      decl = first_decl(source)
      expect(decl.derived_values.length).to eq(1)
    end
  end

  describe "enum declarations" do
    it "parses a standalone enum" do
      decl = first_decl("enum Status { pending | active | archived }")
      expect(decl).to be_a(Allium::AST::EnumDecl)
      expect(decl.name).to eq("Status")
      expect(decl.values).to include("pending", "active", "archived")
    end
  end

  describe "config declarations" do
    it "parses a config block" do
      source = "config {\n  max_score: Integer = 100\n}"
      decl = first_decl(source)
      expect(decl).to be_a(Allium::AST::ConfigDecl)
      expect(decl.entries.first.name).to eq("max_score")
    end

    it "parses config default value" do
      source = "config {\n  threshold: Decimal = 0.5\n}"
      decl = first_decl(source)
      expect(decl.entries.first.default_value).to be_a(Allium::AST::DecimalLiteral)
      expect(decl.entries.first.default_value.value).to eq(0.5)
    end
  end

  describe "rule declarations" do
    it "parses a basic rule" do
      source = "rule CreateUser {}"
      decl = first_decl(source)
      expect(decl).to be_a(Allium::AST::RuleDecl)
      expect(decl.name).to eq("CreateUser")
    end

    it "parses a rule with requires clause" do
      source = "rule ValidateUser {\n  requires name exists\n}"
      decl = first_decl(source)
      expect(decl.requires_clauses).not_to be_empty
    end

    it "parses a rule with when clause" do
      source = "rule ProcessEvent {\n  when e: Event.created\n}"
      decl = first_decl(source)
      expect(decl.when_clause).not_to be_nil
    end
  end

  describe "use declarations" do
    it "parses a use declaration" do
      decl = first_decl('use "other_module" as other')
      expect(decl).to be_a(Allium::AST::UseDecl)
      expect(decl.path).to eq("other_module")
      expect(decl.alias_name).to eq("other")
    end
  end

  describe "multiple declarations" do
    it "parses multiple top-level declarations" do
      source = "entity Foo {}\nentity Bar {}"
      decls = declarations(source)
      expect(decls.length).to eq(2)
      expect(decls.map(&:name)).to eq(%w[Foo Bar])
    end

    it "returns module with correct filename" do
      ast = parse("entity Foo {}")
      expect(ast).to be_a(Allium::AST::Module)
    end
  end

  describe "expressions" do
    def parse_entity_with_derived(expr_source)
      source = "entity X {\n  val: #{expr_source}\n}"
      decl = first_decl(source)
      decl.derived_values.first
    end

    it "parses integer literal" do
      dv = parse_entity_with_derived("42")
      expect(dv.expression).to be_a(Allium::AST::IntegerLiteral)
      expect(dv.expression.value).to eq(42)
    end

    it "parses string literal" do
      dv = parse_entity_with_derived('"hello"')
      expect(dv.expression).to be_a(Allium::AST::StringLiteral)
      expect(dv.expression.value).to eq("hello")
    end

    it "parses boolean true literal" do
      dv = parse_entity_with_derived("true")
      expect(dv.expression).to be_a(Allium::AST::BooleanLiteral)
      expect(dv.expression.value).to be(true)
    end

    it "parses boolean false literal" do
      dv = parse_entity_with_derived("false")
      expect(dv.expression).to be_a(Allium::AST::BooleanLiteral)
      expect(dv.expression.value).to be(false)
    end

    it "parses null literal" do
      dv = parse_entity_with_derived("null")
      expect(dv.expression).to be_a(Allium::AST::NullLiteral)
    end

    it "parses now literal" do
      dv = parse_entity_with_derived("now")
      expect(dv.expression).to be_a(Allium::AST::NowLiteral)
    end

    it "parses binary comparison" do
      dv = parse_entity_with_derived("score >= 80")
      expect(dv.expression).to be_a(Allium::AST::BinaryOp)
      expect(dv.expression.operator).to eq(:gte)
    end

    it "parses logical and" do
      dv = parse_entity_with_derived("a and b")
      expect(dv.expression).to be_a(Allium::AST::BinaryOp)
      expect(dv.expression.operator).to eq(:and)
    end

    it "parses logical or" do
      dv = parse_entity_with_derived("a or b")
      expect(dv.expression).to be_a(Allium::AST::BinaryOp)
      expect(dv.expression.operator).to eq(:or)
    end

    it "parses not expression" do
      dv = parse_entity_with_derived("not active")
      expect(dv.expression).to be_a(Allium::AST::UnaryOp)
      expect(dv.expression.operator).to eq(:not)
    end

    it "parses duration expression" do
      dv = parse_entity_with_derived("24.hours")
      expect(dv.expression).to be_a(Allium::AST::DurationExpr)
      expect(dv.expression.amount).to eq(24)
      expect(dv.expression.unit).to eq("hours")
    end

    it "parses in expression" do
      dv = parse_entity_with_derived("status in [active, inactive]")
      expect(dv.expression).to be_a(Allium::AST::InExpr)
    end

    it "parses field access" do
      dv = parse_entity_with_derived("company.name")
      expect(dv.expression).to be_a(Allium::AST::FieldAccess)
      expect(dv.expression.field).to eq("name")
    end
  end

  describe "error recovery" do
    it "recovers from a parse error and continues" do
      source = "entity {}\nentity Valid {}"
      parser_instance = described_class.new(
        Allium::Lexer.new(source).tokenize
      )
      ast = parser_instance.parse
      # Should have recovered and parsed the valid entity
      valid_decl = ast.declarations.find { |d| d.respond_to?(:name) && d.name == "Valid" }
      expect(valid_decl).not_to be_nil
    end

    it "collects errors without raising" do
      source = "entity { invalid }"
      expect { Allium.parse(source) }.not_to raise_error
    end
  end
end
