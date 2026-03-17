# frozen_string_literal: true

module Allium
  # Extracts state machine transition information from .allium spec files.
  #
  # Uses two strategies in priority order:
  #
  #   1. **@transition annotations** (preferred) — explicit, reliable declarations
  #      on rule lines:
  #        -- @transition: pending -> processing
  #        rule ProcessInboundEmail { ... }
  #
  #      Wildcard form for "from any state":
  #        -- @transition: * -> error
  #        rule MarkError { ... }
  #
  #   2. **Text-based extraction** (fallback) — regex scanning of `when`/`set`
  #      patterns in the raw file, used when no annotations are present.
  #
  # Output:
  #   StateMachine — an entity name, field name, set of valid states, and
  #                  a set of Transition structs (from_state -> to_state, rule_name).
  #
  module StateMachineExtractor
    Transition = Data.define(:from_state, :to_state, :rule_name, :line)
    StateMachine = Data.define(:entity_name, :field_name, :states, :transitions)

    # Extract all state machines from a .allium file.
    #
    # @param source [String] raw text content of the .allium file
    # @param extraction [TestExtractor::ExtractionResult] parsed extraction
    # @param annotations [Hash] parsed annotations keyed by line number
    # @param ast_module [AST::ModuleDecl, nil] parsed AST (used for annotation lookup)
    # @return [Array<StateMachine>]
    def self.extract(source, extraction, annotations: {}, ast_module: nil)
      # Step 1: Find enum fields on entities that look like status/state fields.
      candidate_fields = find_candidate_fields(extraction)
      return [] if candidate_fields.empty?

      # Step 2: Try annotation-based extraction first, fall back to text-based.
      annotated_transitions = extract_annotated_transitions(ast_module, annotations, candidate_fields) if ast_module
      raw_rules = extract_raw_rules(source)

      # Step 3: For each candidate field, build the transition graph.
      candidate_fields.filter_map do |entity_name, field_name, states|
        transitions = if annotated_transitions && annotated_transitions[[entity_name, field_name]]&.any?
                        annotated_transitions[[entity_name, field_name]]
                      else
                        extract_transitions(raw_rules, entity_name, field_name, states)
                      end

        next if transitions.empty?

        StateMachine.new(
          entity_name: entity_name,
          field_name: field_name,
          states: states,
          transitions: transitions
        )
      end
    end

    # ── Annotation-based extraction ────────────────────────────────────────

    # Extract transitions declared via @transition annotations on rule declarations.
    #
    # @param ast_module [AST::ModuleDecl] parsed AST
    # @param annotations [Hash] line => { key => value }
    # @param candidate_fields [Array] [[entity_name, field_name, states], ...]
    # @return [Hash] { [entity_name, field_name] => [Transition, ...] }
    private_class_method def self.extract_annotated_transitions(ast_module, annotations, candidate_fields)
      result = Hash.new { |h, k| h[k] = [] }
      return result if annotations.empty?

      # Build entity_name => [(field_name, states)] lookup
      field_lookup = {}
      candidate_fields.each do |entity_name, field_name, states|
        field_lookup[entity_name] ||= []
        field_lookup[entity_name] << [field_name, states]
      end

      ast_module.declarations.each do |decl|
        next unless decl.is_a?(AST::RuleDecl)

        transition_value = AnnotationParser.lookup(annotations, decl.line, "transition")
        next unless transition_value

        # Parse "from -> to" or "from->to"
        match = transition_value.match(/\A(\*|\w+)\s*->\s*(\w+)\z/)
        next unless match

        from_str = match[1]
        to_str = match[2]

        # Determine which entity/field this rule's transition applies to.
        # Use @validates annotation or WhenClause to infer the entity,
        # then match the to_state against candidate fields.
        entity_name = infer_transition_entity(decl, annotations, field_lookup, to_str)
        next unless entity_name

        field_matches = field_lookup[entity_name]
        next unless field_matches

        field_matches.each do |field_name, states|
          next unless states.include?(to_str)

          if from_str == "*"
            # Wildcard: from any state
            states.each do |from|
              next if from == to_str
              result[[entity_name, field_name]] << Transition.new(
                from_state: from, to_state: to_str,
                rule_name: decl.name, line: decl.line
              )
            end
          else
            next unless states.include?(from_str)
            result[[entity_name, field_name]] << Transition.new(
              from_state: from_str, to_state: to_str,
              rule_name: decl.name, line: decl.line
            )
          end
        end
      end

      # Deduplicate
      result.transform_values! { |ts| ts.uniq { |t| [t.from_state, t.to_state] } }
      result
    end

    # Infer which entity a transition rule applies to.
    private_class_method def self.infer_transition_entity(decl, annotations, field_lookup, to_state)
      # 1. Check @validates annotation
      validates = AnnotationParser.lookup(annotations, decl.line, "validates")
      return validates if validates && field_lookup.key?(validates)

      # 2. Check WhenClause for entity reference
      if decl.when_clause&.trigger
        trigger = decl.when_clause.trigger
        entity_type = case trigger
                      when AST::StateTrigger then trigger.entity_type
                      when AST::CreationTrigger then trigger.entity_type
                      when AST::DerivedTrigger then trigger.entity_type
                      else nil
                      end
        return entity_type if entity_type && field_lookup.key?(entity_type)
      end

      # 3. Match by target state: find the entity whose enum contains to_state
      field_lookup.each do |entity_name, fields|
        fields.each do |_field_name, states|
          return entity_name if states.include?(to_state)
        end
      end

      nil
    end

    # ── Text-based extraction (fallback) ─────────────────────────────────

    # Find entity fields that are enum-typed and look like status/state fields.
    private_class_method def self.find_candidate_fields(extraction)
      candidates = []

      extraction.entities.each do |entity|
        next if entity.external

        entity.enums.each do |enum|
          # Only consider fields with 3+ values (binary flags aren't state machines)
          next if enum.values.length < 3

          candidates << [entity.name, enum.field_name, enum.values.map(&:to_s)]
        end
      end

      candidates
    end

    # Extract rule blocks from raw text using regex.
    private_class_method def self.extract_raw_rules(source)
      rules = []
      lines = source.lines

      i = 0
      while i < lines.length
        line = lines[i]
        if (m = line.match(/\brule\s+(\w+)\s*\{/))
          rule_name = m[1]
          start_line = i + 1
          brace_depth = 1
          body_lines = []
          i += 1

          while i < lines.length && brace_depth > 0
            body_line = lines[i]
            brace_depth += body_line.count("{") - body_line.count("}")
            body_lines << body_line
            i += 1
          end

          rules << { name: rule_name, body: body_lines.join, start_line: start_line }
        else
          i += 1
        end
      end

      rules
    end

    # For a given entity+field, scan all rules to find transitions.
    private_class_method def self.extract_transitions(raw_rules, entity_name, field_name, valid_states)
      transitions = []

      raw_rules.each do |rule|
        body = rule[:body]

        from_states = body.scan(/\bwhen\b.*?\.#{Regexp.escape(field_name)}\s*=\s*(\w+)/).flatten
        to_states = body.scan(/\bset\b.*?\.#{Regexp.escape(field_name)}\s*=\s*(\w+)/).flatten

        from_states += body.scan(/#{Regexp.escape(field_name)}\s*=\s*(\w+)/).flatten
                           .select { |s| valid_states.include?(s) }
                           .reject { |s| to_states.include?(s) }

        from_states = from_states.uniq.select { |s| valid_states.include?(s) }
        to_states = to_states.uniq.select { |s| valid_states.include?(s) }

        next if to_states.empty?

        if from_states.empty?
          to_states.each do |to|
            valid_states.each do |from|
              next if from == to
              transitions << Transition.new(
                from_state: from, to_state: to,
                rule_name: rule[:name], line: rule[:start_line]
              )
            end
          end
        else
          from_states.each do |from|
            to_states.each do |to|
              next if from == to
              transitions << Transition.new(
                from_state: from, to_state: to,
                rule_name: rule[:name], line: rule[:start_line]
              )
            end
          end
        end
      end

      transitions.uniq { |t| [t.from_state, t.to_state] }
    end
  end
end
