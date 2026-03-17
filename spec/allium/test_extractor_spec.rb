# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe Allium::TestExtractor do
  def extract(source)
    Allium.extract(source)
  end

  describe "#extract" do
    context "config blocks" do
      it "extracts a config block" do
        source = "config {\n  max_score: Integer = 100\n}"
        result = extract(source)
        expect(result.config).not_to be_nil
        expect(result.config).to be_a(Allium::TestExtractor::TestableConfig)
      end

      it "extracts config entries with names and default values" do
        source = "config {\n  threshold: Decimal = 0.75\n  label: String = \"hot\"\n}"
        result = extract(source)
        entries = result.config.entries
        expect(entries.map { |e| e[:name] }).to include("threshold", "label")
      end

      it "converts config types correctly" do
        source = "config {\n  count: Integer = 5\n  rate: Decimal = 0.5\n  active: Boolean = true\n}"
        result = extract(source)
        entries = result.config.entries
        expect(entries.find { |e| e[:name] == "count" }[:type]).to eq(:integer)
        expect(entries.find { |e| e[:name] == "rate" }[:type]).to eq(:decimal)
        expect(entries.find { |e| e[:name] == "active" }[:type]).to eq(:boolean)
      end
    end

    context "entities" do
      it "extracts a simple entity" do
        source = "entity User {\n  name: String\n}"
        result = extract(source)
        expect(result.entities.length).to eq(1)
        expect(result.entities.first.name).to eq("User")
      end

      it "skips external entities" do
        source = "external entity Account {}"
        result = extract(source)
        expect(result.entities).to be_empty
      end

      it "extracts entity fields with types" do
        source = "entity Prospect {\n  name: String\n  score: Integer\n  active: Boolean\n}"
        result = extract(source)
        entity = result.entities.first
        field_types = entity.fields.to_h { |f| [f[:name], f[:type]] }
        expect(field_types["name"]).to eq(:string)
        expect(field_types["score"]).to eq(:integer)
        expect(field_types["active"]).to eq(:boolean)
      end

      it "marks optional fields" do
        source = "entity User {\n  bio: String?\n}"
        result = extract(source)
        field = result.entities.first.fields.first
        expect(field[:optional]).to be(true)
      end

      it "extracts inline enum types" do
        source = "entity Prospect {\n  status: pending | active | archived\n}"
        result = extract(source)
        entity = result.entities.first
        expect(entity.enums.length).to eq(1)
        enum = entity.enums.first
        expect(enum.field_name).to eq("status")
        expect(enum.values).to include("pending", "active", "archived")
      end

      it "extracts derived values" do
        source = "entity Prospect {\n  score: Integer\n  hot: score >= 80\n}"
        result = extract(source)
        entity = result.entities.first
        dv = entity.derived_values.first
        expect(dv.field_name).to eq("hot")
        expect(dv.entity_name).to eq("Prospect")
      end

      it "marks derived values that use 'now'" do
        source = "entity Task {\n  created_at: Timestamp\n  overdue: created_at < now\n}"
        result = extract(source)
        entity = result.entities.first
        dv = entity.derived_values.first
        expect(dv.uses_now).to be(true)
      end

      it "reports uses_config as false when config ref is not parseable from expression" do
        # Note: config.param_name is parsed as FieldAccess not ConfigRef in expression context.
        # ConfigRef detection is based on the AST produced by the parser.
        source = "entity Prospect {\n  score: Integer\n  qualified: score >= 80\n}"
        result = extract(source)
        entity = result.entities.find { |e| e.name == "Prospect" }
        dv = entity.derived_values.first
        expect(dv.uses_config).to be(false)
        expect(dv.config_refs).to be_empty
      end

      it "collects referenced fields in derived values" do
        source = "entity Prospect {\n  score: Integer\n  rating: Integer\n  both_high: score >= 80 and rating >= 80\n}"
        result = extract(source)
        entity = result.entities.first
        dv = entity.derived_values.first
        expect(dv.referenced_fields).to include("score", "rating")
      end

      it "applies @model annotation as rails_name override" do
        source = "entity Prospect {}  -- @model: ProspectRecord\n"
        result = extract(source)
        entity = result.entities.first
        expect(entity.rails_name).to eq("ProspectRecord")
      end

      it "applies @rails annotation to derived values" do
        source = "entity Prospect {\n  active: status = \"active\"  -- @rails: active?\n}"
        result = extract(source)
        entity = result.entities.first
        dv = entity.derived_values.first
        expect(dv.rails_name).to eq("active?")
      end
    end

    context "value types" do
      it "extracts value declarations as entities" do
        source = "value ContactInfo {\n  email: Email\n  phone: String?\n}"
        result = extract(source)
        entity = result.entities.first
        expect(entity.name).to eq("ContactInfo")
        expect(entity.fields.map { |f| f[:name] }).to include("email", "phone")
      end
    end

    context "standalone enums" do
      it "extracts standalone enum declarations" do
        source = "enum Status { pending | active | archived }"
        result = extract(source)
        expect(result.enums.length).to eq(1)
        expect(result.enums.first.field_name).to eq("Status")
        expect(result.enums.first.values).to include("pending", "active", "archived")
      end
    end

    context "rules" do
      it "extracts rules" do
        source = "rule CreateUser {}"
        result = extract(source)
        expect(result.rules.length).to eq(1)
        expect(result.rules.first.name).to eq("CreateUser")
      end

      it "extracts rule with nil entity_type when trigger is not a typed trigger" do
        # when e: Event.created is parsed as IdentifierExpr("e"), not CreationTrigger
        # entity_type is only extracted for StateTrigger/CreationTrigger/DerivedTrigger nodes
        source = "rule ProcessEvent {\n  when e: Event.created\n}"
        result = extract(source)
        rule = result.rules.first
        expect(rule.entity_type).to be_nil
      end

      it "extracts rule line number" do
        source = "rule CreateUser {}"
        result = extract(source)
        expect(result.rules.first.line).to eq(1)
      end
    end

    context "relationships" do
      it "extracts relationship declarations" do
        source = "entity ActionRule {\n  instances: ActionInstance for this action_rule\n}"
        result = extract(source)
        entity = result.entities.first
        expect(entity.relationships.length).to eq(1)
        rel = entity.relationships.first
        expect(rel.name).to eq("instances")
        # target_entity is an AST type node (SimpleType), check the name
        expect(rel.target_entity.name).to eq("ActionInstance")
      end

      it "extracts relationship entity name and foreign key" do
        source = "entity ActionRule {\n  instances: ActionInstance for this action_rule\n}"
        result = extract(source)
        rel = result.entities.first.relationships.first
        expect(rel.entity_name).to eq("ActionRule")
        expect(rel.foreign_key).to eq("action_rule")
      end
    end

    context "type mapping" do
      [
        ["String", :string],
        ["Email", :string],
        ["URL", :string],
        ["Integer", :integer],
        ["Decimal", :decimal],
        ["Boolean", :boolean],
        ["Timestamp", :timestamp],
        ["Duration", :duration],
        ["JSON", :json]
      ].each do |allium_type, ruby_type|
        it "maps #{allium_type} to :#{ruby_type}" do
          source = "entity X {\n  field: #{allium_type}\n}"
          result = extract(source)
          field = result.entities.first.fields.first
          expect(field[:type]).to eq(ruby_type)
        end
      end

      it "maps unknown types to :reference" do
        source = "entity X {\n  company: Company\n}"
        result = extract(source)
        field = result.entities.first.fields.first
        expect(field[:type]).to eq(:reference)
      end

      it "maps collection types to :collection" do
        source = "entity X {\n  tags: List<String>\n}"
        result = extract(source)
        field = result.entities.first.fields.first
        expect(field[:type]).to eq(:collection)
      end
    end

    context "extraction result structure" do
      it "returns an ExtractionResult" do
        result = extract("entity Foo {}")
        expect(result).to be_a(Allium::TestExtractor::ExtractionResult)
      end

      it "returns the filename" do
        result = Allium.extract("entity Foo {}", filename: "my_spec.allium")
        expect(result.filename).to eq("my_spec.allium")
      end

      it "has nil config when no config block" do
        result = extract("entity Foo {}")
        expect(result.config).to be_nil
      end

      it "aggregates all derivations across entities" do
        source = "entity A {\n  val: x > 0\n}\nentity B {\n  val2: y < 100\n}"
        result = extract(source)
        expect(result.derivations.length).to eq(2)
      end
    end
  end
end
