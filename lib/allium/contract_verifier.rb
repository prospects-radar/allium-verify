# frozen_string_literal: true

require "set"

module Allium
  # Bridges Allium specs to the real Rails application for contract verification.
  #
  # Provides three services:
  #   ModelResolver    — maps spec entity names to ActiveRecord model classes
  #   FactoryResolver  — maps entity names to registered FactoryBot factories
  #   MethodProber     — locates the Ruby method on a model for a derived value
  #   OverrideGenerator — builds PropCheck generators that vary factory attributes
  #
  module ContractVerifier
    # Resolves a spec entity name to a Rails ActiveRecord model class.
    # Returns nil if no matching class exists or it is not an AR model.
    module ModelResolver
      def self.resolve(entity_name)
        klass = Object.const_get(entity_name)
        klass if klass.is_a?(Class) && klass < ActiveRecord::Base
      rescue NameError
        nil
      end
    end

    # Resolves a spec entity name to a registered FactoryBot factory symbol.
    # Returns nil if no factory is registered for the underscored name.
    module FactoryResolver
      def self.resolve(entity_name)
        factory_name = entity_name.underscore.to_sym
        FactoryBot.factories.find(factory_name)
        factory_name
      rescue KeyError, ArgumentError
        nil
      end
    end

    # Finds the Ruby method name on a model class that corresponds to a spec
    # derived value field. Tries the boolean predicate form (field?) first,
    # then the plain name. Uses a real FactoryBot instance to test by calling
    # the method rather than inspecting metadata.
    module MethodProber
      def self.find(model_class, field_name, factory_name:)
        candidates = ["#{field_name}?", field_name.to_s]
        ContractVerifier.without_tenant do
          instance = FactoryBot.build(factory_name)
          candidates.find do |name|
            begin
              instance.send(name)
              true
            rescue NoMethodError
              false
            rescue
              true  # method exists but raised for an unrelated reason
            end
          end
        end
      end
    end

    # Builds a PropCheck generator that produces FactoryBot attribute override
    # hashes, varying only the fields referenced in the derived value expression.
    # Reference-type fields (associations) are excluded — the factory handles those.
    module OverrideGenerator
      G = PropCheck::Generators

      def self.build(entity, dv)
        referenced = Set.new(dv.referenced_fields)

        field_gens = entity.fields.each_with_object({}) do |field, hash|
          next unless referenced.include?(field[:name])
          next if field[:type] == :reference  # associations stay at factory defaults

          enum = entity.enums.find { |e| e.field_name == field[:name] }
          gen  = if enum
                   PropCheckGenerators.for_enum(enum)
                 else
                   PropCheckGenerators.for_type(field[:type], field[:name])
                 end
          gen  = PropCheckGenerators.optional(gen) if field[:optional]
          hash[field[:name].to_sym] = gen
        end

        field_gens.empty? ? G.constant({}) : G.fixed_hash(field_gens)
      end

      # Build a generator that varies ALL scalar fields of an entity
      # (not just those referenced in a specific derived value).
      # Used for invariant testing where any field could be relevant.
      def self.build_for_entity(entity)
        field_gens = entity.fields.each_with_object({}) do |field, hash|
          next if field[:type] == :reference

          enum = entity.enums.find { |e| e.field_name == field[:name] }
          gen  = if enum
                   PropCheckGenerators.for_enum(enum)
                 else
                   PropCheckGenerators.for_type(field[:type], field[:name])
                 end
          gen  = PropCheckGenerators.optional(gen) if field[:optional]
          hash[field[:name].to_sym] = gen
        end

        field_gens.empty? ? G.constant({}) : G.fixed_hash(field_gens)
      end
    end

    # Converts an ActiveRecord instance to a symbol-keyed entity hash
    # that the Allium interpreter can evaluate expressions against.
    # Only non-reference (scalar) fields are included; associations are skipped
    # because the interpreter cannot traverse AR relations.
    def self.instance_to_entity_hash(instance, entity)
      entity.fields.each_with_object({}) do |field, hash|
        next if field[:type] == :reference
        name = field[:name].to_sym
        hash[name] = instance.send(name) if instance.respond_to?(name)
      end
    end

    # Runs the given block with acts_as_tenant disabled so that unsaved
    # FactoryBot instances can call attribute-level methods without a
    # current tenant being set.
    def self.without_tenant(&block)
      if defined?(ActsAsTenant)
        ActsAsTenant.without_tenant(&block)
      else
        yield
      end
    end
  end
end
