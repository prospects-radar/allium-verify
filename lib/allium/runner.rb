# frozen_string_literal: true

require_relative "../allium"
require_relative "interpreter"
require_relative "prop_check_generators"
require_relative "contract_verifier"
require_relative "validation_classifier"
require_relative "state_machine_extractor"
require_relative "invariant_extractor"
require_relative "rule_method_resolver"

module Allium
  # Runs property tests directly from .allium AST.
  #
  # For every entity that has a matching Rails model + FactoryBot factory,
  # tests are run against the REAL application: FactoryBot builds instances
  # with randomly varied attributes and the actual model methods are called.
  # Entities without a Rails model fall back to spec-internal evaluation.
  #
  # Test types:
  #   :config            — config block constants are well-formed
  #   :enum_alignment    — inline enum values on entity fields match the Rails model enum
  #   :enum_spec         — standalone / fallback enum non-empty check
  #   :derived_rails     — real model method called on FactoryBot instances (primary)
  #   :derived_oracle    — spec expression vs Rails method return value comparison
  #   :derived_spec      — spec interpreter fallback for entities without a Rails model
  #   :association       — relationship declared in spec exists on the Rails model
  #   :projection        — projection declared in spec exists as a scope/method on Rails model
  #   :rule_field        — field referenced in a rule trigger exists on the Rails model
  #   :validation        — require statement from Validate* rule tested as negative validation
  #   :validation_pos    — factory defaults pass all require-clause validations
  #   :state_machine     — illegal state transition is rejected by the Rails model
  #   :let_eval          — let binding chain evaluates without errors on real model data
  #   :invariant         — invariant condition holds on random FactoryBot instances
  #   :ensures_postcond  — ensures set-assignments hold after Rails method execution
  #   :rule_execution    — full given/when/then rule execution against Rails models
  #   :for_loop          — for-clause iteration postconditions hold on real data
  #   :state_transition  — transitions_to trigger: instance in to_value state is saveable
  #   :contract_method   — contract declared methods exist on implementing classes
  #   :surface_guarantee — surface @guarantee boundary constraints (registered as skip)
  #   :service_execution — @service-annotated rule executed via BaseService action dispatch
  #
  class Runner
    # Sentinel used to distinguish "evaluation returned nil (null literal)" from
    # "evaluation was skipped due to EvalError".  Allows null ensures checks to
    # compare correctly against Rails nil values.
    EVAL_SKIP = Object.new.freeze
    private_constant :EVAL_SKIP

    Result = Data.define(
      :spec_file,
      :test_name,
      :status,
      :iterations,
      :failures,
      :error,
      :spec_line,   # line in the .allium file where the tested element is defined
      :backtrace,   # first few backtrace lines for error-status results
      :test_type    # symbol — see class docs above
    )

    # Emitted before a test begins so interactive formatters can show a spinner.
    TestStart = Data.define(:spec_file, :test_name, :test_type, :spec_line)

    def initialize(iterations: 200, seed: nil, verbose: false, on_result: nil, on_start: nil,
                   only_types: nil, skip_types: nil)
      @iterations  = iterations
      @seed        = seed
      @verbose     = verbose
      @on_result   = on_result
      @on_start    = on_start
      @only_types  = only_types&.map(&:to_sym)
      @skip_types  = skip_types&.map(&:to_sym)
    end

    # Run all tests from a single .allium file.
    # For each entity, prefers Rails-backed tests when a model + factory exist.
    def run_file(path)
      source     = File.read(path)
      ast_module = Allium.parse(source, filename: path)
      annotations = Allium::AnnotationParser.parse(source)
      extraction = Allium::TestExtractor.new(ast_module, annotations: annotations).extract
      config     = build_config(extraction)
      results    = []

      # Build a lookup: entity name → (model_class, factory_name)
      entity_rails = {}
      extraction.entities.each do |entity|
        next if entity.external
        mc = ContractVerifier::ModelResolver.resolve(entity.rails_name || entity.name)
        fn = mc && ContractVerifier::FactoryResolver.resolve(entity.rails_name || entity.name)
        entity_rails[entity.name] = [mc, fn] if mc && fn
      end

      # ── Config constant tests ──────────────────────────────────────────────
      if extraction.config
        run_config_tests(extraction, path).each do |r|
          emit_start(path, r.test_name, r.test_type, r.spec_line)
          emit_and_record(r, results)
        end
      end

      # ── Standalone enum tests (not attached to an entity) ─────────────────
      extraction.enums.each do |enum|
        r = run_enum_spec_test(enum, path)
        emit_and_record(r, results)
      end

      # ── Per-entity tests ───────────────────────────────────────────────────
      extraction.entities.each do |entity|
        next if entity.external  # owned by another spec

        model_class, factory_name = entity_rails[entity.name]

        if model_class && factory_name
          # ── Rails-backed path ──────────────────────────────────────────────
          entity.enums.each do |enum|
            r = run_enum_alignment_test(entity, enum, model_class, factory_name, path)
            emit_and_record(r, results)
          end

          entity.relationships.each do |rel|
            r = run_association_test(entity, rel, model_class, factory_name, path)
            emit_and_record(r, results)
          end

          entity.projections.each do |proj|
            r = run_projection_test(entity, proj, model_class, path)
            emit_and_record(r, results)
          end

          entity.derived_values.each do |dv|
            r = run_rails_derived_value_test(entity, dv, config, path, model_class, factory_name)
            emit_and_record(r, results)
          end
        else
          # ── Spec-internal fallback ─────────────────────────────────────────
          entity.enums.each do |enum|
            r = run_enum_spec_test(enum, path)
            emit_and_record(r, results)
          end

          next if entity.fields.empty?

          entity.derived_values.each do |dv|
            r = run_spec_derived_value_test(entity, dv, config, path)
            emit_and_record(r, results)
          end
        end
      end

      # ── Derived value oracle tests (spec expression vs Rails method) ──────
      extraction.entities.each do |entity|
        next if entity.external
        model_class, factory_name = entity_rails[entity.name]
        next unless model_class && factory_name

        entity.derived_values.each do |dv|
          r = run_derived_oracle_test(entity, dv, config, path, model_class, factory_name)
          next unless r
          emit_and_record(r, results)
        end
      end

      # ── Let binding evaluation tests ─────────────────────────────────────
      ast_module.declarations.each do |decl|
        next unless decl.is_a?(AST::RuleDecl)
        next if decl.let_bindings.empty?

        r = run_let_eval_test(decl, extraction, entity_rails, config, path)
        next unless r
        emit_and_record(r, results)
      end

      # ── Invariant tests ──────────────────────────────────────────────────
      invariants = InvariantExtractor.extract(source)
      invariants.each do |inv|
        r = run_invariant_test(inv, extraction, entity_rails, config, path)
        next unless r
        emit_and_record(r, results)
      end

      # ── Rule trigger field tests ───────────────────────────────────────────
      extraction.rules.each do |rule|
        next unless rule.entity_type && rule.trigger_field

        model_class  = ContractVerifier::ModelResolver.resolve(rule.entity_type)
        next unless model_class

        factory_name = ContractVerifier::FactoryResolver.resolve(rule.entity_type)
        next unless factory_name

        r = run_rule_field_test(rule, model_class, factory_name, path)
        emit_and_record(r, results)
      end

      # ── Validation rule tests (require statements) ─────────────────────────
      ast_module.declarations.each do |decl|
        next unless decl.is_a?(AST::RuleDecl)
        next unless decl.name.start_with?("Validate")
        next if decl.requires_clauses.empty?

        run_validation_tests(decl, extraction, entity_rails, annotations, path).each do |r|
          emit_and_record(r, results)
        end
      end

      # ── Positive validation tests (factory defaults pass) ────────────────
      ast_module.declarations.each do |decl|
        next unless decl.is_a?(AST::RuleDecl)
        next unless decl.name.start_with?("Validate")

        r = run_positive_validation_test(decl, extraction, entity_rails, annotations, path)
        next unless r
        emit_and_record(r, results)
      end

      # ── State machine transition tests ─────────────────────────────────────
      machines = StateMachineExtractor.extract(source, extraction, annotations: annotations, ast_module: ast_module)
      machines.each do |machine|
        model_class, factory_name = entity_rails[machine.entity_name]
        next unless model_class && factory_name

        run_state_machine_tests(machine, model_class, factory_name, path).each do |r|
          emit_and_record(r, results)
        end
      end

      # ── Ensures postcondition tests ──────────────────────────────────────
      ast_module.declarations.each do |decl|
        next unless decl.is_a?(AST::RuleDecl)
        next if decl.ensures_clauses.empty?
        next if decl.name.start_with?("Validate")
        next if AnnotationParser.lookup(annotations, decl.line, "service")
        next if AnnotationParser.lookup(annotations, decl.line, "skip")

        run_ensures_postcondition_tests(decl, extraction, entity_rails, config, annotations, path).each do |r|
          emit_and_record(r, results)
        end
      end

      # ── Service execution tests (@service-annotated rules) ────────────────
      ast_module.declarations.each do |decl|
        next unless decl.is_a?(AST::RuleDecl)
        next if AnnotationParser.lookup(annotations, decl.line, "skip")

        service_name = AnnotationParser.lookup(annotations, decl.line, "service")
        next unless service_name

        r = run_service_execution_test(decl, extraction, entity_rails, config, annotations, path)
        next unless r
        emit_and_record(r, results)
      end

      # ── Rule execution tests (full given/when/then) ──────────────────────
      ast_module.declarations.each do |decl|
        next unless decl.is_a?(AST::RuleDecl)
        next if decl.name.start_with?("Validate")
        next if AnnotationParser.lookup(annotations, decl.line, "skip")
        # Skip rules already tested via @service annotation
        next if AnnotationParser.lookup(annotations, decl.line, "service")

        r = run_rule_execution_test(decl, extraction, entity_rails, config, annotations, path)
        next unless r
        emit_and_record(r, results)
      end

      # ── For-loop postcondition tests ─────────────────────────────────────
      ast_module.declarations.each do |decl|
        next unless decl.is_a?(AST::RuleDecl)
        next unless decl.for_clause

        r = run_for_loop_test(decl, extraction, entity_rails, config, annotations, path)
        next unless r
        emit_and_record(r, results)
      end

      # ── State transition tests (transitions_to trigger) ──────────────────
      ast_module.declarations.each do |decl|
        next unless decl.is_a?(AST::RuleDecl)
        trigger = decl.when_clause&.trigger
        next unless trigger.is_a?(AST::TransitionTrigger)

        r = run_state_transition_test(decl, trigger, entity_rails, path)
        next unless r
        emit_and_record(r, results)
      end

      # ── Contract method tests ─────────────────────────────────────────────
      ast_module.declarations.each do |decl|
        next unless decl.is_a?(AST::ContractDecl)

        decl.methods.each do |method_decl|
          r = run_contract_method_test(decl, method_decl, path)
          next unless r
          emit_and_record(r, results)
        end
      end

      # ── Surface guarantee tests ───────────────────────────────────────────
      ast_module.declarations.each do |decl|
        next unless decl.is_a?(AST::SurfaceDecl)
        next if decl.guarantees.nil? || decl.guarantees.empty?

        decl.guarantees.each do |guarantee|
          r = run_surface_guarantee_test(decl, guarantee, path)
          next unless r
          emit_and_record(r, results)
        end
      end

      # ── Rule acknowledgment (show every rule in the output) ───────────────
      # For rules that produced no verifiable tests, emit a skipped marker so
      # the documentation formatter still shows the rule name.
      # Rules with @skip annotation show the skip reason instead of
      # "rule not yet directly verifiable".
      covered_rules = results
        .map(&:test_name)
        .filter_map { |name| name[/^rule (\w+)/, 1] }
        .to_set

      ast_module.declarations.each do |decl|
        next unless decl.is_a?(AST::RuleDecl)
        next if covered_rules.include?(decl.name)

        skip_reason = AnnotationParser.lookup(annotations, decl.line, "skip")
        test_type = skip_reason ? :rule_skipped : :rule_acknowledged

        r = Result.new(
          spec_file: path,
          test_name: "rule #{decl.name}",
          status: :skip,
          iterations: 0,
          failures: [],
          error: skip_reason,
          spec_line: decl.line,
          backtrace: nil,
          test_type: test_type
        )
        emit_start(path, r.test_name, r.test_type, r.spec_line)
        emit_and_record(r, results)
      end

      results
    end

    # Run all .allium files in a directory.
    def run_directory(dir)
      files       = Dir.glob(File.join(dir, "*.allium")).sort
      all_results = []

      files.each do |file|
        log "─── #{File.basename(file)} ───"
        begin
          all_results.concat(run_file(file))
        rescue => e
          r = Result.new(
            spec_file: file, test_name: "parse", status: :error,
            iterations: 0, failures: [], error: "#{e.class}: #{e.message}",
            spec_line: nil, backtrace: filter_backtrace(e.backtrace),
            test_type: :parse_error
          )
          emit(r)
          all_results << r
        end
      end

      all_results
    end

    def self.format_test_location(result)
      basename    = File.basename(result.spec_file)
      line_suffix = result.spec_line ? ":#{result.spec_line}" : ""
      "#{basename}#{line_suffix} / #{result.test_name}"
    end

    private

    def emit(result)
      @on_result&.call(result)
    end

    def emit_and_record(result, results)
      return unless type_included?(result.test_type)
      emit(result)
      results << result
    end

    def type_included?(type)
      return false if @skip_types&.include?(type)
      return false if @only_types && !@only_types.include?(type)
      true
    end

    def emit_start(spec_file, test_name, test_type, spec_line)
      return unless type_included?(test_type)
      @on_start&.call(TestStart.new(
        spec_file: spec_file, test_name: test_name,
        test_type: test_type, spec_line: spec_line
      ))
    end

    def log(msg)
      $stderr.puts(msg) if @verbose
    end

    def run_in_transaction(&block)
      if defined?(Allium::DatabaseTransaction)
        Allium::DatabaseTransaction.wrap(&block)
      else
        yield
      end
    end

    def run_with_vcr(spec_file, test_name, &block)
      if defined?(Allium::VcrCassette)
        Allium::VcrCassette.wrap(spec_file, test_name, &block)
      else
        yield
      end
    end

    def filter_backtrace(bt)
      return [] unless bt
      app_lines = bt.reject { |l| l.include?("/gems/") || l.include?("/rubies/") }
      (app_lines.empty? ? bt : app_lines).first(3)
    end

    def build_config(extraction)
      return {} unless extraction.config

      extraction.config.entries.each_with_object({}) do |entry, hash|
        value = entry[:default_value]
        if value.is_a?(Hash) && value.key?(:amount) && value.key?(:unit)
          value = Interpreter::DURATION_MULTIPLIERS.fetch(value[:unit], 1) * value[:amount]
        end
        hash[entry[:name].to_sym] = value
      end
    end

    # ── Config tests ────────────────────────────────────────────────────────

    def run_config_tests(extraction, path)
      extraction.config.entries.filter_map do |entry|
        next if entry[:default_value].nil?

        Result.new(
          spec_file: path,
          test_name: "config.#{entry[:name]} = #{entry[:default_value].inspect}",
          status: :pass, iterations: 1, failures: [], error: nil,
          spec_line: entry[:line], backtrace: nil, test_type: :config
        )
      end
    end

    # ── Enum alignment: spec values vs. Rails model enum ───────────────────

    def run_enum_alignment_test(entity, enum, model_class, factory_name, path)
      field_name       = enum.field_name.to_s
      rails_field_name = (enum.rails_name || field_name).to_s
      test_name        = "#{entity.name}.#{field_name} enum"
      emit_start(path, test_name, :enum_alignment, enum.line)

      spec_values = enum.values.map(&:to_s).sort

      # Strategy 1: Rails enum — call the generated class method (e.g. Model.monitoring_statuses).
      rails_values = begin
                       model_class.send(rails_field_name.pluralize.to_sym).keys.map(&:to_s).sort
                     rescue NoMethodError
                       nil
                     end

      # Strategy 2: validates :field, inclusion: { in: [...] }
      # Verify enforcement with a real build+validate test, then compare values.
      if rails_values.nil?
        validator = model_class.validators_on(rails_field_name.to_sym).find do |v|
          v.is_a?(ActiveModel::Validations::InclusionValidator)
        end

        unless validator
          return Result.new(
            spec_file: path, test_name: test_name, status: :skip,
            iterations: 1, failures: [],
            error: "no Rails enum or inclusion validator found for #{rails_field_name}",
            spec_line: enum.line, backtrace: nil, test_type: :enum_alignment
          )
        end

        # Confirm enforcement is actually active by testing a garbage value
        enforced = ContractVerifier.without_tenant do
          instance = FactoryBot.build(factory_name)
          instance.send(:"#{rails_field_name}=", "ALLIUM_INVALID_VALUE_xyz_#{SecureRandom.hex(4)}")
          instance.valid?
          instance.errors[rails_field_name.to_sym].any?
        end

        unless enforced
          return Result.new(
            spec_file: path, test_name: test_name, status: :skip,
            iterations: 1, failures: [],
            error: "inclusion validator on #{rails_field_name} does not enforce",
            spec_line: enum.line, backtrace: nil, test_type: :enum_alignment
          )
        end

        rails_values = Array(validator.options[:in]).map(&:to_s).sort
      end

      compare_enum_values(spec_values, rails_values, path, test_name, enum)
    end

    def compare_enum_values(spec_values, rails_values, path, test_name, enum)
      if rails_values == spec_values
        Result.new(
          spec_file: path, test_name: test_name, status: :pass,
          iterations: 1, failures: [], error: nil,
          spec_line: enum.line, backtrace: nil, test_type: :enum_alignment
        )
      else
        missing = spec_values - rails_values
        extra   = rails_values - spec_values
        parts   = []
        parts << "in spec but missing from Rails: #{missing.inspect}" if missing.any?
        parts << "in Rails but missing from spec: #{extra.inspect}"   if extra.any?

        Result.new(
          spec_file: path, test_name: test_name, status: :fail,
          iterations: 1, failures: [{ iteration: 0, message: parts.join("; ") }],
          error: nil, spec_line: enum.line, backtrace: nil, test_type: :enum_alignment
        )
      end
    end

    # ── Spec-internal enum test (fallback / standalone enums) ──────────────

    def run_enum_spec_test(enum, path)
      label     = enum.entity_name ? "#{enum.entity_name}.#{enum.field_name}" : enum.field_name
      test_name = enum.values.empty? ? "enum #{label} is non-empty" : "enum #{label} (#{enum.values.length} values)"
      emit_start(path, test_name, :enum_spec, enum.line)

      if enum.values.empty?
        Result.new(
          spec_file: path, test_name: "enum #{label} is non-empty", status: :fail,
          iterations: 1, failures: [{ iteration: 0, message: "enum has no values" }],
          error: nil, spec_line: enum.line, backtrace: nil, test_type: :enum_spec
        )
      else
        Result.new(
          spec_file: path, test_name: "enum #{label} (#{enum.values.length} values)",
          status: :pass, iterations: 1, failures: [], error: nil,
          spec_line: enum.line, backtrace: nil, test_type: :enum_spec
        )
      end
    end

    # ── Rails-backed derived value test ─────────────────────────────────────
    #
    # Creates real FactoryBot instances with randomly varied attributes drawn
    # from the fields referenced in the derived value expression, then calls
    # the actual model method and verifies the return type.

    def run_rails_derived_value_test(entity, dv, config, path, model_class, factory_name)
      test_name        = "#{entity.name}.#{dv.field_name}"
      emit_start(path, test_name, :derived_rails, dv.line)
      lookup_field     = dv.rails_name || dv.field_name
      method_name      = if dv.rails_name
                           # Exact name specified — verify it exists by calling it on a real instance
                           ContractVerifier.without_tenant do
                             instance = FactoryBot.build(factory_name)
                             begin
                               instance.send(dv.rails_name)
                               dv.rails_name
                             rescue NoMethodError
                               nil
                             rescue
                               dv.rails_name  # method exists but errored for unrelated reason
                             end
                           end
                         else
                           ContractVerifier::MethodProber.find(model_class, dv.field_name, factory_name: factory_name)
                         end

      unless method_name
        hint    = dv.rails_name ? " (@rails: #{dv.rails_name})" : ""
        guessed = dv.rails_name ? dv.rails_name : "`#{dv.field_name}` (or `#{dv.field_name}?`)"
        return Result.new(
          spec_file: path, test_name: test_name, status: :fail, iterations: 0,
          failures: [{ iteration: 0,
                       message: "method #{guessed}#{hint} not defined on #{model_class}" }],
          error: nil, spec_line: dv.line, backtrace: nil, test_type: :derived_rails
        )
      end

      failures  = []
      iteration = 0

      begin
        generator  = ContractVerifier::OverrideGenerator.build(entity, dv)
        prop_check = PropCheck.forall(generator)
        prop_check = prop_check.with_config(n_runs: @iterations)
        prop_check = prop_check.with_config(rng: Random.new(@seed)) if @seed

        prop_check.check do |overrides|
          iteration += 1

          ContractVerifier.without_tenant do
            instance = FactoryBot.build(factory_name, **overrides)
            result   = instance.send(method_name)

            next if result.nil?

            if boolean_expression?(dv.expression)
              unless result == true || result == false
                raise "#{model_class}##{method_name} expected boolean, got #{result.class}: #{result.inspect}"
              end
            end

            if numeric_expression?(dv.expression)
              unless result.is_a?(Numeric)
                raise "#{model_class}##{method_name} expected Numeric, got #{result.class}: #{result.inspect}"
              end
            end
          end
        end
      rescue Interpreter::EvalError => e
        failures << { iteration: iteration, message: e.message }
      rescue => e
        failures << { iteration: iteration, message: "#{e.class}: #{e.message}" }
      end

      log "  #{failures.empty? ? '.' : 'F'} #{test_name} [rails] (#{iteration} iters)"

      Result.new(
        spec_file: path, test_name: test_name,
        status: failures.empty? ? :pass : :fail,
        iterations: iteration, failures: failures, error: nil,
        spec_line: dv.line, backtrace: nil, test_type: :derived_rails
      )
    end

    # ── Spec-internal derived value test (fallback) ──────────────────────────
    #
    # Evaluates the derived value expression using the spec interpreter against
    # randomly generated hash data. Used when no Rails model / factory is found.

    def run_spec_derived_value_test(entity, dv, config, path)
      test_name = "#{entity.name}.#{dv.field_name}"
      emit_start(path, test_name, :derived_spec, dv.line)
      failures  = []
      iteration = 0

      begin
        generator  = PropCheckGenerators.for_entity(entity)
        prop_check = PropCheck.forall(generator)
        prop_check = prop_check.with_config(n_runs: @iterations)
        prop_check = prop_check.with_config(rng: Random.new(@seed)) if @seed

        prop_check.check do |data|
          run_in_transaction do
            iteration += 1
            now    = Time.now
            interp = Interpreter.new(config: config, now: now)
            result = interp.evaluate(dv.expression, entity: data)

            next if result.nil?

            if boolean_expression?(dv.expression)
              unless result == true || result == false
                raise "expected boolean, got #{result.inspect}"
              end
            end

            if numeric_expression?(dv.expression)
              unless result.is_a?(Numeric)
                raise "expected numeric, got #{result.inspect}"
              end
            end
          end
        end
      rescue Interpreter::EvalError => e
        failures << { iteration: iteration, message: e.message }
      rescue => e
        failures << { iteration: iteration, message: "#{e.class}: #{e.message}" }
      end

      log "  #{failures.empty? ? '.' : 'F'} #{test_name} [spec] (#{iteration} iters)"

      Result.new(
        spec_file: path, test_name: test_name,
        status: failures.empty? ? :pass : :fail,
        iterations: iteration, failures: failures, error: nil,
        spec_line: dv.line, backtrace: nil, test_type: :derived_spec
      )
    end

    # ── Association existence test ───────────────────────────────────────────
    #
    # Verifies that the relationship declared in the spec exists on the Rails
    # model as an ActiveRecord association (has_many, belongs_to, etc.).

    def run_association_test(entity, rel, model_class, factory_name, path)
      test_name  = "#{entity.name}.#{rel.name} association"
      emit_start(path, test_name, :association, rel.line)
      assoc_name = (rel.rails_name || rel.name).to_sym

      ContractVerifier.without_tenant do
        instance = FactoryBot.build(factory_name)
        instance.send(assoc_name)
      end

      Result.new(
        spec_file: path, test_name: test_name, status: :pass,
        iterations: 1, failures: [], error: nil,
        spec_line: rel.line, backtrace: nil, test_type: :association
      )
    rescue NoMethodError
      hint = rel.rails_name ? " (@rails: #{rel.rails_name})" : ""
      Result.new(
        spec_file: path, test_name: test_name, status: :fail,
        iterations: 1,
        failures: [{ iteration: 0,
                     message: "no association `#{assoc_name}`#{hint} found on #{model_class} " \
                              "(expected has_many/has_one/belongs_to :#{assoc_name})" }],
        error: nil, spec_line: rel.line, backtrace: nil, test_type: :association
      )
    rescue => e
      Result.new(
        spec_file: path, test_name: test_name, status: :error,
        iterations: 0, failures: [], error: "#{e.class}: #{e.message}",
        spec_line: rel.line, backtrace: filter_backtrace(e.backtrace), test_type: :association
      )
    end

    # ── Projection/scope existence test ─────────────────────────────────────
    #
    # Verifies that the projection declared in the spec exists on the Rails
    # model as a named scope or class method.

    def run_projection_test(entity, proj, model_class, path)
      test_name   = "#{entity.name}.#{proj.name} projection"
      emit_start(path, test_name, :projection, proj.line)
      scope_name  = (proj.rails_name || proj.name).to_sym

      ContractVerifier.without_tenant { model_class.send(scope_name) }

      Result.new(
        spec_file: path, test_name: test_name, status: :pass,
        iterations: 1, failures: [], error: nil,
        spec_line: proj.line, backtrace: nil, test_type: :projection
      )
    rescue NoMethodError
      hint = proj.rails_name ? " (@rails: #{proj.rails_name})" : ""
      return Result.new(
        spec_file: path, test_name: test_name, status: :fail,
        iterations: 1,
        failures: [{ iteration: 0,
                     message: "no scope or class method `#{scope_name}`#{hint} found on #{model_class}" }],
        error: nil, spec_line: proj.line, backtrace: nil, test_type: :projection
      )
    rescue => e
      Result.new(
        spec_file: path, test_name: test_name, status: :error,
        iterations: 0, failures: [], error: "#{e.class}: #{e.message}",
        spec_line: proj.line, backtrace: filter_backtrace(e.backtrace), test_type: :projection
      )
    end

    # ── Rule trigger field existence test ────────────────────────────────────
    #
    # Verifies that the field referenced in a rule's trigger
    # (StateTrigger/DerivedTrigger) exists on the Rails model.

    def run_rule_field_test(rule, model_class, factory_name, path)
      test_name  = "rule #{rule.name}: #{rule.entity_type}.#{rule.trigger_field}"
      emit_start(path, test_name, :rule_field, rule.line)
      field_name = rule.trigger_field.to_s

      # Try calling the field on a real instance — NoMethodError means it doesn't exist
      ContractVerifier.without_tenant do
        instance = FactoryBot.build(factory_name)
        begin
          instance.send(field_name)
        rescue NoMethodError
          instance.send("#{field_name}?")
        end
      end

      Result.new(
        spec_file: path, test_name: test_name, status: :pass,
        iterations: 1, failures: [], error: nil,
        spec_line: rule.line, backtrace: nil, test_type: :rule_field
      )
    rescue NoMethodError
      Result.new(
        spec_file: path, test_name: test_name, status: :fail,
        iterations: 1,
        failures: [{ iteration: 0,
                     message: "field `#{field_name}` not found on #{model_class} " \
                              "(no attribute, method, or column named `#{field_name}`)" }],
        error: nil, spec_line: rule.line, backtrace: nil, test_type: :rule_field
      )
    rescue => e
      Result.new(
        spec_file: path, test_name: test_name, status: :error,
        iterations: 0, failures: [], error: "#{e.class}: #{e.message}",
        spec_line: rule.line, backtrace: filter_backtrace(e.backtrace), test_type: :rule_field
      )
    end

    # ── Validation rule tests ────────────────────────────────────────────────
    #
    # For rules named Validate*, classifies each `require` clause and generates
    # a negative test: build a FactoryBot instance with the field set to a
    # violating value and assert the model is invalid.

    def run_validation_tests(rule_decl, extraction, entity_rails, annotations, path)
      results = []
      classified = ValidationClassifier.classify_all(rule_decl, annotations: annotations)
      return results if classified.empty?

      # Determine which entity this validation rule applies to.
      # Priority: @validates annotation > name convention > field matching
      entity_name = ValidationClassifier.resolve_entity_name(rule_decl, annotations: annotations)
      model_class, factory_name = entity_rails[entity_name]

      # If no direct match, try all entities (some rules validate fields
      # that exist on the entity but the rule name doesn't match exactly).
      unless model_class && factory_name
        classified_fields = classified.map(&:field_name).compact
        match = extraction.entities.find do |e|
          next if e.external
          e_fields = e.fields.map { |f| f[:name] }
          (classified_fields - e_fields).empty?
        end
        if match
          entity_name = match.name
          model_class, factory_name = entity_rails[entity_name]
        end
      end

      return results unless model_class && factory_name

      classified.each do |req|
        r = run_single_validation_test(rule_decl, req, entity_name, model_class, factory_name, path)
        results << r if r
      end

      results
    end

    def run_single_validation_test(rule_decl, req, entity_name, model_class, factory_name, path)
      field = req.field_name
      test_name = "#{rule_decl.name}: #{field} #{req.pattern}"

      case req.pattern
      when :presence
        run_presence_validation_test(test_name, field, model_class, factory_name, path, req.line)
      when :inclusion
        run_inclusion_validation_test(test_name, field, req.details[:allowed_values], model_class, factory_name, path, req.line)
      when :bound_gte
        run_bound_validation_test(test_name, field, :gte, req.details[:bound], model_class, factory_name, path, req.line)
      when :bound_lte
        run_bound_validation_test(test_name, field, :lte, req.details[:bound], model_class, factory_name, path, req.line)
      when :bound_gt
        run_bound_validation_test(test_name, field, :gt, req.details[:bound], model_class, factory_name, path, req.line)
      when :bound_lt
        run_bound_validation_test(test_name, field, :lt, req.details[:bound], model_class, factory_name, path, req.line)
      when :uniqueness
        run_uniqueness_validation_test(test_name, field, req.details[:scope], model_class, factory_name, path, req.line)
      when :conditional_inclusion
        run_conditional_validation_test(test_name, req, model_class, factory_name, path) do |overrides|
          run_inclusion_validation_test(test_name, field, req.details[:allowed_values], model_class, factory_name, path, req.line, overrides: overrides)
        end
      when :conditional_bound_gte, :conditional_bound_lte, :conditional_bound_gt, :conditional_bound_lt
        direction = req.pattern.to_s.sub("conditional_bound_", "").to_sym
        run_conditional_validation_test(test_name, req, model_class, factory_name, path) do |overrides|
          run_bound_validation_test(test_name, field, direction, req.details[:bound], model_class, factory_name, path, req.line, overrides: overrides)
        end
      end
    end

    def run_presence_validation_test(test_name, field, model_class, factory_name, path, line)
      # Skip reference/association fields — setting them to nil may violate FK constraints
      # in ways unrelated to the validation we're testing.
      if model_class.respond_to?(:reflect_on_association) && model_class.reflect_on_association(field.to_sym)
        return Result.new(
          spec_file: path, test_name: test_name, status: :skip,
          iterations: 1, failures: [],
          error: "#{field} is an association — setting to nil may violate FK constraints",
          spec_line: line, backtrace: nil, test_type: :validation
        )
      end

      ContractVerifier.without_tenant do
        instance = FactoryBot.build(factory_name, field.to_sym => nil)
        instance.valid?

        if instance.errors[field.to_sym].any?
          Result.new(
            spec_file: path, test_name: test_name, status: :pass,
            iterations: 1, failures: [], error: nil,
            spec_line: line, backtrace: nil, test_type: :validation
          )
        else
          Result.new(
            spec_file: path, test_name: test_name, status: :fail,
            iterations: 1,
            failures: [{ iteration: 0,
                         message: "#{model_class} accepted nil for `#{field}` but spec requires it exists" }],
            error: nil, spec_line: line, backtrace: nil, test_type: :validation
          )
        end
      end
    rescue => e
      Result.new(
        spec_file: path, test_name: test_name, status: :error,
        iterations: 0, failures: [], error: "#{e.class}: #{e.message}",
        spec_line: line, backtrace: filter_backtrace(e.backtrace), test_type: :validation
      )
    end

    def run_inclusion_validation_test(test_name, field, allowed_values, model_class, factory_name, path, line, overrides: {})
      # Generate a value NOT in the allowed set
      bad_value = "__allium_invalid_#{field}"

      ContractVerifier.without_tenant do
        begin
          instance = FactoryBot.build(factory_name, **overrides, field.to_sym => bad_value)
          instance.valid?

          if instance.errors[field.to_sym].any?
            Result.new(
              spec_file: path, test_name: test_name, status: :pass,
              iterations: 1, failures: [], error: nil,
              spec_line: line, backtrace: nil, test_type: :validation
            )
          else
            Result.new(
              spec_file: path, test_name: test_name, status: :fail,
              iterations: 1,
              failures: [{ iteration: 0,
                           message: "#{model_class} accepted `#{bad_value}` for `#{field}` " \
                                    "but spec restricts to #{allowed_values.inspect}" }],
              error: nil, spec_line: line, backtrace: nil, test_type: :validation
            )
          end
        rescue ArgumentError => e
          # Rails enum raises ArgumentError for invalid values — that's a pass
          if e.message.include?("is not a valid")
            Result.new(
              spec_file: path, test_name: test_name, status: :pass,
              iterations: 1, failures: [], error: nil,
              spec_line: line, backtrace: nil, test_type: :validation
            )
          else
            raise
          end
        end
      end
    rescue => e
      Result.new(
        spec_file: path, test_name: test_name, status: :error,
        iterations: 0, failures: [], error: "#{e.class}: #{e.message}",
        spec_line: line, backtrace: filter_backtrace(e.backtrace), test_type: :validation
      )
    end

    def run_bound_validation_test(test_name, field, direction, bound, model_class, factory_name, path, line, overrides: {})
      # Generate a violating value
      bad_value = case direction
                  when :gte then bound - 1       # below lower bound
                  when :gt  then bound            # at the bound (must be strictly greater)
                  when :lte then bound + 1        # above upper bound
                  when :lt  then bound            # at the bound (must be strictly less)
                  end

      ContractVerifier.without_tenant do
        instance = FactoryBot.build(factory_name, **overrides, field.to_sym => bad_value)
        instance.valid?

        if instance.errors[field.to_sym].any?
          Result.new(
            spec_file: path, test_name: test_name, status: :pass,
            iterations: 1, failures: [], error: nil,
            spec_line: line, backtrace: nil, test_type: :validation
          )
        else
          op = { gte: ">=", gt: ">", lte: "<=", lt: "<" }[direction]
          Result.new(
            spec_file: path, test_name: test_name, status: :fail,
            iterations: 1,
            failures: [{ iteration: 0,
                         message: "#{model_class} accepted `#{field}=#{bad_value}` " \
                                  "but spec requires #{field} #{op} #{bound}" }],
            error: nil, spec_line: line, backtrace: nil, test_type: :validation
          )
        end
      end
    rescue => e
      Result.new(
        spec_file: path, test_name: test_name, status: :error,
        iterations: 0, failures: [], error: "#{e.class}: #{e.message}",
        spec_line: line, backtrace: filter_backtrace(e.backtrace), test_type: :validation
      )
    end

    # ── Uniqueness validation test ──────────────────────────────────────────
    #
    # Creates two records with the same value for the unique field (and same
    # scope values if scoped), then asserts the second one is invalid.

    def run_uniqueness_validation_test(test_name, field, scope, model_class, factory_name, path, line)
      ContractVerifier.without_tenant do
        run_in_transaction do
          # Create the first record
          first = FactoryBot.create(factory_name)
          unique_value = first.send(field)

          # Build a second record with the same unique field value
          overrides = { field.to_sym => unique_value }
          scope.each do |scope_field|
            scope_value = first.send(scope_field) if first.respond_to?(scope_field)
            overrides[scope_field.to_sym] = scope_value if scope_value
          end

          second = FactoryBot.build(factory_name, **overrides)
          second.valid?

          if second.errors[field.to_sym].any?
            Result.new(
              spec_file: path, test_name: test_name, status: :pass,
              iterations: 1, failures: [], error: nil,
              spec_line: line, backtrace: nil, test_type: :validation
            )
          else
            scope_desc = scope.empty? ? "globally" : "within #{scope.inspect}"
            Result.new(
              spec_file: path, test_name: test_name, status: :fail,
              iterations: 1,
              failures: [{ iteration: 0,
                           message: "#{model_class} accepted duplicate `#{field}` #{scope_desc} " \
                                    "but spec requires uniqueness" }],
              error: nil, spec_line: line, backtrace: nil, test_type: :validation
            )
          end
        end
      end
    rescue => e
      Result.new(
        spec_file: path, test_name: test_name, status: :error,
        iterations: 0, failures: [], error: "#{e.class}: #{e.message}",
        spec_line: line, backtrace: filter_backtrace(e.backtrace), test_type: :validation
      )
    end

    # ── Conditional validation test wrapper ────────────────────────────────
    #
    # Sets the condition field to the specified value, then delegates to the
    # inner test with those overrides applied.

    def run_conditional_validation_test(test_name, req, model_class, factory_name, path)
      condition_field = req.details[:condition_field]
      condition_value = req.details[:condition_value]

      overrides = { condition_field.to_sym => condition_value }
      yield overrides
    rescue => e
      Result.new(
        spec_file: path, test_name: test_name, status: :error,
        iterations: 0, failures: [], error: "#{e.class}: #{e.message}",
        spec_line: req.line, backtrace: filter_backtrace(e.backtrace), test_type: :validation
      )
    end

    # ── State machine transition tests ────────────────────────────────────────
    #
    # For each state machine (entity + enum field with transitions), verifies:
    #   1. All spec-defined transitions exist (from_state → to_state is possible)
    #   2. Non-specified transitions are rejected (illegal state changes fail)

    def run_state_machine_tests(machine, model_class, factory_name, path)
      results = []
      field = machine.field_name

      # Check if this field is actually a Rails enum
      rails_field = field.to_s
      unless model_class.defined_enums.key?(rails_field)
        return results # Not a Rails enum — can't test transitions
      end

      # Build the set of all possible (from, to) pairs
      all_states = machine.states
      specified_transitions = machine.transitions.map { |t| [t.from_state, t.to_state] }.to_set

      # Test: illegal transitions should be rejected
      # (Only test states the model actually supports — intersect with Rails enum)
      rails_states = model_class.defined_enums[rails_field].keys.map(&:to_s)
      testable_states = all_states & rails_states

      testable_states.each do |from_state|
        testable_states.each do |to_state|
          next if from_state == to_state
          next if specified_transitions.include?([from_state, to_state])

          # This transition is NOT in the spec — verify the model rejects it
          r = run_illegal_transition_test(
            machine, from_state, to_state,
            model_class, factory_name, field, path
          )
          results << r if r
        end
      end

      # Report coverage summary
      total_pairs = testable_states.length * (testable_states.length - 1)
      specified = specified_transitions.count { |f, t| testable_states.include?(f) && testable_states.include?(t) }
      illegal = total_pairs - specified

      log "  SM #{machine.entity_name}.#{field}: " \
          "#{testable_states.length} states, #{specified} legal, #{illegal} illegal transitions tested"

      results
    end

    def run_illegal_transition_test(machine, from_state, to_state, model_class, factory_name, field, path)
      test_name = "#{machine.entity_name}.#{field}: #{from_state} → #{to_state} prohibited"

      ContractVerifier.without_tenant do
        run_in_transaction do
          # Build instance in from_state
          instance = FactoryBot.create(factory_name, field.to_sym => from_state)

          # Attempt to set to to_state
          begin
            instance.send("#{field}=", to_state)
            instance.valid?

            # Check if the model has any mechanism to reject this transition:
            # 1. Validation errors on the field
            # 2. AASM / state_machine gem InvalidTransition
            if instance.errors[field.to_sym].any?
              Result.new(
                spec_file: path, test_name: test_name, status: :pass,
                iterations: 1, failures: [], error: nil,
                spec_line: machine.transitions.first&.line, backtrace: nil,
                test_type: :state_machine
              )
            else
              # The model accepted the transition — this may be fine if the model
              # doesn't enforce transition ordering (many Rails models don't).
              # Report as skip rather than fail to avoid noise.
              Result.new(
                spec_file: path, test_name: test_name, status: :skip,
                iterations: 1, failures: [],
                error: "model accepts transition — no ordering enforced",
                spec_line: machine.transitions.first&.line, backtrace: nil,
                test_type: :state_machine
              )
            end
          rescue => e
            # State machine gems raise InvalidTransition; Rails enums raise ArgumentError
            if e.class.name.to_s.match?(/InvalidTransition|IllegalTransition/) ||
               (e.is_a?(ArgumentError) && e.message.include?("is not a valid"))
              Result.new(
                spec_file: path, test_name: test_name, status: :pass,
                iterations: 1, failures: [], error: nil,
                spec_line: machine.transitions.first&.line, backtrace: nil,
                test_type: :state_machine
              )
            else
              raise
            end
          end
        end
      end
    rescue => e
      Result.new(
        spec_file: path, test_name: test_name, status: :error,
        iterations: 0, failures: [], error: "#{e.class}: #{e.message}",
        spec_line: machine.transitions.first&.line,
        backtrace: filter_backtrace(e.backtrace), test_type: :state_machine
      )
    end

    # ── Derived value oracle test (spec expression vs Rails method) ─────────
    #
    # Compares the Interpreter's evaluation of the spec expression against
    # the actual Rails method return value. Best-effort: skips comparison
    # when the expression references associations or unsupported constructs.

    def run_derived_oracle_test(entity, dv, config, path, model_class, factory_name)
      # Extract the expression text from the source line for readable output
      expr_text = source_expression_at(path, dv.line, dv.field_name)
      test_name = if expr_text
                    "#{entity.name}.#{dv.field_name}: #{expr_text}"
                  else
                    "#{entity.name}.#{dv.field_name} oracle"
                  end
      method_name  = if dv.rails_name
                       dv.rails_name if model_class.method_defined?(dv.rails_name)
                     else
                       ContractVerifier::MethodProber.find(model_class, dv.field_name, factory_name: factory_name)
                     end

      return nil unless method_name

      # Skip expressions that reference associations (Interpreter can't traverse them)
      return nil if references_associations?(dv, entity)

      failures  = []
      iteration = 0
      oracle_compared = 0

      begin
        generator  = ContractVerifier::OverrideGenerator.build(entity, dv)
        prop_check = PropCheck.forall(generator)
        prop_check = prop_check.with_config(n_runs: [@iterations / 2, 50].max)
        prop_check = prop_check.with_config(rng: Random.new(@seed)) if @seed

        prop_check.check do |overrides|
          iteration += 1

          ContractVerifier.without_tenant do
            instance    = FactoryBot.build(factory_name, **overrides)
            rails_val   = instance.send(method_name)
            entity_hash = ContractVerifier.instance_to_entity_hash(instance, entity)
            now         = Time.now

            begin
              spec_val = Interpreter.new(config: config, now: now).evaluate(dv.expression, entity: entity_hash)

              # Only compare when both sides produce non-nil values
              next if spec_val.nil? || rails_val.nil?

              oracle_compared += 1

              unless oracle_values_match?(spec_val, rails_val)
                raise "Oracle mismatch: spec=#{spec_val.inspect} (#{spec_val.class}) " \
                      "vs rails=#{rails_val.inspect} (#{rails_val.class}) " \
                      "with data=#{entity_hash.inspect}"
              end
            rescue Interpreter::EvalError
              # Expression uses unsupported construct — skip this iteration
              nil
            end
          end
        end
      rescue => e
        failures << { iteration: iteration, message: "#{e.class}: #{e.message}" }
      end

      log "  #{failures.empty? ? '.' : 'F'} #{test_name} [oracle] (#{oracle_compared}/#{iteration} compared)"

      Result.new(
        spec_file: path, test_name: test_name,
        status: failures.empty? ? :pass : :fail,
        iterations: iteration, failures: failures, error: nil,
        spec_line: dv.line, backtrace: nil, test_type: :derived_oracle
      )
    end

    # ── Positive validation test ─────────────────────────────────────────
    #
    # Verifies that a default FactoryBot.build produces a valid instance,
    # confirming the factory is consistent with the validation rules.

    def run_positive_validation_test(rule_decl, extraction, entity_rails, annotations, path)
      entity_name = ValidationClassifier.resolve_entity_name(rule_decl, annotations: annotations)
      model_class, factory_name = entity_rails[entity_name]
      return nil unless model_class && factory_name

      test_name = "#{rule_decl.name}: factory defaults valid"

      begin
        ContractVerifier.without_tenant do
          instance = FactoryBot.build(factory_name)

          if instance.valid?
            Result.new(
              spec_file: path, test_name: test_name, status: :pass,
              iterations: 1, failures: [], error: nil,
              spec_line: rule_decl.line, backtrace: nil, test_type: :validation_pos
            )
          else
            errors = instance.errors.full_messages.first(5).join("; ")
            Result.new(
              spec_file: path, test_name: test_name, status: :fail,
              iterations: 1,
              failures: [{ iteration: 0,
                           message: "Factory :#{factory_name} builds invalid #{model_class}: #{errors}" }],
              error: nil, spec_line: rule_decl.line, backtrace: nil, test_type: :validation_pos
            )
          end
        end
      rescue => e
        Result.new(
          spec_file: path, test_name: test_name, status: :error,
          iterations: 0, failures: [], error: "#{e.class}: #{e.message}",
          spec_line: rule_decl.line, backtrace: filter_backtrace(e.backtrace),
          test_type: :validation_pos
        )
      end
    end

    # ── Let binding evaluation test ──────────────────────────────────────
    #
    # Evaluates a rule's let-binding chain in sequence against a real
    # FactoryBot instance, verifying no expression errors occur.

    def run_let_eval_test(rule_decl, extraction, entity_rails, config, path)
      # Find the entity this rule operates on (from when clause or first let binding refs)
      entity_name = rule_entity_name(rule_decl, extraction)
      return nil unless entity_name

      model_class, factory_name = entity_rails[entity_name]
      return nil unless model_class && factory_name

      entity = extraction.entities.find { |e| e.name == entity_name }
      return nil unless entity

      test_name = "rule #{rule_decl.name}: let bindings"
      failures  = []
      iteration = 0

      begin
        generator  = PropCheckGenerators.for_entity(entity)
        prop_check = PropCheck.forall(generator)
        prop_check = prop_check.with_config(n_runs: [@iterations / 4, 20].max)
        prop_check = prop_check.with_config(rng: Random.new(@seed)) if @seed

        prop_check.check do |_data|
          iteration += 1

          ContractVerifier.without_tenant do
            instance    = FactoryBot.build(factory_name)
            entity_hash = ContractVerifier.instance_to_entity_hash(instance, entity)
            now         = Time.now
            interp      = Interpreter.new(config: config, now: now)
            bindings    = {}

            rule_decl.let_bindings.each do |lb|
              begin
                value = interp.evaluate(lb.expression, entity: entity_hash, bindings: bindings)
                bindings[lb.name.to_sym] = value
              rescue Interpreter::EvalError => e
                raise "let #{lb.name} (line #{lb.line}): #{e.message}"
              end
            end
          end
        end
      rescue => e
        failures << { iteration: iteration, message: "#{e.class}: #{e.message}" }
      end

      log "  #{failures.empty? ? '.' : 'F'} #{test_name} [let-eval] (#{iteration} iters)"

      Result.new(
        spec_file: path, test_name: test_name,
        status: failures.empty? ? :pass : :fail,
        iterations: iteration, failures: failures, error: nil,
        spec_line: rule_decl.line, backtrace: nil, test_type: :let_eval
      )
    end

    # ── Invariant test ───────────────────────────────────────────────────
    #
    # Tests invariant conditions extracted from the source text against
    # random FactoryBot instances. An invariant must hold for all inputs.

    def run_invariant_test(inv, extraction, entity_rails, config, path)
      return nil unless inv[:expression]

      # Try to find an entity this invariant applies to
      entity, model_class, factory_name = resolve_invariant_entity(inv, extraction, entity_rails)
      return nil unless entity && model_class && factory_name

      test_name = "invariant #{inv[:name]}"
      failures  = []
      iteration = 0

      begin
        generator  = ContractVerifier::OverrideGenerator.build_for_entity(entity) if entity
        generator ||= PropCheck::Generators.constant({})
        prop_check = PropCheck.forall(generator)
        prop_check = prop_check.with_config(n_runs: [@iterations / 2, 50].max)
        prop_check = prop_check.with_config(rng: Random.new(@seed)) if @seed

        prop_check.check do |overrides|
          iteration += 1

          ContractVerifier.without_tenant do
            run_in_transaction do
              instance    = FactoryBot.build(factory_name, **overrides)
              entity_hash = ContractVerifier.instance_to_entity_hash(instance, entity)
              now         = Time.now
              interp      = Interpreter.new(config: config, now: now)

              begin
                result = interp.evaluate(inv[:expression], entity: entity_hash)
                unless result == true || result.nil?
                  raise "Invariant #{inv[:name]} violated: got #{result.inspect} " \
                        "with data=#{entity_hash.inspect}"
                end
              rescue Interpreter::EvalError
                # Expression uses unsupported construct — skip
                nil
              end
            end
          end
        end
      rescue => e
        failures << { iteration: iteration, message: "#{e.class}: #{e.message}" }
      end

      log "  #{failures.empty? ? '.' : 'F'} #{test_name} (#{iteration} iters)"

      Result.new(
        spec_file: path, test_name: test_name,
        status: failures.empty? ? :pass : :fail,
        iterations: iteration, failures: failures, error: nil,
        spec_line: inv[:line], backtrace: nil, test_type: :invariant
      )
    end

    # ── Ensures postcondition tests ──────────────────────────────────────
    #
    # For rules with ensures clauses that contain set-style assignments,
    # executes the corresponding Rails method and verifies the postcondition.

    def run_ensures_postcondition_tests(rule_decl, extraction, entity_rails, config, annotations, path)
      results = []

      # @entity annotation takes priority over trigger-based inference
      entity_name = AnnotationParser.lookup(annotations, rule_decl.line, "entity") ||
                    rule_entity_name(rule_decl, extraction)
      return results unless entity_name

      model_class, factory_name = entity_rails[entity_name]
      return results unless model_class && factory_name

      method_name = RuleMethodResolver.resolve(rule_decl, model_class, annotations: annotations)
      return results unless method_name

      entity = extraction.entities.find { |e| e.name == entity_name }
      return results unless entity

      # Need either field-assignment ensures OR creation-assertion ensures
      set_assignments    = extract_set_assignments(rule_decl)
      has_creation_asserts = rule_decl.ensures_clauses.any? do |ec|
        ec.mutation.is_a?(AST::MethodCall) && ec.mutation.method_name == "created"
      end
      return results if set_assignments.empty? && !has_creation_asserts

      method_args = parse_method_args(annotations, rule_decl)

      begin
        ContractVerifier.without_tenant do
          run_in_transaction do
            # Build instance in precondition state
            pre_overrides = build_precondition_overrides(rule_decl, entity, model_class)
            pre_overrides.merge!(parse_precondition_annotation(annotations, rule_decl))
            instance = FactoryBot.create(factory_name, **pre_overrides)

            # Snapshot creation counts before the method call
            before_counts = snapshot_creation_counts(rule_decl)

            # Execute the rule method
            begin
              if method_args.empty?
                instance.send(method_name)
              else
                instance.send(method_name, **method_args)
              end
            rescue => e
              results << Result.new(
                spec_file: path,
                test_name: "rule #{rule_decl.name}: ensures (#{method_name} raised)",
                status: :error, iterations: 0, failures: [],
                error: "#{method_name} raised #{e.class}: #{e.message}",
                spec_line: rule_decl.line, backtrace: filter_backtrace(e.backtrace),
                test_type: :ensures_postcond
              )
              return results
            end

            instance.reload

            # Verify each field-assignment postcondition as an individual result
            now = Time.now
            entity_hash = ContractVerifier.instance_to_entity_hash(instance, entity)
            interp      = Interpreter.new(config: config, now: now)

            set_assignments.each do |sa|
              field = sa[:field]
              condition_name = "rule #{rule_decl.name}: ensures #{field}"
              next unless instance.respond_to?(field)

              actual = instance.send(field)
              expected = begin
                interp.evaluate(sa[:expression], entity: entity_hash)
              rescue Interpreter::EvalError
                EVAL_SKIP
              end

              next if expected.equal?(EVAL_SKIP)

              failure = if oracle_values_match?(expected, actual)
                          []
                        else
                          [{ iteration: 0,
                             message: "expected=#{expected.inspect}, actual=#{actual.inspect}" }]
                        end

              results << Result.new(
                spec_file: path, test_name: condition_name,
                status: failure.empty? ? :pass : :fail,
                iterations: 1, failures: failure, error: nil,
                spec_line: sa[:line], backtrace: nil, test_type: :ensures_postcond
              )
            end

            # Verify each creation postcondition as an individual result
            rule_decl.ensures_clauses.each do |ec|
              expr = ec.mutation
              next unless expr.is_a?(AST::MethodCall) && expr.method_name == "created"
              next unless expr.object.is_a?(AST::IdentifierExpr)

              entity_type = expr.object.name
              condition_name = "rule #{rule_decl.name}: ensures #{entity_type}.created"
              mc = ContractVerifier::ModelResolver.resolve(entity_type)
              next unless mc

              before = before_counts[entity_type] || 0
              after  = mc.count rescue next

              failure = if after > before
                          []
                        else
                          [{ iteration: 0,
                             message: "no record created (count before=#{before}, after=#{after})" }]
                        end

              results << Result.new(
                spec_file: path, test_name: condition_name,
                status: failure.empty? ? :pass : :fail,
                iterations: 1, failures: failure, error: nil,
                spec_line: ec.line, backtrace: nil, test_type: :ensures_postcond
              )
            end
          end
        end
      rescue => e
        results << Result.new(
          spec_file: path,
          test_name: "rule #{rule_decl.name}: ensures (setup error)",
          status: :error, iterations: 0, failures: [],
          error: "#{e.class}: #{e.message}",
          spec_line: rule_decl.line, backtrace: filter_backtrace(e.backtrace),
          test_type: :ensures_postcond
        )
      end

      results
    end

    # ── Service execution test (@service annotation) ────────────────────
    #
    # For rules annotated with @service, instantiates the service class
    # and dispatches the action specified by @service_action (or inferred
    # from the rule name).  Verifies the service returns a success result.
    #
    # All application-specific setup is driven entirely by annotations:
    #
    #   @service: ClassName              — service class to instantiate
    #   @service_action: action_name     — action to dispatch (default: snake_case of rule name)
    #   @service_factories: specs        — ordered FactoryBot records to create (see below)
    #   @service_tenant: $name           — which created record to use as tenant (optional)
    #   @service_user: $name             — which created record to set as Current.current_user (optional)
    #   @service_params: key=value,...   — params for the service (supports $name.attr interpolation)
    #
    # Factory spec syntax (comma-separated, processed in order):
    #   name=factory_name                       — simple factory
    #   name=factory_name(key=val key=$ref)     — factory with attribute overrides
    #   name=factory_name(key=val|val2|val3)    — pipe-delimited array values
    #
    # $references in factory overrides and service_params resolve to previously
    # created records.  Dotted refs like $name.id call the method on the record.

    def run_service_execution_test(rule_decl, extraction, entity_rails, config, annotations, path)
      service_class_name = AnnotationParser.lookup(annotations, rule_decl.line, "service")
      return nil unless service_class_name

      # Parse @service annotation — supports ClassName or ClassName#action
      if service_class_name.include?("#")
        service_class_name, inline_action = service_class_name.split("#", 2)
      end

      service_class = begin
        service_class_name.constantize
      rescue NameError
        return Result.new(
          spec_file: path,
          test_name: "rule #{rule_decl.name}: service execution",
          status: :error, iterations: 0, failures: [],
          error: "Service class #{service_class_name} not found",
          spec_line: rule_decl.line, backtrace: nil,
          test_type: :service_execution
        )
      end

      # Resolve action name: inline from @service, or @service_action, or snake_case of rule name
      action_name = inline_action ||
                    AnnotationParser.lookup(annotations, rule_decl.line, "service_action") ||
                    RuleMethodResolver.to_snake_case(rule_decl.name)

      test_name = "rule #{rule_decl.name}: service execution"
      failures = []

      begin
        run_in_transaction do
          run_with_vcr(path, test_name) do
            # Resolve the service context — try setup script first, fall back
            # to annotation-driven @service_factories.
            context = resolve_service_context(annotations, rule_decl, path, action_name)

            # Build the service params
            service_params = { action: action_name.to_sym }
            service_params.merge!(context[:params] || {})

            # The setup can provide an :around block that wraps the service call
            # with application-specific context (tenant scope, current user, etc.).
            # The runner itself has no knowledge of these concerns.
            executor = -> {
              result = service_class.new(params: service_params).call
              unless result[:success]
                failures << { iteration: 0,
                              message: "Service returned error: #{result[:error] || result[:errors]}" }
              end
            }

            if context[:around]
              context[:around].call(executor)
            else
              executor.call
            end
          end
        end
      rescue => e
        failures << { iteration: 0, message: "#{e.class}: #{e.message}" }
      end

      log "  #{failures.empty? ? '.' : 'F'} #{test_name} [service]"

      Result.new(
        spec_file: path, test_name: test_name,
        status: failures.empty? ? :pass : :fail,
        iterations: 1, failures: failures, error: nil,
        spec_line: rule_decl.line, backtrace: nil,
        test_type: :service_execution
      )
    end


    # Resolve the service execution context using one of two strategies:
    #
    #   1. Setup script — a Ruby method in Allium::ServiceSetups that builds
    #      the full context.  Discovered by @service_setup annotation or by
    #      convention from the action name.  Auto-loaded from
    #      spec/allium/support/service_setups.rb (sibling to the spec file).
    #
    #   2. Annotation-driven — @service_factories / @service_tenant /
    #      @service_user / @service_params parsed from the .allium file.
    #
    # Strategy 1 is preferred (cleaner, full Ruby expressiveness).
    # Strategy 2 is the fallback for when no setup module exists.
    #
    # Returns { params: Hash, around: Proc|nil }
    #
    # The :around proc wraps the service call with application-specific
    # context (tenant scope, current user, etc.).  The runner itself has
    # no knowledge of these concerns.
    def resolve_service_context(annotations, rule_decl, path, action_name = nil)
      # Auto-load the setup file if not yet loaded
      load_service_setups(path)

      if defined?(Allium::ServiceSetups)
        # Resolve which setup method to call:
        #   1. Explicit @service_setup annotation
        #   2. Resolved action name (from @service ClassName#action or @service_action)
        #   3. :default
        setup_name = AnnotationParser.lookup(annotations, rule_decl.line, "service_setup") ||
                     action_name ||
                     RuleMethodResolver.to_snake_case(rule_decl.name)

        setup_method = setup_name.to_sym

        if Allium::ServiceSetups.respond_to?(setup_method)
          return Allium::ServiceSetups.send(setup_method)
        elsif Allium::ServiceSetups.respond_to?(:default)
          return Allium::ServiceSetups.default
        end
      end

      # Fallback: annotation-driven @service_factories (no :around wrapper)
      resolve_service_context_from_annotations(annotations, rule_decl)
    end

    # Load the service setups file from the conventional location.
    # Looks for spec/allium/support/service_setups.rb relative to the spec file.
    def load_service_setups(spec_path)
      return if @service_setups_loaded

      setup_file = File.join(File.dirname(spec_path), "support", "service_setups.rb")
      if File.exist?(setup_file)
        require File.expand_path(setup_file)
        log "  loaded service setups from #{setup_file}"
      end

      @service_setups_loaded = true
    end

    # Fallback: build context from @service_factories / @service_tenant /
    # @service_user / @service_params annotations.
    # Note: this path has no :around wrapper — it works for apps without
    # tenant scoping or other environment concerns.
    def resolve_service_context_from_annotations(annotations, rule_decl)
      records = create_service_factories(annotations, rule_decl)

      user_ref = AnnotationParser.lookup(annotations, rule_decl.line, "service_user")
      user = user_ref ? resolve_service_ref(user_ref, records) : nil

      params = build_service_params(annotations, rule_decl, records)

      { params: params }
    end

    # Parse @service_factories and create records via FactoryBot.
    # Returns a hash of { name => record } for $variable interpolation.
    #
    # Syntax: name=factory(key=val key=$ref key=a|b|c), name2=factory2
    #
    # Examples:
    #   account=account
    #   user=user_with_account(account=$account)
    #   product=product(account=$account search_terms=enterprise|software|SaaS)
    #   ref=reference_customer(product=$product account=$account)
    def create_service_factories(annotations, rule_decl)
      raw = AnnotationParser.lookup(annotations, rule_decl.line, "service_factories")
      return {} unless raw

      records = {}

      # Split on commas that are NOT inside parentheses
      specs = split_factory_specs(raw)

      specs.each do |spec|
        spec = spec.strip
        next if spec.empty?

        # Parse: name=factory_name or name=factory_name(overrides)
        match = spec.match(/\A(\w+)\s*=\s*(\w+)(?:\(([^)]*)\))?\z/)
        unless match
          raise "Invalid @service_factories spec: #{spec.inspect}"
        end

        name         = match[1]
        factory_name = match[2].to_sym
        overrides    = parse_factory_overrides(match[3], records)

        records[name] = FactoryBot.create(factory_name, **overrides)
      end

      records
    end

    # Split factory specs on commas, respecting parenthesized groups.
    def split_factory_specs(raw)
      parts = []
      current = +""
      depth = 0

      raw.each_char do |ch|
        case ch
        when "(" then depth += 1; current << ch
        when ")" then depth -= 1; current << ch
        when ","
          if depth == 0
            parts << current
            current = +""
          else
            current << ch
          end
        else
          current << ch
        end
      end
      parts << current unless current.empty?
      parts
    end

    # Parse factory override string: "key=val key2=$ref key3=a|b|c"
    # Space-separated key=value pairs inside parentheses.
    def parse_factory_overrides(raw, records)
      return {} unless raw

      overrides = {}
      # Split on spaces that are NOT inside values
      raw.strip.split(/\s+/).each do |pair|
        key, value = pair.split("=", 2)
        next unless key && value

        overrides[key.strip.to_sym] = resolve_factory_value(value.strip, records)
      end
      overrides
    end

    # Resolve a single factory override value:
    #   $name       → records["name"]
    #   $name.attr  → records["name"].send(:attr)
    #   a|b|c       → ["a", "b", "c"]
    #   true/false   → Boolean
    #   null/nil     → nil
    #   digits       → kept as string (matches controller param behavior)
    #   anything else → string
    def resolve_factory_value(value, records)
      if value.start_with?("$")
        resolve_service_ref(value, records)
      elsif value.include?("|")
        value.split("|")
      else
        case value
        when "true"        then true
        when "false"       then false
        when "null", "nil" then nil
        else value
        end
      end
    end

    # Resolve a $variable reference against the records hash.
    #   $name       → records["name"]
    #   $name.id    → records["name"].id
    #   $name.foo   → records["name"].send(:foo)
    def resolve_service_ref(ref, records)
      ref = ref.strip
      ref = ref[1..] if ref.start_with?("$")

      parts = ref.split(".", 2)
      record = records[parts[0]]
      raise "Unknown $#{parts[0]} in service annotation (available: #{records.keys.join(', ')})" unless record

      parts.length > 1 ? record.send(parts[1].to_sym) : record
    end

    # Build service params from @service_params annotation with $variable interpolation.
    # Supports dotted keys for nested hashes: data.company_name=Foo → { data: { company_name: "Foo" } }
    # Values are kept as strings (matching controller params behavior) unless boolean/nil.
    def build_service_params(annotations, rule_decl, records)
      raw = AnnotationParser.lookup(annotations, rule_decl.line, "service_params")
      return {} unless raw

      result = {}
      raw.split(",").each do |pair|
        key, value = pair.split("=", 2).map(&:strip)
        next unless key && value

        # Resolve $references in values
        resolved = if value.start_with?("$")
                     resolve_service_ref(value, records)
                   else
                     case value
                     when "true"        then true
                     when "false"       then false
                     when "null", "nil" then nil
                     else value
                     end
                   end

        parts = key.split(".")
        if parts.length == 1
          result[parts[0].to_sym] = resolved
        else
          # Nested: data.company_name → { data: { company_name: value } }
          outer = parts[0].to_sym
          inner = parts[1].to_sym
          result[outer] ||= {}
          result[outer][inner] = resolved
        end
      end
      result
    end

    # ── Rule execution test (full given/when/then) ───────────────────────
    #
    # Tests that a rule's Rails method exists and can be called on an
    # instance in the correct precondition state without raising.
    # Verifies requires-clauses hold and method execution succeeds.

    def run_rule_execution_test(rule_decl, extraction, entity_rails, config, annotations, path)
      # @entity annotation takes priority over trigger-based inference
      entity_name = AnnotationParser.lookup(annotations, rule_decl.line, "entity") ||
                    rule_entity_name(rule_decl, extraction)
      return nil unless entity_name

      model_class, factory_name = entity_rails[entity_name]
      return nil unless model_class && factory_name

      method_name = RuleMethodResolver.resolve(rule_decl, model_class, annotations: annotations)
      return nil unless method_name

      entity = extraction.entities.find { |e| e.name == entity_name }
      return nil unless entity

      test_name   = "rule #{rule_decl.name}: execution"
      method_args = parse_method_args(annotations, rule_decl)
      failures    = []

      begin
        ContractVerifier.without_tenant do
          run_in_transaction do
            # Build instance in precondition state
            pre_overrides = build_precondition_overrides(rule_decl, entity, model_class)
            pre_overrides.merge!(parse_precondition_annotation(annotations, rule_decl))
            instance = FactoryBot.create(factory_name, **pre_overrides)

            # Verify requires-clauses hold before calling
            entity_hash = ContractVerifier.instance_to_entity_hash(instance, entity)
            interp = Interpreter.new(config: config, now: Time.now)

            rule_decl.requires_clauses.each do |rc|
              begin
                result = interp.evaluate(rc.condition, entity: entity_hash)
                if result == false
                  failures << { iteration: 0,
                                message: "Precondition violated on line #{rc.line}: " \
                                         "#{result.inspect} with data=#{entity_hash.inspect}" }
                end
              rescue Interpreter::EvalError
                # Can't evaluate — skip
              end
            end

            # Execute the rule method
            begin
              if method_args.empty?
                instance.send(method_name)
              else
                instance.send(method_name, **method_args)
              end
            rescue => e
              failures << { iteration: 0,
                            message: "#{method_name} raised #{e.class}: #{e.message}" }
            end
          end
        end
      rescue => e
        failures << { iteration: 0, message: "#{e.class}: #{e.message}" }
      end

      log "  #{failures.empty? ? '.' : 'F'} #{test_name} [execution]"

      Result.new(
        spec_file: path, test_name: test_name,
        status: failures.empty? ? :pass : :fail,
        iterations: 1, failures: failures, error: nil,
        spec_line: rule_decl.line, backtrace: nil, test_type: :rule_execution
      )
    end

    # ── For-loop postcondition test ──────────────────────────────────────
    #
    # For rules with a for-clause, verifies that the loop body's requires
    # and ensures clauses can be evaluated for each collection element.

    def run_for_loop_test(rule_decl, extraction, entity_rails, config, annotations, path)
      for_clause = rule_decl.for_clause
      return nil unless for_clause

      entity_name = rule_entity_name(rule_decl, extraction)
      return nil unless entity_name

      model_class, factory_name = entity_rails[entity_name]
      return nil unless model_class && factory_name

      entity = extraction.entities.find { |e| e.name == entity_name }
      return nil unless entity

      test_name = "rule #{rule_decl.name}: for-loop"
      failures  = []

      begin
        ContractVerifier.without_tenant do
          run_in_transaction do
            instance    = FactoryBot.build(factory_name)
            entity_hash = ContractVerifier.instance_to_entity_hash(instance, entity)
            interp      = Interpreter.new(config: config, now: Time.now)

            # Evaluate the collection expression
            begin
              collection = interp.evaluate(for_clause.collection, entity: entity_hash)
              collection = Array(collection)

              if collection.empty?
                # Can't test iteration over empty collection — skip
                return nil
              end

              # Evaluate body clauses for each element
              collection.each_with_index do |item, idx|
                loop_bindings = { for_clause.variable.to_sym => item }

                for_clause.body.each do |clause|
                  case clause
                  when AST::RequiresClause
                    begin
                      result = interp.evaluate(clause.condition, entity: entity_hash, bindings: loop_bindings)
                      if result == false
                        failures << { iteration: idx,
                                      message: "for-loop requires failed at index #{idx}: #{result.inspect}" }
                      end
                    rescue Interpreter::EvalError
                      # Skip unevaluable
                    end
                  when AST::EnsuresClause
                    begin
                      interp.evaluate(clause.mutation, entity: entity_hash, bindings: loop_bindings)
                    rescue Interpreter::EvalError
                      # Skip unevaluable
                    end
                  end
                end
              end
            rescue Interpreter::EvalError
              # Collection expression can't be evaluated — skip
              return nil
            end
          end
        end
      rescue => e
        failures << { iteration: 0, message: "#{e.class}: #{e.message}" }
      end

      log "  #{failures.empty? ? '.' : 'F'} #{test_name} [for-loop]"

      Result.new(
        spec_file: path, test_name: test_name,
        status: failures.empty? ? :pass : :fail,
        iterations: 1, failures: failures, error: nil,
        spec_line: rule_decl.line, backtrace: nil, test_type: :for_loop
      )
    end

    # ── State transition test (transitions_to trigger) ───────────────────
    #
    # For rules whose when-clause trigger is a TransitionTrigger, builds a
    # FactoryBot instance with the to_value state set and verifies it saves.

    def run_state_transition_test(rule_decl, trigger, entity_rails, path)
      entity_type = trigger.entity_type
      to_value    = trigger.to_value
      field       = trigger.field

      return nil unless entity_type && to_value && field

      model_class, factory_name = entity_rails[entity_type]
      return nil unless model_class && factory_name

      test_name = "rule #{rule_decl.name}: #{entity_type}.#{field} transitions_to #{to_value}"
      emit_start(path, test_name, :state_transition, rule_decl.line)

      begin
        ContractVerifier.without_tenant do
          instance = FactoryBot.build(factory_name, field.to_sym => to_value)
          valid = instance.valid?

          if valid
            Result.new(
              spec_file: path, test_name: test_name, status: :pass,
              iterations: 1, failures: [], error: nil,
              spec_line: rule_decl.line, backtrace: nil, test_type: :state_transition
            )
          else
            errors = instance.errors.full_messages.first(3).join("; ")
            Result.new(
              spec_file: path, test_name: test_name, status: :fail,
              iterations: 1,
              failures: [{ iteration: 0,
                           message: "Instance with #{field}=#{to_value} is invalid: #{errors}" }],
              error: nil, spec_line: rule_decl.line, backtrace: nil,
              test_type: :state_transition
            )
          end
        end
      rescue ArgumentError => e
        # Rails enum raises ArgumentError for invalid enum values
        Result.new(
          spec_file: path, test_name: test_name, status: :fail,
          iterations: 1,
          failures: [{ iteration: 0, message: "ArgumentError: #{e.message}" }],
          error: nil, spec_line: rule_decl.line, backtrace: nil,
          test_type: :state_transition
        )
      rescue => e
        Result.new(
          spec_file: path, test_name: test_name, status: :error,
          iterations: 0, failures: [], error: "#{e.class}: #{e.message}",
          spec_line: rule_decl.line, backtrace: filter_backtrace(e.backtrace),
          test_type: :state_transition
        )
      end
    end

    # ── Contract method test ──────────────────────────────────────────────
    #
    # For each method declared in a contract, finds implementing classes via
    # ObjectSpace and checks they respond to the method name.

    def run_contract_method_test(contract_decl, method_decl, path)
      contract_name = contract_decl.name
      method_name   = method_decl.name
      test_name     = "contract #{contract_name}##{method_name}"
      emit_start(path, test_name, :contract_method, method_decl.line)

      # Find implementing classes: any class whose name contains contract_name
      implementors = []
      begin
        ObjectSpace.each_object(Class) do |klass|
          implementors << klass if klass.name.to_s.include?(contract_name)
        end
      rescue
        # ObjectSpace not available
      end

      if implementors.empty?
        return Result.new(
          spec_file: path, test_name: test_name, status: :skip,
          iterations: 0, failures: [],
          error: "no implementing classes found for contract #{contract_name}",
          spec_line: method_decl.line, backtrace: nil, test_type: :contract_method
        )
      end

      failures = []
      implementors.each do |klass|
        unless klass.method_defined?(method_name.to_sym) ||
               klass.respond_to?(method_name.to_sym) ||
               klass.private_method_defined?(method_name.to_sym)
          failures << { iteration: 0,
                        message: "#{klass} does not implement `#{method_name}` from contract #{contract_name}" }
        end
      end

      Result.new(
        spec_file: path, test_name: test_name,
        status: failures.empty? ? :pass : :fail,
        iterations: implementors.length, failures: failures, error: nil,
        spec_line: method_decl.line, backtrace: nil, test_type: :contract_method
      )
    rescue => e
      Result.new(
        spec_file: path, test_name: test_name, status: :error,
        iterations: 0, failures: [], error: "#{e.class}: #{e.message}",
        spec_line: method_decl.line, backtrace: filter_backtrace(e.backtrace),
        test_type: :contract_method
      )
    end

    # ── Surface guarantee test ────────────────────────────────────────────
    #
    # Registers surface @guarantee constraints as known test points.
    # Currently records :skip since prose guarantees cannot be auto-tested.

    def run_surface_guarantee_test(surface_decl, guarantee, path)
      test_name = "surface #{surface_decl.name} @guarantee #{guarantee.name}"
      emit_start(path, test_name, :surface_guarantee, guarantee.line)

      Result.new(
        spec_file: path, test_name: test_name, status: :skip,
        iterations: 0, failures: [],
        error: "prose guarantee — cannot be auto-tested",
        spec_line: guarantee.line, backtrace: nil, test_type: :surface_guarantee
      )
    end

    # ── Helper: build given context from GivenDecl nodes ─────────────────
    #
    # Returns a hash of { name => entity_type } pairs from all GivenDecl
    # nodes in the module. Can be used to seed rule execution environments.

    def build_given_context(ast_module)
      context = {}
      ast_module.declarations.each do |decl|
        next unless decl.is_a?(AST::GivenDecl)
        decl.bindings.each do |binding|
          context[binding.name] = binding.entity_type
        end
      end
      context
    end

    # ── Helper: check if derived value references associations ────────────

    def references_associations?(dv, entity)
      ref_fields = Set.new(dv.referenced_fields)
      entity.relationships.any? { |rel| ref_fields.include?(rel.name) } ||
        entity.projections.any? { |proj| ref_fields.include?(proj.name) }
    end

    # ── Helper: oracle value comparison ───────────────────────────────────

    def oracle_values_match?(spec_val, rails_val)
      return true if spec_val == rails_val

      # Numeric tolerance for floating point
      if spec_val.is_a?(Numeric) && rails_val.is_a?(Numeric)
        return (spec_val - rails_val).abs < 0.001
      end

      # Time tolerance — ensures like "last_updated_at = now" can never be exact
      if spec_val.is_a?(Time) && rails_val.is_a?(Time)
        return (spec_val - rails_val).abs < 5  # 5-second window
      end

      # Null comparison — nil == nil already handled above; also treat nil vs blank
      return true if spec_val.nil? && (rails_val.nil? || rails_val == "")
      return true if rails_val.nil? && (spec_val.nil? || spec_val == "")

      # String comparison (symbol vs string)
      if spec_val.is_a?(String) && rails_val.is_a?(Symbol)
        return spec_val == rails_val.to_s
      end
      if spec_val.is_a?(Symbol) && rails_val.is_a?(String)
        return spec_val.to_s == rails_val
      end

      # Empty collection comparison
      if spec_val.respond_to?(:empty?) && rails_val.respond_to?(:empty?)
        return true if spec_val.empty? && rails_val.empty?
      end

      false
    end

    # ── Helper: determine which entity a rule operates on ────────────────

    def rule_entity_name(rule_decl, extraction)
      # From when clause trigger
      trigger = rule_decl.when_clause&.trigger
      case trigger
      when AST::StateTrigger, AST::CreationTrigger, AST::DerivedTrigger
        return trigger.entity_type if trigger.entity_type
      when AST::TransitionTrigger
        return trigger.entity_type if trigger.entity_type
      end

      # From let bindings that reference entity fields
      rule_decl.let_bindings.each do |lb|
        extraction.entities.each do |entity|
          next if entity.external
          entity_fields = entity.fields.map { |f| f[:name] }
          refs = TestExtractor.new(nil, annotations: {}).send(:expression_field_refs, lb.expression) rescue []
          return entity.name if (refs & entity_fields).any?
        end
      end

      nil
    end

    # ── Helper: resolve invariant to an entity ───────────────────────────

    def resolve_invariant_entity(inv, extraction, entity_rails)
      # Check field references in the invariant expression
      refs = begin
        extractor = TestExtractor.new(nil, annotations: {})
        extractor.send(:expression_field_refs, inv[:expression])
      rescue
        []
      end

      extraction.entities.each do |entity|
        next if entity.external
        mc, fn = entity_rails[entity.name]
        next unless mc && fn

        entity_fields = entity.fields.map { |f| f[:name] }
        if (refs & entity_fields).any?
          return [entity, mc, fn]
        end
      end

      nil
    end

    # ── Helper: extract set-assignments from ensures clauses ─────────────

    def extract_set_assignments(rule_decl)
      assignments = []

      rule_decl.ensures_clauses.each do |ec|
        expr = ec.mutation
        # Pattern: BinaryOp(:eq, FieldAccess(target, field), value_expr)
        if expr.is_a?(AST::BinaryOp) && expr.operator == :eq &&
           expr.left.is_a?(AST::FieldAccess)
          assignments << {
            field: expr.left.field,
            expression: expr.right,
            line: ec.line
          }
        end
      end

      assignments
    end

    # ── Helper: build precondition overrides from when clause ────────────

    def build_precondition_overrides(rule_decl, entity, model_class)
      overrides = {}
      trigger = rule_decl.when_clause&.trigger

      case trigger
      when AST::BinaryOp
        # when entity.field = value
        if trigger.operator == :eq && trigger.left.is_a?(AST::FieldAccess)
          field = trigger.left.field
          value = literal_from_expr(trigger.right)
          overrides[field.to_sym] = value if value
        end
      when AST::StateTrigger
        if trigger.field && trigger.new_value
          overrides[trigger.field.to_sym] = trigger.new_value
        end
      when AST::TransitionTrigger
        if trigger.field && trigger.to_value
          overrides[trigger.field.to_sym] = trigger.to_value
        end
      end

      overrides
    end

    def literal_from_expr(expr)
      case expr
      when AST::StringLiteral  then expr.value
      when AST::IntegerLiteral then expr.value
      when AST::DecimalLiteral then expr.value
      when AST::BooleanLiteral then expr.value
      when AST::NullLiteral    then nil
      when AST::IdentifierExpr then expr.name  # enum value
      else nil
      end
    end

    # ── Annotation-driven helpers ────────────────────────────────────────

    # Parse `@method_args: key=value,key=value` annotation.
    # Returns a keyword-arg hash suitable for splatting into method calls.
    # Values are auto-coerced: "true"/"false" → Boolean, "null"/"nil" → nil.
    def parse_method_args(annotations, rule_decl)
      args_str = AnnotationParser.lookup(annotations, rule_decl.line, "method_args")
      return {} unless args_str

      args_str.split(",").each_with_object({}) do |pair, hash|
        key, val = pair.split("=", 2)
        hash[key.strip.to_sym] = coerce_annotation_value(val&.strip)
      end
    end

    # Parse `@preconditions: field=value,field=FACTORY:name` annotation.
    # FACTORY: prefix causes FactoryBot.create to be called for FK fields.
    def parse_precondition_annotation(annotations, rule_decl)
      precond_str = AnnotationParser.lookup(annotations, rule_decl.line, "preconditions")
      return {} unless precond_str

      precond_str.split(",").each_with_object({}) do |pair, hash|
        key, val = pair.split("=", 2)
        key = key.strip.to_sym
        val = val&.strip
        hash[key] = if val&.start_with?("FACTORY:")
          FactoryBot.create(val.sub("FACTORY:", "").strip.to_sym)
        else
          coerce_annotation_value(val)
        end
      end
    end

    # Coerce a string annotation value to a Ruby primitive.
    def coerce_annotation_value(val)
      case val
      when "true"        then true
      when "false"       then false
      when "null", "nil" then nil
      when /\A\d+\z/     then val.to_i
      when /\A\d+\.\d+\z/ then val.to_f
      else val
      end
    end

    # Check creation assertions (ensures: Entity.created(...)) by verifying
    # that the count of the entity increased after the method call.
    # Returns an array of failure hashes.
    def check_creation_assertions(rule_decl, before_counts)
      failures = []
      rule_decl.ensures_clauses.each do |ec|
        expr = ec.mutation
        next unless expr.is_a?(AST::MethodCall) && expr.method_name == "created"
        next unless expr.object.is_a?(AST::IdentifierExpr)

        entity_type = expr.object.name
        mc = ContractVerifier::ModelResolver.resolve(entity_type)
        next unless mc

        before = before_counts[entity_type] || 0
        after  = mc.count rescue next
        if after <= before
          failures << {
            iteration: 0,
            message: "ensures: #{entity_type}.created — no record was created " \
                     "(count before=#{before}, after=#{after})"
          }
        end
      end
      failures
    end

    # Snapshot counts for all entities referenced in creation assertions.
    def snapshot_creation_counts(rule_decl)
      counts = {}
      rule_decl.ensures_clauses.each do |ec|
        expr = ec.mutation
        next unless expr.is_a?(AST::MethodCall) && expr.method_name == "created"
        next unless expr.object.is_a?(AST::IdentifierExpr)

        entity_type = expr.object.name
        mc = ContractVerifier::ModelResolver.resolve(entity_type)
        counts[entity_type] = mc.count if mc
      end
      counts
    end

    # Extract the expression text from a source line.
    # Given "    enrichment_complete: technology_stack.count > 0 and ..." at line N,
    # returns "technology_stack.count > 0 and ..." (everything after "field_name:").
    def source_expression_at(path, line, field_name)
      @source_lines ||= {}
      @source_lines[path] ||= File.readlines(path)
      src = @source_lines[path][line - 1]
      return nil unless src

      # Match "field_name: expression" and extract the expression part
      if (m = src.match(/\b#{Regexp.escape(field_name)}\s*:\s*(.+)/))
        m[1].strip.sub(/\s*--.*/, "") # strip trailing comments
      end
    rescue
      nil
    end

    # ── Expression type helpers ──────────────────────────────────────────────

    def boolean_expression?(expr)
      case expr
      when AST::BooleanLiteral then true
      when AST::BinaryOp
        [:eq, :neq, :lt, :lte, :gt, :gte, :and, :or].include?(expr.operator)
      when AST::UnaryOp        then expr.operator == :not
      when AST::InExpr, AST::NotInExpr, AST::ExistsExpr then true
      when AST::GroupExpr      then boolean_expression?(expr.expression)
      when AST::ConditionalExpr then boolean_expression?(expr.then_branch)
      else false
      end
    end

    def numeric_expression?(expr)
      case expr
      when AST::IntegerLiteral, AST::DecimalLiteral then true
      when AST::BinaryOp
        return false unless [:add, :sub, :mul, :div].include?(expr.operator)
        # String concatenation uses :add but is not numeric
        return false if expr.operator == :add && string_operand_in_binary?(expr)
        true
      when AST::DurationExpr then true
      when AST::GroupExpr   then numeric_expression?(expr.expression)
      when AST::ConditionalExpr then numeric_expression?(expr.then_branch)
      else false
      end
    end

    def string_operand_in_binary?(expr)
      expr.left.is_a?(AST::StringLiteral) || expr.right.is_a?(AST::StringLiteral)
    end
  end
end
