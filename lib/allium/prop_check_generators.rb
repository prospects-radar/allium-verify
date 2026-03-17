# frozen_string_literal: true

require "prop_check"
require_relative "ast"
require_relative "test_extractor"

module Allium
  # Maps Allium AST field types to PropCheck generators with automatic shrinking.
  #
  # Replaces the hand-rolled DataGenerator with composable, shrinkable generators
  # derived directly from entity definitions in .allium specs.
  #
  # Usage:
  #   gen = PropCheckGenerators.for_entity(testable_entity)
  #   PropCheck.forall(gen) do |data|
  #     # data is a Hash with field names as keys
  #   end
  #
  module PropCheckGenerators
    G = PropCheck::Generators

    # Build a PropCheck generator for an entire entity.
    # Returns a generator that produces { field_name: value } hashes.
    #
    # @param entity [TestExtractor::TestableEntity]
    # @return [PropCheck::Generator<Hash>]
    def self.for_entity(entity)
      field_generators = entity.fields.map do |field|
        enum = entity.enums.find { |e| e.field_name == field[:name] }
        gen = if enum
                for_enum(enum)
              else
                for_type(field[:type], field[:name])
              end

        gen = optional(gen) if field[:optional]

        [field[:name].to_sym, gen]
      end

      # Combine all field generators into a single hash generator
      if field_generators.empty?
        G.constant({})
      else
        names = field_generators.map(&:first)
        gens = field_generators.map(&:last)

        G.tuple(*gens).map do |values|
          names.zip(values).to_h
        end
      end
    end

    # Generator for an enum field — picks one of the allowed values.
    #
    # @param enum [TestExtractor::TestableEnum]
    # @return [PropCheck::Generator<String>]
    def self.for_enum(enum)
      G.one_of(*enum.values.map { |v| G.constant(v) })
    end

    # Generator for a typed field.
    #
    # @param type [Symbol] the Allium type (:string, :integer, :decimal, etc.)
    # @param field_name [String] used to generate meaningful string values
    # @return [PropCheck::Generator]
    def self.for_type(type, field_name = "field")
      case type
      when :string
        G.alphanumeric_string.map { |s| "#{field_name}_#{s}" }
      when :integer
        G.choose(0..100)
      when :decimal
        G.real_nonnegative_float.map { |f| f.clamp(0.0, 100.0).round(2) }
      when :boolean
        G.boolean
      when :timestamp
        # Generate timestamps within the last year
        G.choose(0..365).map { |days| Time.now - days * 86_400 }
      when :duration
        G.choose(1..3600)
      when :json
        G.constant({})
      when :map_collection
        G.constant({})
      when :list_collection
        G.constant([])
      when :reference
        G.constant(nil)
      else
        G.constant(nil)
      end
    end

    # Wrap a generator to produce nil ~50% of the time (for optional fields).
    #
    # @param gen [PropCheck::Generator]
    # @return [PropCheck::Generator]
    def self.optional(gen)
      G.one_of(G.constant(nil), gen)
    end

    # Build a generator for valid weights that sum to 1.0.
    #
    # @param count_range [Range] range for number of weights
    # @return [PropCheck::Generator<Array<Float>>]
    def self.valid_weights(count_range: 1..10)
      G.choose(count_range).bind do |count|
        if count == 1
          G.constant([1.0])
        else
          G.array(G.choose(1..1000), min: count, max: count).map do |raw|
            total = raw.sum.to_f
            weights = raw.map { |r| (r / total).round(4) }
            weights[-1] = (1.0 - weights[0...-1].sum).round(4)
            weights
          end
        end
      end
    end

    # Build a generator for valid stage thresholds (hot > warm > nurture > cold).
    #
    # @return [PropCheck::Generator<Hash>]
    def self.valid_thresholds
      G.array(G.choose(1..99), min: 4, max: 4).map do |values|
        sorted = values.uniq.sort.reverse
        # Ensure 4 distinct values — pad if needed
        while sorted.length < 4
          sorted << (sorted.last - 1).clamp(1, 99)
        end
        sorted = sorted.sort.reverse
        {
          hot_lead: sorted[0],
          warm_lead: sorted[1],
          nurture: sorted[2],
          cold: sorted[3]
        }
      end
    end
  end
end
