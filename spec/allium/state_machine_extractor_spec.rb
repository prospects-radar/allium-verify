# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe Allium::StateMachineExtractor do
  def extract_machines(source)
    ast = Allium.parse(source)
    annotations = Allium::AnnotationParser.parse(source)
    extraction = Allium.extract(source)
    described_class.extract(source, extraction, annotations: annotations, ast_module: ast)
  end

  describe ".extract" do
    context "when no enum fields exist" do
      it "returns empty array" do
        source = "entity User {\n  name: String\n}"
        expect(extract_machines(source)).to be_empty
      end
    end

    context "when enum field has fewer than 3 values" do
      it "ignores binary flag fields" do
        source = "entity User {\n  active: yes | no\n}"
        expect(extract_machines(source)).to be_empty
      end
    end

    context "when entity has 3+ value enum field" do
      let(:source) do
        <<~ALLIUM
          entity Prospect {
            status: pending | active | archived | deleted
          }

          rule ActivateProspect {
            when p: Prospect.status becomes active
            ensures set p.status = active
          }
        ALLIUM
      end

      it "detects the state machine" do
        machines = extract_machines(source)
        expect(machines).not_to be_empty
      end

      it "identifies the entity name" do
        machines = extract_machines(source)
        machine = machines.find { |m| m.entity_name == "Prospect" }
        expect(machine).not_to be_nil
      end

      it "identifies the field name" do
        machines = extract_machines(source)
        machine = machines.find { |m| m.entity_name == "Prospect" }
        expect(machine.field_name).to eq("status")
      end

      it "collects all states" do
        machines = extract_machines(source)
        machine = machines.find { |m| m.entity_name == "Prospect" }
        expect(machine.states).to include("pending", "active", "archived", "deleted")
      end
    end

    context "annotation-based transition extraction" do
      let(:source) do
        <<~ALLIUM
          entity Email {
            status: pending | processing | completed | error
          }

          -- @transition: pending -> processing
          rule ProcessEmail {}

          -- @transition: processing -> completed
          rule CompleteEmail {}

          -- @transition: * -> error
          rule MarkError {}
        ALLIUM
      end

      it "extracts annotated transitions" do
        machines = extract_machines(source)
        machine = machines.find { |m| m.entity_name == "Email" }
        expect(machine).not_to be_nil
        expect(machine.transitions).not_to be_empty
      end

      it "creates a transition from pending to processing" do
        machines = extract_machines(source)
        machine = machines.find { |m| m.entity_name == "Email" }
        transition = machine.transitions.find { |t| t.from_state == "pending" && t.to_state == "processing" }
        expect(transition).not_to be_nil
        expect(transition.rule_name).to eq("ProcessEmail")
      end

      it "creates a transition from processing to completed" do
        machines = extract_machines(source)
        machine = machines.find { |m| m.entity_name == "Email" }
        transition = machine.transitions.find { |t| t.from_state == "processing" && t.to_state == "completed" }
        expect(transition).not_to be_nil
      end

      it "expands wildcard (*) from any state" do
        machines = extract_machines(source)
        machine = machines.find { |m| m.entity_name == "Email" }
        error_transitions = machine.transitions.select { |t| t.to_state == "error" }
        # Should have transitions from pending, processing, completed → error
        from_states = error_transitions.map(&:from_state)
        expect(from_states).to include("pending", "processing", "completed")
        expect(from_states).not_to include("error")  # no self-transition
      end

      it "deduplicates transitions" do
        machines = extract_machines(source)
        machine = machines.find { |m| m.entity_name == "Email" }
        transition_pairs = machine.transitions.map { |t| [t.from_state, t.to_state] }
        expect(transition_pairs.uniq.length).to eq(transition_pairs.length)
      end
    end

    context "Transition struct" do
      it "has from_state, to_state, rule_name, line" do
        source = <<~ALLIUM
          entity Order {
            status: pending | shipped | delivered
          }
          -- @transition: pending -> shipped
          rule ShipOrder {}
        ALLIUM
        machines = extract_machines(source)
        machine = machines.first
        t = machine.transitions.first
        expect(t).to respond_to(:from_state)
        expect(t).to respond_to(:to_state)
        expect(t).to respond_to(:rule_name)
        expect(t).to respond_to(:line)
      end
    end

    context "StateMachine struct" do
      it "has entity_name, field_name, states, transitions" do
        source = <<~ALLIUM
          entity Order {
            status: new | processing | done
          }
          -- @transition: new -> processing
          rule StartOrder {}
        ALLIUM
        machine = extract_machines(source).first
        expect(machine).to respond_to(:entity_name)
        expect(machine).to respond_to(:field_name)
        expect(machine).to respond_to(:states)
        expect(machine).to respond_to(:transitions)
      end
    end
  end
end
