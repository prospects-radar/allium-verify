# frozen_string_literal: true

require_relative "annotation_parser"

module Allium
  # Resolves an Allium rule name to the corresponding Rails model method.
  #
  # Resolution strategy (in priority order):
  #   1. @method: annotation on the rule
  #   2. Naming convention: PascalCase rule name → snake_case method
  #      e.g. "RecordFailure" → "record_failure" or "record_failure!"
  #   3. Prefix-stripped convention: "Create" prefix removed
  #      e.g. "CreateActionRule" → "create_action_rule" (skipped if it's AR#create)
  #
  # Returns the method name string or nil if unresolvable.
  module RuleMethodResolver
    def self.resolve(rule_decl, model_class, annotations: {})
      # 1. @method: annotation
      method_from_annotation = AnnotationParser.lookup(annotations, rule_decl.line, "method")
      if method_from_annotation
        return method_from_annotation if model_class.method_defined?(method_from_annotation)
        return "#{method_from_annotation}!" if model_class.method_defined?("#{method_from_annotation}!")
        return nil
      end

      # 2. Direct snake_case conversion
      snake = to_snake_case(rule_decl.name)
      return snake if model_class.method_defined?(snake)
      return "#{snake}!" if model_class.method_defined?("#{snake}!")

      # 3. Strip common prefixes
      %w[Create Update Delete Set Record Process Complete Fail Cancel].each do |prefix|
        next unless rule_decl.name.start_with?(prefix)

        stripped = rule_decl.name.sub(/\A#{prefix}/, "")
        next if stripped.empty?

        stripped_snake = to_snake_case(stripped)
        method_with_prefix = "#{to_snake_case(prefix)}_#{stripped_snake}"

        return method_with_prefix if model_class.method_defined?(method_with_prefix)
        return "#{method_with_prefix}!" if model_class.method_defined?("#{method_with_prefix}!")
        return stripped_snake if model_class.method_defined?(stripped_snake)
        return "#{stripped_snake}!" if model_class.method_defined?("#{stripped_snake}!")
      end

      nil
    end

    def self.to_snake_case(name)
      name
        .gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2')
        .gsub(/([a-z\d])([A-Z])/, '\1_\2')
        .downcase
    end
  end
end
