# frozen_string_literal: true

require_relative "ast"

module Allium
  # Classifies `require` expression patterns from Allium validation rules
  # into testable categories that the Runner can automatically verify against
  # the Rails implementation.
  #
  # Allium validation rules look like:
  #
  #   rule ValidateAddonPrice {
  #       require addon_type exists
  #       require price_cents >= 0
  #       require provider in [perplexity, openai, tavily]
  #       require stripe_price_id unique                       -- @unique: global
  #       require provider_type = smtp implies smtp_host exists -- @implies: provider_type=smtp
  #   }
  #
  # The parser captures these as RequiresClause nodes with condition expressions,
  # but some patterns (exists, unique, implies) are only partially parsed. This
  # classifier pattern-matches on the resulting AST to identify what can be tested.
  #
  # Annotations extend what the classifier can recognize:
  #   @unique: scope       — declares a uniqueness constraint (tested with duplicate records)
  #   @implies: field=val  — declares the conditional context for a require with `implies`
  #   @validates: Entity   — on the rule declaration, maps it to a specific entity
  #
  module ValidationClassifier
    # Classified require pattern — each maps to a specific negative test strategy.
    ClassifiedRequire = Data.define(
      :pattern,     # :presence, :inclusion, :bound_gte, :bound_lte, :bound_gt, :bound_lt,
                    # :uniqueness, :conditional_presence, :conditional_inclusion,
                    # :conditional_bound, :unrecognized
      :field_name,  # the entity field being validated (e.g. "price_cents")
      :details,     # pattern-specific data (e.g., bound value, allowed values, scope, condition)
      :line         # source line in the .allium file
    )

    # Classify a RequiresClause condition expression into a testable pattern.
    #
    # @param condition [AST node] the condition expression from RequiresClause
    # @param line [Integer, nil] source line number
    # @param annotations [Hash] parsed annotations keyed by line number
    # @return [ClassifiedRequire]
    def self.classify(condition, line: nil, annotations: {})
      # ── Check for @unique annotation ──
      unique_scope = AnnotationParser.lookup(annotations, line, "unique")
      if unique_scope
        field = extract_field_name(condition)
        if field
          scope_fields = unique_scope == "global" ? [] : unique_scope.split(",").map(&:strip)
          return ClassifiedRequire.new(
            pattern: :uniqueness,
            field_name: field,
            details: { scope: scope_fields },
            line: line
          )
        end
      end

      # ── Check for @implies annotation ──
      implies_annotation = AnnotationParser.lookup(annotations, line, "implies")
      if implies_annotation
        return classify_with_implies(condition, implies_annotation, line, annotations)
      end

      classify_expression(condition, line)
    end

    # Classify all requires clauses from a validation rule.
    # Returns recognized patterns; skips unrecognized ones.
    #
    # @param rule_decl [AST::RuleDecl] the parsed rule
    # @param annotations [Hash] parsed annotations keyed by line number
    # @return [Array<ClassifiedRequire>]
    def self.classify_all(rule_decl, annotations: {})
      rule_decl.requires_clauses.filter_map do |req|
        classified = classify(req.condition, line: req.line, annotations: annotations)
        classified unless classified.pattern == :unrecognized
      end
    end

    # Resolve the entity name a validation rule applies to.
    # Checks @validates annotation first, then falls back to name convention.
    #
    # @param rule_decl [AST::RuleDecl] the parsed rule
    # @param annotations [Hash] parsed annotations keyed by line number
    # @return [String] entity name
    def self.resolve_entity_name(rule_decl, annotations: {})
      validates = AnnotationParser.lookup(annotations, rule_decl.line, "validates")
      validates || rule_decl.name.sub(/\AValidate/, "")
    end

    # ── Private implementation ───────────────────────────────────────────────

    private_class_method def self.classify_expression(condition, line)
      case condition

      # ── `require field exists` / `require field unique` / `require field not empty` ──
      # Parser produces: IdentifierExpr("field_name")
      # (The `exists`, `unique`, `not empty` tokens are unconsumed and skipped.)
      when AST::IdentifierExpr
        ClassifiedRequire.new(
          pattern: :presence,
          field_name: condition.name,
          details: {},
          line: line
        )

      # ── `require exists field` (prefix form) ──
      # Parser produces: ExistsExpr(target: IdentifierExpr("field_name"))
      when AST::ExistsExpr
        field = extract_field_name(condition.target)
        if field
          ClassifiedRequire.new(pattern: :presence, field_name: field, details: {}, line: line)
        else
          unrecognized(condition, line)
        end

      # ── `require not field exists` ──
      # Parser produces: UnaryOp(:not, ExistsExpr(...))
      when AST::UnaryOp
        if condition.operator == :not && condition.operand.is_a?(AST::ExistsExpr)
          field = extract_field_name(condition.operand.target)
          if field
            ClassifiedRequire.new(pattern: :absence, field_name: field, details: {}, line: line)
          else
            unrecognized(condition, line)
          end
        else
          unrecognized(condition, line)
        end

      # ── `require field in [values]` ──
      # Parser produces: InExpr(value: IdentifierExpr, collection: ListLiteral)
      when AST::InExpr
        field = extract_field_name(condition.value)
        values = extract_list_values(condition.collection)
        if field && values
          ClassifiedRequire.new(
            pattern: :inclusion,
            field_name: field,
            details: { allowed_values: values },
            line: line
          )
        else
          unrecognized(condition, line)
        end

      # ── Comparison operators: >=, <=, >, < ──
      when AST::BinaryOp
        classify_binary_op(condition, line)

      # ── Grouped expression: (expr) ──
      when AST::GroupExpr
        classify_expression(condition.expression, line)

      else
        unrecognized(condition, line)
      end
    end

    # Handle @implies annotation: wraps the inner classification with a
    # condition that must be set on the model before the test runs.
    private_class_method def self.classify_with_implies(condition, implies_value, line, annotations)
      # Parse "field=value" from the annotation
      match = implies_value.match(/\A(\w+)\s*=\s*(\w+)\z/)
      return unrecognized(condition, line) unless match

      condition_field = match[1]
      condition_value = match[2]

      # The actual expression is the part AFTER "implies" which the parser
      # didn't capture. But the condition AST is the part BEFORE "implies"
      # (e.g., BinaryOp(:eq, provider_type, smtp)).
      # What we actually need to test is the implied field.
      # Since the parser only captured `A = B` (the LHS of implies),
      # we need the annotation to tell us what to test.
      #
      # The field being validated is NOT in the parsed AST — it was lost
      # after `implies`. We can infer it from the rule's other require
      # statements or from the annotation itself.
      #
      # For now, if the condition is a BinaryOp(:eq), skip it (the real
      # field is lost). The annotation is used to upgrade OTHER patterns
      # on the same line — e.g., an IdentifierExpr that represents the
      # implies target field.
      inner = classify_expression(condition, line)

      case inner.pattern
      when :presence
        # `require provider_type = smtp implies smtp_host exists`
        # Parser captured: IdentifierExpr("provider_type") — WRONG, this is the condition field
        # The actual target field (smtp_host) was lost after `implies`.
        # So this pattern can't be recovered from the AST alone.
        # However, if the user put the annotation on a DIFFERENT line where
        # the parser DID capture the target, we can use it.
        unrecognized(condition, line)
      when :inclusion, :bound_gte, :bound_lte, :bound_gt, :bound_lt
        # The field and bound were parsed correctly — just add the condition
        ClassifiedRequire.new(
          pattern: :"conditional_#{inner.pattern}",
          field_name: inner.field_name,
          details: inner.details.merge(
            condition_field: condition_field,
            condition_value: condition_value
          ),
          line: line
        )
      else
        unrecognized(condition, line)
      end
    end

    private_class_method def self.classify_binary_op(expr, line)
      field = extract_field_name(expr.left)
      return unrecognized(expr, line) unless field

      case expr.operator
      when :gte
        bound = extract_numeric_value(expr.right)
        if bound
          ClassifiedRequire.new(pattern: :bound_gte, field_name: field, details: { bound: bound }, line: line)
        else
          unrecognized(expr, line)
        end
      when :lte
        bound = extract_numeric_value(expr.right)
        if bound
          ClassifiedRequire.new(pattern: :bound_lte, field_name: field, details: { bound: bound }, line: line)
        else
          unrecognized(expr, line)
        end
      when :gt
        bound = extract_numeric_value(expr.right)
        if bound
          ClassifiedRequire.new(pattern: :bound_gt, field_name: field, details: { bound: bound }, line: line)
        else
          unrecognized(expr, line)
        end
      when :lt
        bound = extract_numeric_value(expr.right)
        if bound
          ClassifiedRequire.new(pattern: :bound_lt, field_name: field, details: { bound: bound }, line: line)
        else
          unrecognized(expr, line)
        end
      when :eq
        # Skip: `require A = B` usually comes from `require A = B implies C`
        # where `implies` was not parsed. Testing "A must equal B" would be wrong.
        unrecognized(expr, line)
      else
        unrecognized(expr, line)
      end
    end

    private_class_method def self.extract_field_name(expr)
      case expr
      when AST::IdentifierExpr then expr.name
      when AST::FieldAccess
        # e.g. entity.field — return the field part
        expr.field if expr.object.is_a?(AST::IdentifierExpr)
      else nil
      end
    end

    private_class_method def self.extract_numeric_value(expr)
      case expr
      when AST::IntegerLiteral then expr.value
      when AST::DecimalLiteral then expr.value
      when AST::ConfigRef then nil # Config-dependent bounds — skip for now
      else nil
      end
    end

    private_class_method def self.extract_list_values(expr)
      case expr
      when AST::ListLiteral
        expr.elements.map do |e|
          case e
          when AST::IdentifierExpr then e.name
          when AST::StringLiteral then e.value
          when AST::IntegerLiteral then e.value
          else nil
          end
        end.compact
      else nil
      end
    end

    private_class_method def self.unrecognized(expr, line)
      ClassifiedRequire.new(pattern: :unrecognized, field_name: nil, details: {}, line: line)
    end
  end
end
