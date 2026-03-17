# frozen_string_literal: true

require_relative "ast"
require_relative "test_extractor"

module Allium
  # Generates random entity data hashes directly from AST field definitions,
  # without emitting Ruby source code.
  #
  # Usage:
  #   gen = DataGenerator.new(rng: Random.new(42))
  #   entity_hash = gen.generate(testable_entity)
  #
  class DataGenerator
    def initialize(rng: Random.new)
      @rng = rng
    end

    # Generate a random data hash matching the entity's field shape.
    #
    # @param entity [TestExtractor::TestableEntity]
    # @return [Hash] field_name (symbol) => random value
    def generate(entity)
      now = Time.now
      data = {}

      entity.fields.each do |field|
        enum = entity.enums.find { |e| e.field_name == field[:name] }
        value = if enum
                  generate_enum(enum)
                else
                  generate_for_type(field[:type], field[:name], now)
                end

        data[field[:name].to_sym] = if field[:optional]
                                      @rng.rand(2) == 1 ? value : nil
                                    else
                                      value
                                    end
      end

      data
    end

    private

    def generate_enum(enum)
      enum.values.sample(random: @rng)
    end

    def generate_for_type(type, field_name, now)
      case type
      when :string    then "#{field_name}_#{@rng.rand(10_000)}"
      when :integer   then @rng.rand(0..100)
      when :decimal   then @rng.rand(0.0..100.0).round(2)
      when :boolean   then @rng.rand(2) == 1
      when :timestamp then now - @rng.rand(0..365) * 86_400
      when :duration  then @rng.rand(1..3600)
      when :json       then {}
      when :collection then {}
      when :reference then nil
      else nil
      end
    end
  end
end
