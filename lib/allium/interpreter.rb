# frozen_string_literal: true

require_relative "ast"

module Allium
  # Evaluates AST expression nodes directly against data hashes,
  # without generating Ruby source code.
  #
  # Usage:
  #   interp = Interpreter.new(config: { enrichment_freshness_days: 7 })
  #   result = interp.evaluate(ast_expr, entity: { name: "Acme", ... })
  #
  class Interpreter
    class EvalError < StandardError; end

    DURATION_MULTIPLIERS = {
      "seconds" => 1, "second" => 1,
      "minutes" => 60, "minute" => 60,
      "hours" => 3600, "hour" => 3600,
      "days" => 86_400, "day" => 86_400
    }.freeze

    def initialize(config: {}, now: nil)
      @config = config
      @now = now || Time.now
    end

    # Evaluate an AST expression node.
    #
    # @param expr [AST node] the expression to evaluate
    # @param entity [Hash] the entity data hash (field_name => value)
    # @param bindings [Hash] additional variable bindings (for let expressions, lambdas)
    # @return the computed value
    def evaluate(expr, entity: {}, bindings: {})
      case expr
      # ── Literals ──
      when AST::IntegerLiteral  then expr.value
      when AST::DecimalLiteral  then expr.value
      when AST::StringLiteral   then expr.value
      when AST::BooleanLiteral  then expr.value
      when AST::NullLiteral     then nil
      when AST::NowLiteral      then @now

      # ── References ──
      when AST::IdentifierExpr
        name = expr.name.to_sym
        if bindings.key?(name)
          bindings[name]
        elsif bindings.key?(expr.name)
          bindings[expr.name]
        elsif entity.key?(name)
          entity[name]
        elsif entity.key?(expr.name)
          entity[expr.name]
        else
          nil
        end

      when AST::FieldAccess
        obj = evaluate(expr.object, entity: entity, bindings: bindings)
        return nil if obj.nil?

        field = expr.field
        if obj.is_a?(Hash)
          obj[field.to_sym] || obj[field]
        elsif obj.respond_to?(field)
          obj.send(field)
        else
          nil
        end

      when AST::ConfigRef
        @config[expr.param_name.to_sym] || @config[expr.param_name]

      # ── Operators ──
      when AST::BinaryOp
        evaluate_binary(expr, entity: entity, bindings: bindings)

      when AST::UnaryOp
        operand = evaluate(expr.operand, entity: entity, bindings: bindings)
        case expr.operator
        when :not then !operand
        when :neg then -operand
        else operand
        end

      # ── Collections & membership ──
      when AST::InExpr
        value = evaluate(expr.value, entity: entity, bindings: bindings)
        collection = if expr.collection.is_a?(AST::ListLiteral)
                       expr.collection.elements.map { |e| evaluate_enum_element(e, entity: entity, bindings: bindings) }
                     else
                       evaluate(expr.collection, entity: entity, bindings: bindings)
                     end
        enum_include?(value, collection)

      when AST::NotInExpr
        value = evaluate(expr.value, entity: entity, bindings: bindings)
        collection = if expr.collection.is_a?(AST::ListLiteral)
                       expr.collection.elements.map { |e| evaluate_enum_element(e, entity: entity, bindings: bindings) }
                     else
                       evaluate(expr.collection, entity: entity, bindings: bindings)
                     end
        !enum_include?(value, collection)

      when AST::ListLiteral
        expr.elements.map { |e| evaluate(e, entity: entity, bindings: bindings) }

      when AST::MapLiteral
        expr.entries.to_h { |e| [e[:key], evaluate(e[:value], entity: entity, bindings: bindings)] }

      # ── Control flow ──
      when AST::ConditionalExpr
        cond = evaluate(expr.condition, entity: entity, bindings: bindings)
        if cond
          evaluate(expr.then_branch, entity: entity, bindings: bindings)
        elsif expr.else_branch
          evaluate(expr.else_branch, entity: entity, bindings: bindings)
        end

      # ── Grouping ──
      when AST::GroupExpr
        evaluate(expr.expression, entity: entity, bindings: bindings)

      # ── Duration ──
      when AST::DurationExpr
        multiplier = DURATION_MULTIPLIERS[expr.unit] || 1
        expr.amount * multiplier

      # ── Method calls ──
      when AST::MethodCall
        evaluate_method_call(expr, entity: entity, bindings: bindings)

      # ── Lambda (returns a proc) ──
      when AST::Lambda
        param = expr.param
        body = expr.body
        ->(**call_bindings) { evaluate(body, entity: entity, bindings: bindings.merge(call_bindings)) }

      # ── Exists ──
      when AST::ExistsExpr
        target = evaluate(expr.target, entity: entity, bindings: bindings)
        !target.nil?

      else
        raise EvalError, "Unknown AST node: #{expr.class.name}"
      end
    end

    private

    def evaluate_binary(expr, entity:, bindings:)
      # Short-circuit for boolean operators
      case expr.operator
      when :and
        left = evaluate(expr.left, entity: entity, bindings: bindings)
        return false unless left
        evaluate(expr.right, entity: entity, bindings: bindings)
      when :or
        left = evaluate(expr.left, entity: entity, bindings: bindings)
        return left if left
        evaluate(expr.right, entity: entity, bindings: bindings)
      else
        left = evaluate(expr.left, entity: entity, bindings: bindings)
        right = evaluate(expr.right, entity: entity, bindings: bindings)
        if %i[eq neq].include?(expr.operator)
          # Don't substitute identifier names when explicitly comparing against null literal.
          # `field != null` should compare the actual field value (nil) against nil, not
          # replace the nil field value with the field name string.
          unless expr.left.is_a?(AST::NullLiteral) || expr.right.is_a?(AST::NullLiteral)
            right = expr.right.name if right.nil? && expr.right.is_a?(AST::IdentifierExpr)
            left = expr.left.name if left.nil? && expr.left.is_a?(AST::IdentifierExpr)
          end
        end
        apply_operator(expr.operator, left, right)
      end
    end

    def apply_operator(op, left, right)
      case op
      when :eq  then left == right
      when :neq then left != right
      when :lt  then safe_compare(left, right) { left < right }
      when :lte then safe_compare(left, right) { left <= right }
      when :gt  then safe_compare(left, right) { left > right }
      when :gte then safe_compare(left, right) { left >= right }
      when :add then safe_arithmetic(left, right) { left.is_a?(String) || right.is_a?(String) ? "#{left}#{right}" : left + right }
      when :sub then safe_arithmetic(left, right) { left - right }
      when :mul then safe_arithmetic(left, right) { left * right }
      when :div then safe_arithmetic(left, right) { right.zero? ? nil : left / right }
      when :named_arg then right  # named argument `key: value` — evaluate to the value
      else
        raise EvalError, "Unknown operator: #{op}"
      end
    end

    def evaluate_enum_element(expr, entity:, bindings:)
      v = evaluate(expr, entity: entity, bindings: bindings)
      (v.nil? && expr.is_a?(AST::IdentifierExpr)) ? expr.name : v
    end

    def enum_include?(value, collection)
      value_str = value.to_s
      Array(collection).any? { |v| v == value || (!v.nil? && v.to_s == value_str) }
    end

    def safe_compare(left, right)
      return nil if left.nil? || right.nil?
      yield
    rescue ArgumentError, TypeError
      nil
    end

    def safe_arithmetic(left, right)
      return nil if left.nil? || right.nil?
      yield
    rescue TypeError, ZeroDivisionError
      nil
    end

    def evaluate_method_call(expr, entity:, bindings:)
      obj = expr.object ? evaluate(expr.object, entity: entity, bindings: bindings) : nil
      args = expr.arguments.map { |a| evaluate(a, entity: entity, bindings: bindings) }

      case expr.method_name
      when "count", "length", "size"
        obj.respond_to?(:count) ? obj.count : 0
      when "any?"
        return false unless obj.respond_to?(:any?)
        if args.first.is_a?(Proc)
          param_name = expr.arguments.first.is_a?(AST::Lambda) ? expr.arguments.first.param : "item"
          obj.any? { |item| args.first.call(param_name.to_sym => item) }
        else
          obj.any?
        end
      when "all?"
        return false unless obj.respond_to?(:all?)
        if args.first.is_a?(Proc)
          param_name = expr.arguments.first.is_a?(AST::Lambda) ? expr.arguments.first.param : "item"
          obj.all? { |item| args.first.call(param_name.to_sym => item) }
        else
          obj.all?
        end
      when "none?"
        return true unless obj.respond_to?(:none?)
        if args.first.is_a?(Proc)
          param_name = expr.arguments.first.is_a?(AST::Lambda) ? expr.arguments.first.param : "item"
          obj.none? { |item| args.first.call(param_name.to_sym => item) }
        else
          obj.none?
        end
      when "include?", "includes"
        obj.respond_to?(:include?) ? obj.include?(args.first) : false
      when "empty?"
        obj.respond_to?(:empty?) ? obj.empty? : obj.nil?
      when "present?"
        !obj.nil? && (!obj.respond_to?(:empty?) || !obj.empty?)
      when "blank?"
        obj.nil? || (obj.respond_to?(:empty?) && obj.empty?)
      when "abs"
        obj.respond_to?(:abs) ? obj.abs : obj
      when "round"
        obj.respond_to?(:round) ? obj.round(args.first || 0) : obj
      when "min"
        args.any? ? [obj, args.first].compact.min : obj
      when "max"
        args.any? ? [obj, args.first].compact.max : obj
      when "clamp"
        obj.respond_to?(:clamp) ? obj.clamp(args[0], args[1]) : obj
      when "downcase", "lowercase"
        obj.respond_to?(:downcase) ? obj.downcase : obj
      when "upcase", "uppercase"
        obj.respond_to?(:upcase) ? obj.upcase : obj
      when "strip", "trim"
        obj.respond_to?(:strip) ? obj.strip : obj
      when "map"
        return [] unless obj.respond_to?(:map) && args.first.is_a?(Proc)
        param_name = expr.arguments.first.is_a?(AST::Lambda) ? expr.arguments.first.param : "item"
        obj.map { |item| args.first.call(param_name.to_sym => item) }
      when "select", "filter"
        return [] unless obj.respond_to?(:select) && args.first.is_a?(Proc)
        param_name = expr.arguments.first.is_a?(AST::Lambda) ? expr.arguments.first.param : "item"
        obj.select { |item| args.first.call(param_name.to_sym => item) }
      when "sum"
        return 0 unless obj.respond_to?(:sum)
        if args.first.is_a?(Proc)
          param_name = expr.arguments.first.is_a?(AST::Lambda) ? expr.arguments.first.param : "item"
          obj.sum { |item| args.first.call(param_name.to_sym => item) }
        else
          obj.sum
        end
      when "first"  then obj.respond_to?(:first) ? obj.first : obj
      when "last"   then obj.respond_to?(:last) ? obj.last : obj
      when "flatten" then obj.respond_to?(:flatten) ? obj.flatten : obj
      when "uniq"   then obj.respond_to?(:uniq) ? obj.uniq : obj
      when "compact" then obj.respond_to?(:compact) ? obj.compact : obj
      when "sort"   then obj.respond_to?(:sort) ? obj.sort : obj
      when "reverse" then obj.respond_to?(:reverse) ? obj.reverse : obj
      when "keys"   then obj.respond_to?(:keys) ? obj.keys : []
      when "values"  then obj.respond_to?(:values) ? obj.values : []
      else
        # Fallback: try sending the method if safe
        if obj.respond_to?(expr.method_name)
          obj.send(expr.method_name, *args)
        else
          nil
        end
      end
    end
  end
end
