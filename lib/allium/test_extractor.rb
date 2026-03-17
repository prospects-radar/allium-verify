# frozen_string_literal: true

require_relative "ast"

module Allium
  # Extracts testable constructs from an Allium AST module.
  #
  # Walks the AST and produces structured data for each testable construct:
  # - Config constants
  # - Enum/union types
  # - Entity fields (for generator shapes)
  # - Derived values (boolean predicates, computed expressions)
  # - Invariants and formulas (from rules)
  #
  # The output is consumed by TestEmitter to produce Ruby property test code.
  class TestExtractor
    # Represents a testable derived value predicate
    TestableDerivation = Data.define(
      :entity_name,      # e.g. "ActionInstance"
      :field_name,       # e.g. "overdue"
      :expression,       # AST expression node
      :uses_now,         # true if expression references `now`
      :uses_config,      # true if expression references config.*
      :config_refs,      # list of config param names referenced
      :referenced_fields,# list of entity field names used
      :line,             # line number in the .allium file
      :rails_name        # optional @rails: annotation override for the Rails method name
    )

    # Represents a testable config block
    TestableConfig = Data.define(
      :entries # array of {name:, type:, default_value:, line:}
    )

    # Represents a testable enum/union type
    TestableEnum = Data.define(
      :entity_name, # the entity this enum belongs to (or nil for standalone)
      :field_name,  # field name
      :values,      # array of string values
      :line,        # line number in the .allium file
      :rails_name   # optional @rails: annotation — override for the Rails enum field name
    )

    # Represents an entity shape for generator construction
    TestableEntity = Data.define(
      :name,
      :external,
      :fields,          # array of {name:, type:, optional:}
      :derived_values,  # array of TestableDerivation
      :enums,           # array of TestableEnum
      :relationships,   # array of TestableRelationship
      :projections,     # array of TestableProjection
      :rails_name       # optional @model: annotation — override for the Rails model class name
    )

    # Represents a formula from a derived value or invariant
    TestableFormula = Data.define(
      :entity_name,
      :field_name,
      :formula_type, # :weighted_sum, :threshold, :comparison, :boolean_combo
      :components    # parsed formula details
    )

    # Represents a relationship (has_many / belongs_to) declared in an entity
    TestableRelationship = Data.define(
      :entity_name,    # owning entity name, e.g. "ActionRule"
      :name,           # relationship name, e.g. "instances"
      :target_entity,  # target entity name, e.g. "ActionInstance"
      :foreign_key,    # declared foreign key (may be nil), e.g. "action_rule"
      :line,
      :rails_name      # optional @rails: annotation — override for the Rails association name
    )

    # Represents a projection (filtered view of a relationship) declared in an entity
    TestableProjection = Data.define(
      :entity_name,
      :name,           # projection name, e.g. "active_instances"
      :source,         # source relationship name
      :line,
      :rails_name      # optional @rails: annotation — override for the Rails scope/method name
    )

    # Represents a rule that can be tested for field existence on the model
    TestableRule = Data.define(
      :name,           # rule name, e.g. "CreateActionRule"
      :entity_type,    # entity the rule acts on (from trigger), or nil
      :trigger_field,  # specific field that triggers (StateTrigger/DerivedTrigger), or nil
      :line
    )

    # Complete extraction result for one .allium file
    ExtractionResult = Data.define(
      :filename,
      :config,         # TestableConfig or nil
      :entities,       # array of TestableEntity
      :enums,          # array of standalone TestableEnum
      :formulas,       # array of TestableFormula
      :derivations,    # array of TestableDerivation
      :rules           # array of TestableRule
    )

    def initialize(ast_module, annotations: {})
      @module      = ast_module
      @annotations = annotations  # { line_number => { "rails" => "...", "model" => "..." } }
    end

    def extract
      config = nil
      entities = []
      standalone_enums = []
      all_derivations = []
      all_formulas = []
      all_rules = []

      @module.declarations.each do |decl|
        case decl
        when AST::ConfigDecl
          config = extract_config(decl)
        when AST::EntityDecl
          next if decl.external

          entity = extract_entity(decl)
          entities << entity
          all_derivations.concat(entity.derived_values)
          entity.derived_values.each do |dv|
            formula = classify_formula(dv)
            all_formulas << formula if formula
          end
        when AST::ValueDecl
          entity = extract_value_type(decl)
          entities << entity
          all_derivations.concat(entity.derived_values)
        when AST::EnumDecl
          standalone_enums << TestableEnum.new(
            entity_name: nil,
            field_name: decl.name,
            values: decl.values,
            line: decl.line,
            rails_name: annotation_for(decl.line, "rails")
          )
        when AST::RuleDecl
          all_rules << extract_rule(decl)
        end
      end

      ExtractionResult.new(
        filename: @module.filename,
        config: config,
        entities: entities,
        enums: standalone_enums,
        formulas: all_formulas,
        derivations: all_derivations,
        rules: all_rules
      )
    end

    private

    def extract_config(decl)
      entries = decl.entries.map do |entry|
        {
          name: entry.name,
          type: type_to_ruby(entry.type_expr),
          default_value: literal_value(entry.default_value),
          line: entry.line
        }
      end
      TestableConfig.new(entries: entries)
    end

    def extract_entity(decl)
      fields = []
      enums = []
      derivations = []
      relationships = []
      projections = []

      decl.fields.each do |field|
        type_info = extract_field_type(field)
        fields << type_info

        # Extract inline enums
        if field.type_expr.is_a?(AST::UnionType)
          enums << TestableEnum.new(
            entity_name: decl.name,
            field_name: field.name,
            values: field.type_expr.members.reject { |v| v == "null" },
            line: field.line,
            rails_name: annotation_for(field.line, "rails")
          )
        elsif field.type_expr.is_a?(AST::OptionalType) && field.type_expr.inner.is_a?(AST::UnionType)
          # Not typically testable as enum, but record it
        end
      end

      decl.derived_values.each do |dv|
        next if %w[else if].include?(dv.name)
        derivation = extract_derivation(decl.name, dv)
        derivations << derivation
      end

      decl.relationships.each do |rel|
        relationships << TestableRelationship.new(
          entity_name: decl.name,
          name: rel.name,
          target_entity: rel.target_entity,
          foreign_key: rel.foreign_key,
          line: rel.line,
          rails_name: annotation_for(rel.line, "rails")
        )
      end

      decl.projections.each do |proj|
        projections << TestableProjection.new(
          entity_name: decl.name,
          name: proj.name,
          source: proj.source,
          line: proj.line,
          rails_name: annotation_for(proj.line, "rails")
        )
      end

      TestableEntity.new(
        name: decl.name,
        external: decl.external,
        fields: fields,
        derived_values: derivations,
        enums: enums,
        relationships: relationships,
        projections: projections,
        rails_name: annotation_for(decl.line, "model")
      )
    end

    def extract_value_type(decl)
      fields = decl.fields.map { |f| extract_field_type(f) }
      derivations = decl.derived_values.reject { |dv| %w[else if].include?(dv.name) }.map { |dv| extract_derivation(decl.name, dv) }

      TestableEntity.new(
        name: decl.name,
        external: false,
        fields: fields,
        derived_values: derivations,
        enums: [],
        relationships: [],
        projections: [],
        rails_name: annotation_for(decl.line, "model")
      )
    end

    def extract_field_type(field)
      {
        name: field.name,
        type: type_to_ruby(field.type_expr),
        optional: field.optional
      }
    end

    def extract_derivation(entity_name, dv)
      uses_now = expression_uses_now?(dv.expression)
      config_refs = expression_config_refs(dv.expression)
      referenced_fields = expression_field_refs(dv.expression)

      TestableDerivation.new(
        entity_name: entity_name,
        field_name: dv.name,
        expression: dv.expression,
        uses_now: uses_now,
        uses_config: config_refs.any?,
        config_refs: config_refs,
        referenced_fields: referenced_fields,
        line: dv.line,
        rails_name: annotation_for(dv.line, "rails")
      )
    end

    def classify_formula(derivation)
      expr = derivation.expression
      type = classify_expression_type(expr)
      return nil if type == :boolean_simple

      TestableFormula.new(
        entity_name: derivation.entity_name,
        field_name: derivation.field_name,
        formula_type: type,
        components: extract_formula_components(expr, type)
      )
    end

    def classify_expression_type(expr)
      case expr
      when AST::BinaryOp
        case expr.operator
        when :and, :or
          # Check if both sides are simple comparisons → boolean_combo
          :boolean_combo
        when :add, :sub, :mul, :div
          if weighted_sum?(expr)
            :weighted_sum
          else
            :arithmetic
          end
        when :eq, :neq, :lt, :lte, :gt, :gte
          :comparison
        else
          :unknown
        end
      when AST::ConditionalExpr
        :threshold
      when AST::InExpr
        :membership
      when AST::UnaryOp
        :boolean_simple
      else
        :boolean_simple
      end
    end

    def weighted_sum?(expr)
      return false unless expr.is_a?(AST::BinaryOp) && expr.operator == :add

      # A weighted sum has the pattern: (a * w1) + (b * w2) + ...
      terms = flatten_addition(expr)
      terms.all? { |t| t.is_a?(AST::BinaryOp) && t.operator == :mul }
    end

    def flatten_addition(expr)
      return [expr] unless expr.is_a?(AST::BinaryOp) && expr.operator == :add

      flatten_addition(expr.left) + flatten_addition(expr.right)
    end

    def extract_formula_components(expr, type)
      case type
      when :weighted_sum
        terms = flatten_addition(expr)
        terms.map do |term|
          if term.is_a?(AST::BinaryOp) && term.operator == :mul
            {
              field: expression_to_s(term.left),
              weight: expression_to_s(term.right)
            }
          else
            { field: expression_to_s(term), weight: "1" }
          end
        end
      when :threshold
        extract_threshold_components(expr)
      when :membership
        { value: expression_to_s(expr.value), members: expr.collection }
      else
        { raw: expression_to_s(expr) }
      end
    end

    def extract_threshold_components(expr)
      return {} unless expr.is_a?(AST::ConditionalExpr)

      thresholds = []
      current = expr

      while current.is_a?(AST::ConditionalExpr)
        condition = current.condition
        result = current.then_branch
        thresholds << {
          condition: expression_to_s(condition),
          result: expression_to_s(result)
        }
        current = current.else_branch
      end

      # The final else branch
      thresholds << { condition: "else", result: expression_to_s(current) } if current

      { thresholds: thresholds }
    end

    # ──────────────────────────────────────────────
    # Expression analysis helpers
    # ──────────────────────────────────────────────

    def expression_uses_now?(expr)
      case expr
      when AST::NowLiteral then true
      when AST::BinaryOp then expression_uses_now?(expr.left) || expression_uses_now?(expr.right)
      when AST::UnaryOp then expression_uses_now?(expr.operand)
      when AST::FieldAccess then expression_uses_now?(expr.object)
      when AST::InExpr then expression_uses_now?(expr.value) || expression_uses_now?(expr.collection)
      when AST::ConditionalExpr
        expression_uses_now?(expr.condition) ||
          expression_uses_now?(expr.then_branch) ||
          (expr.else_branch && expression_uses_now?(expr.else_branch))
      when AST::GroupExpr then expression_uses_now?(expr.expression)
      when AST::MethodCall
        (expr.object && expression_uses_now?(expr.object)) ||
          expr.arguments.any? { |a| expression_uses_now?(a) }
      when AST::ListLiteral then expr.elements.any? { |e| expression_uses_now?(e) }
      else false
      end
    end

    def expression_config_refs(expr)
      refs = []
      collect_config_refs(expr, refs)
      refs.uniq
    end

    def collect_config_refs(expr, refs)
      case expr
      when AST::ConfigRef
        refs << expr.param_name
      when AST::BinaryOp
        collect_config_refs(expr.left, refs)
        collect_config_refs(expr.right, refs)
      when AST::UnaryOp
        collect_config_refs(expr.operand, refs)
      when AST::FieldAccess
        collect_config_refs(expr.object, refs)
      when AST::ConditionalExpr
        collect_config_refs(expr.condition, refs)
        collect_config_refs(expr.then_branch, refs)
        collect_config_refs(expr.else_branch, refs) if expr.else_branch
      when AST::GroupExpr
        collect_config_refs(expr.expression, refs)
      when AST::MethodCall
        collect_config_refs(expr.object, refs) if expr.object
        expr.arguments.each { |a| collect_config_refs(a, refs) }
      end
    end

    def expression_field_refs(expr)
      refs = []
      collect_field_refs(expr, refs)
      refs.uniq
    end

    def collect_field_refs(expr, refs)
      case expr
      when AST::IdentifierExpr
        refs << expr.name unless expr.name.start_with?("<")
      when AST::FieldAccess
        # Only collect the leaf field if object is an identifier
        if expr.object.is_a?(AST::IdentifierExpr)
          refs << expr.object.name unless expr.object.name.start_with?("<")
        else
          collect_field_refs(expr.object, refs)
        end
      when AST::BinaryOp
        collect_field_refs(expr.left, refs)
        collect_field_refs(expr.right, refs)
      when AST::UnaryOp
        collect_field_refs(expr.operand, refs)
      when AST::InExpr
        collect_field_refs(expr.value, refs)
      when AST::ConditionalExpr
        collect_field_refs(expr.condition, refs)
        collect_field_refs(expr.then_branch, refs)
        collect_field_refs(expr.else_branch, refs) if expr.else_branch
      when AST::GroupExpr
        collect_field_refs(expr.expression, refs)
      end
    end

    # ──────────────────────────────────────────────
    # Annotation helpers
    # ──────────────────────────────────────────────

    # Look up an annotation key for a given source line.
    # Checks the element's own line first (trailing inline annotation), then
    # the immediately preceding line (standalone preceding-line annotation).
    def annotation_for(line, key)
      return nil unless line
      @annotations.dig(line, key) || @annotations.dig(line - 1, key)
    end

    def extract_rule(decl)
      trigger = decl.when_clause&.trigger
      entity_type = case trigger
                    when AST::StateTrigger    then trigger.entity_type
                    when AST::CreationTrigger then trigger.entity_type
                    when AST::DerivedTrigger  then trigger.entity_type
                    else nil
                    end

      trigger_field = case trigger
                      when AST::StateTrigger   then trigger.field
                      when AST::DerivedTrigger then trigger.field
                      else nil
                      end

      TestableRule.new(
        name: decl.name,
        entity_type: entity_type,
        trigger_field: trigger_field,
        line: decl.line
      )
    end

    # ──────────────────────────────────────────────
    # Type conversion helpers
    # ──────────────────────────────────────────────

    def type_to_ruby(type_expr)
      case type_expr
      when AST::SimpleType
        case type_expr.name
        when "String", "Email", "URL" then :string
        when "Integer" then :integer
        when "Decimal" then :decimal
        when "Boolean" then :boolean
        when "Timestamp" then :timestamp
        when "Duration" then :duration
        when "JSON" then :json
        else :reference
        end
      when AST::OptionalType then type_to_ruby(type_expr.inner)
      when AST::CollectionType
        type_expr.collection_kind == "Map" ? :map_collection : :list_collection
      when AST::UnionType then :enum
      when AST::QualifiedType then :reference
      else :unknown
      end
    end

    def literal_value(expr)
      case expr
      when AST::IntegerLiteral then expr.value
      when AST::DecimalLiteral then expr.value
      when AST::StringLiteral then expr.value
      when AST::BooleanLiteral then expr.value
      when AST::NullLiteral then nil
      when AST::ListLiteral then expr.elements.map { |e| literal_value(e) }
      when AST::DurationExpr then { amount: expr.amount, unit: expr.unit }
      when AST::MapLiteral then expr.entries.to_h { |e| [e[:key], literal_value(e[:value])] }
      when nil then nil
      else expression_to_s(expr)
      end
    end

    def expression_to_s(expr)
      case expr
      when AST::IdentifierExpr then expr.name
      when AST::FieldAccess then "#{expression_to_s(expr.object)}.#{expr.field}"
      when AST::IntegerLiteral then expr.value.to_s
      when AST::DecimalLiteral then expr.value.to_s
      when AST::StringLiteral then expr.value.inspect
      when AST::BooleanLiteral then expr.value.to_s
      when AST::NullLiteral then "null"
      when AST::NowLiteral then "now"
      when AST::DurationExpr then "#{expr.amount}.#{expr.unit}"
      when AST::ConfigRef
        prefix = expr.module_alias ? "#{expr.module_alias}/" : ""
        "#{prefix}config.#{expr.param_name}"
      when AST::BinaryOp
        op_str = { eq: "=", neq: "!=", lt: "<", lte: "<=", gt: ">", gte: ">=",
                   add: "+", sub: "-", mul: "*", div: "/",
                   and: "and", or: "or" }[expr.operator] || expr.operator.to_s
        "(#{expression_to_s(expr.left)} #{op_str} #{expression_to_s(expr.right)})"
      when AST::UnaryOp then "not #{expression_to_s(expr.operand)}"
      when AST::InExpr then "#{expression_to_s(expr.value)} in #{expression_to_s(expr.collection)}"
      when AST::ListLiteral then "[#{expr.elements.map { |e| expression_to_s(e) }.join(', ')}]"
      when AST::GroupExpr then "(#{expression_to_s(expr.expression)})"
      when AST::ConditionalExpr
        "if #{expression_to_s(expr.condition)}: #{expression_to_s(expr.then_branch)} else: #{expression_to_s(expr.else_branch)}"
      when AST::MethodCall
        obj = expr.object ? "#{expression_to_s(expr.object)}." : ""
        args = expr.arguments.map { |a| expression_to_s(a) }.join(", ")
        "#{obj}#{expr.method_name}(#{args})"
      when AST::Lambda then "#{expr.param} => #{expression_to_s(expr.body)}"
      when nil then "<nil>"
      else expr.inspect
      end
    end
  end
end
