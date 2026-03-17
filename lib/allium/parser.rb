# frozen_string_literal: true

require_relative "token"
require_relative "ast"

module Allium
  class ParseError < StandardError; end

  # Recursive-descent parser for the Allium specification language.
  #
  # Parses a token stream into an AST. Focuses on the constructs needed
  # for property test generation: entities (fields, derived values, enums),
  # config blocks, value types, and the expression language.
  #
  # Uses error recovery: when a parse error occurs inside a declaration,
  # the parser attempts to skip to the next top-level declaration rather
  # than aborting the entire file.
  class Parser
    # Keywords that can appear as field names inside entity/value bodies
    FIELD_NAME_KEYWORDS = %i[
      value default when requires ensures for in with not and or
      if else as exists null true false now becomes transitions_to
      external entity rule config surface actor context deferred
      use enum variant contract given annotation
    ].freeze

    def initialize(tokens, filename: "<input>")
      @tokens = tokens.reject { |t| t.type == TokenType::COMMENT }
      @pos = 0
      @filename = filename
      @errors = []
    end

    attr_reader :errors

    def parse
      declarations = []
      skip_newlines_and_separators

      until current_type == TokenType::EOF
        begin
          decl = parse_declaration
          declarations << decl if decl
        rescue ParseError => e
          @errors << e.message
          recover_to_next_declaration
        end
        skip_newlines_and_separators
      end

      AST::Module.new(filename: @filename, declarations: declarations)
    end

    private

    # ──────────────────────────────────────────────
    # Token navigation
    # ──────────────────────────────────────────────

    def current
      @tokens[@pos] || Token.new(type: TokenType::EOF, value: nil, line: -1, column: -1)
    end

    def current_type
      current.type
    end

    def current_value
      current.value
    end

    def current_line
      current.line
    end

    def peek(offset = 1)
      @tokens[@pos + offset] || Token.new(type: TokenType::EOF, value: nil, line: -1, column: -1)
    end

    def advance
      token = current
      @pos += 1
      token
    end

    def expect(type)
      if current_type == type
        advance
      else
        raise ParseError,
              "Expected #{type}, got #{current_type}(#{current_value.inspect}) at #{current_line} in #{@filename}"
      end
    end

    def match?(type)
      current_type == type
    end

    def match_value?(value)
      current_value == value
    end

    def consume_if(type)
      advance if match?(type)
    end

    def skip_newlines
      advance while match?(TokenType::NEWLINE)
    end

    def skip_newlines_and_separators
      advance while match?(TokenType::NEWLINE) || match?(TokenType::SECTION_SEPARATOR)
    end

    # Skip forward to the next top-level declaration for error recovery
    def recover_to_next_declaration
      depth = 0
      loop do
        break if current_type == TokenType::EOF

        if current_type == TokenType::LBRACE
          depth += 1
        elsif current_type == TokenType::RBRACE
          depth -= 1
          if depth <= 0
            advance
            break
          end
        end

        # If at depth 0 and we see a top-level keyword, stop
        if depth <= 0 && top_level_keyword?
          break
        end

        advance
      end
    end

    def top_level_keyword?
      %i[entity external value variant rule config surface actor context
         deferred open_question use default enum contract given].include?(current_type) ||
        (current_type == TokenType::IDENTIFIER && peek.type == TokenType::SLASH)
    end

    # Consume any token as an identifier (handles keywords used as field names)
    def consume_identifier
      if current_type == TokenType::IDENTIFIER
        advance
      elsif keyword_token?
        # Keywords used as field names (e.g., "value: String" inside a value type)
        token = current
        advance
        Token.new(type: TokenType::IDENTIFIER, value: token.value.to_s, line: token.line, column: token.column)
      else
        raise ParseError,
              "Expected identifier, got #{current_type}(#{current_value.inspect}) at #{current_line} in #{@filename}"
      end
    end

    def keyword_token?
      FIELD_NAME_KEYWORDS.include?(current_type)
    end

    # Keywords that indicate structure (clauses, blocks) and should NOT be
    # consumed as identifiers inside expressions
    def structural_keyword?
      %i[else when requires ensures for let entity external value variant
         rule config surface actor context deferred use default enum
         contract given annotation].include?(current_type)
    end

    # ──────────────────────────────────────────────
    # Top-level declaration dispatch
    # ──────────────────────────────────────────────

    def parse_declaration
      skip_newlines_and_separators
      return nil if match?(TokenType::EOF)

      case current_type
      when TokenType::ENTITY
        parse_entity_decl
      when TokenType::EXTERNAL
        parse_external_entity_decl
      when TokenType::VALUE
        parse_value_decl
      when TokenType::VARIANT
        parse_variant_decl
      when TokenType::RULE
        parse_rule_decl
      when TokenType::CONFIG
        parse_config_decl
      when TokenType::SURFACE
        parse_surface_decl
      when TokenType::ACTOR
        parse_actor_decl
      when TokenType::CONTEXT
        parse_context_decl
      when TokenType::ENUM
        parse_enum_decl
      when TokenType::DEFERRED
        parse_deferred_decl
      when TokenType::OPEN_QUESTION
        parse_open_question_decl
      when TokenType::USE
        parse_use_decl
      when TokenType::DEFAULT
        parse_default_decl
      when TokenType::CONTRACT
        parse_contract_decl
      when TokenType::GIVEN
        parse_given_decl
      when TokenType::ANNOTATION
        # Top-level annotation (e.g., @guidance before a rule) — skip the annotation line
        skip_to_eol
        nil
      when TokenType::IDENTIFIER
        if peek.type == TokenType::SLASH
          parse_external_config_decl
        else
          skip_unknown_line
          nil
        end
      else
        skip_unknown_line
        nil
      end
    end

    # ──────────────────────────────────────────────
    # Entity declaration
    # ──────────────────────────────────────────────

    def parse_entity_decl
      line = current_line
      expect(TokenType::ENTITY)
      name = consume_identifier.value

      # Handle inline entity: entity Name { field: Type; field: Type }
      expect(TokenType::LBRACE)
      skip_newlines

      fields = []
      derived_values = []
      relationships = []
      projections = []

      until match?(TokenType::RBRACE) || match?(TokenType::EOF)
        begin
          parse_entity_member(fields, derived_values, relationships, projections)
        rescue ParseError => e
          @errors << e.message
          skip_to_eol_or_rbrace
        end
        skip_newlines
      end

      expect(TokenType::RBRACE)
      AST::EntityDecl.new(
        name: name, external: false, fields: fields,
        derived_values: derived_values, relationships: relationships,
        projections: projections, line: line
      )
    end

    def parse_external_entity_decl
      line = current_line
      expect(TokenType::EXTERNAL)
      expect(TokenType::ENTITY)
      name = consume_identifier.value
      expect(TokenType::LBRACE)
      skip_newlines

      fields = []
      derived_values = []
      relationships = []
      projections = []

      until match?(TokenType::RBRACE) || match?(TokenType::EOF)
        begin
          parse_entity_member(fields, derived_values, relationships, projections)
        rescue ParseError => e
          @errors << e.message
          skip_to_eol_or_rbrace
        end
        skip_newlines
      end

      expect(TokenType::RBRACE)
      AST::EntityDecl.new(
        name: name, external: true, fields: fields,
        derived_values: derived_values, relationships: relationships,
        projections: projections, line: line
      )
    end

    def parse_entity_member(fields, derived_values, relationships, projections)
      skip_newlines
      return if match?(TokenType::RBRACE) || match?(TokenType::EOF)

      # Skip comment-like lines starting with --
      if match?(TokenType::MINUS) && peek.type == TokenType::MINUS
        skip_to_eol
        return
      end

      line = current_line

      # Handle "derived name: Type? = { expr }" pattern
      if match_value?("derived")
        advance
        name = consume_identifier.value
        expect(TokenType::COLON)
        # Type annotation before = { expr }
        _type = parse_type_expression if looks_like_type_expression?
        if match?(TokenType::EQUALS)
          advance
          skip_newlines
          expr = parse_expression_to_eol
          skip_to_eol
          derived_values << AST::DerivedValue.new(name: name, expression: expr, line: line)
        else
          skip_to_eol
        end
        return
      end

      name_token = consume_identifier
      name = name_token.value

      # Handle "name constraint" pattern (e.g., "unique_per_assistant")
      # — this is a constraint annotation, not a field
      unless match?(TokenType::COLON)
        skip_to_eol
        return
      end

      expect(TokenType::COLON)

      # Now distinguish between field, relationship, projection, derived value
      if looks_like_type_expression?
        type_expr = parse_type_expression

        if match?(TokenType::FOR)
          # Relationship: name: EntityType for this entity_name
          advance
          if match?(TokenType::IDENTIFIER) && current_value == "this"
            advance
            foreign_key = consume_identifier.value
          else
            foreign_key = consume_identifier.value
          end
          skip_to_eol
          relationships << AST::RelationshipDecl.new(name: name, target_entity: type_expr, foreign_key: foreign_key, line: line)
        elsif match?(TokenType::EQUALS)
          # Default value after type: field: Type = default_value
          advance
          skip_newlines
          _default = parse_expression_to_eol
          skip_to_eol
          optional = type_expr.is_a?(AST::OptionalType)
          fields << AST::FieldDecl.new(name: name, type_expr: type_expr, optional: optional, line: line)
        else
          skip_to_eol
          optional = type_expr.is_a?(AST::OptionalType)
          fields << AST::FieldDecl.new(name: name, type_expr: type_expr, optional: optional, line: line)
        end
      else
        # Derived value — parse expression
        expr = parse_expression_to_eol
        skip_to_eol
        derived_values << AST::DerivedValue.new(name: name, expression: expr, line: line)
      end
    end

    # Heuristic: does the next token look like it starts a type expression?
    def looks_like_type_expression?
      return false unless match?(TokenType::IDENTIFIER) || match?(TokenType::LPAREN) || match?(TokenType::NULL)

      # Null in type position: treat as type "null"
      return false if match?(TokenType::NULL)

      # Parenthesized union: (a | b | c)?
      return true if match?(TokenType::LPAREN)

      first_char = current_value.to_s[0]
      return true if first_char && first_char == first_char.upcase && first_char =~ /[A-Z]/

      # Lowercase identifier followed by pipe → inline enum
      if current_value.to_s[0] =~ /[a-z]/
        i = @pos + 1
        i += 1 while i < @tokens.length && @tokens[i].type == TokenType::NEWLINE
        return true if i < @tokens.length && @tokens[i].type == TokenType::PIPE
        return true if i < @tokens.length && @tokens[i].type == TokenType::FOR
      end

      false
    end

    # ──────────────────────────────────────────────
    # Value type declaration
    # ──────────────────────────────────────────────

    def parse_value_decl
      line = current_line
      expect(TokenType::VALUE)
      name = consume_identifier.value
      expect(TokenType::LBRACE)
      skip_newlines

      fields = []
      derived_values = []

      until match?(TokenType::RBRACE) || match?(TokenType::EOF)
        skip_newlines
        break if match?(TokenType::RBRACE) || match?(TokenType::EOF)

        if match?(TokenType::MINUS) && peek.type == TokenType::MINUS
          skip_to_eol
          next
        end

        begin
          member_line = current_line
          name_tok = consume_identifier
          expect(TokenType::COLON)

          if looks_like_type_expression?
            type_expr = parse_type_expression
            optional = type_expr.is_a?(AST::OptionalType)
            skip_to_eol
            fields << AST::FieldDecl.new(name: name_tok.value, type_expr: type_expr, optional: optional, line: member_line)
          else
            expr = parse_expression_to_eol
            skip_to_eol
            derived_values << AST::DerivedValue.new(name: name_tok.value, expression: expr, line: member_line)
          end
        rescue ParseError => e
          @errors << e.message
          skip_to_eol_or_rbrace
        end
        skip_newlines
      end

      expect(TokenType::RBRACE)
      AST::ValueDecl.new(name: name, fields: fields, derived_values: derived_values, line: line)
    end

    # ──────────────────────────────────────────────
    # Variant declaration
    # ──────────────────────────────────────────────

    def parse_variant_decl
      line = current_line
      expect(TokenType::VARIANT)
      name = consume_identifier.value
      expect(TokenType::COLON)
      base = consume_identifier.value
      expect(TokenType::LBRACE)
      skip_newlines

      fields = []
      derived_values = []

      until match?(TokenType::RBRACE) || match?(TokenType::EOF)
        skip_newlines
        break if match?(TokenType::RBRACE)

        if match?(TokenType::MINUS) && peek.type == TokenType::MINUS
          skip_to_eol
          next
        end

        begin
          member_line = current_line
          name_tok = consume_identifier
          expect(TokenType::COLON)

          if looks_like_type_expression?
            type_expr = parse_type_expression
            optional = type_expr.is_a?(AST::OptionalType)
            skip_to_eol
            fields << AST::FieldDecl.new(name: name_tok.value, type_expr: type_expr, optional: optional, line: member_line)
          else
            expr = parse_expression_to_eol
            skip_to_eol
            derived_values << AST::DerivedValue.new(name: name_tok.value, expression: expr, line: member_line)
          end
        rescue ParseError => e
          @errors << e.message
          skip_to_eol_or_rbrace
        end
        skip_newlines
      end

      expect(TokenType::RBRACE)
      AST::VariantDecl.new(name: name, base_entity: base, fields: fields, derived_values: derived_values, line: line)
    end

    # ──────────────────────────────────────────────
    # Config declaration
    # ──────────────────────────────────────────────

    def parse_config_decl
      line = current_line
      expect(TokenType::CONFIG)
      expect(TokenType::LBRACE)
      skip_newlines

      entries = []

      until match?(TokenType::RBRACE) || match?(TokenType::EOF)
        skip_newlines
        break if match?(TokenType::RBRACE)

        if match?(TokenType::MINUS) && peek.type == TokenType::MINUS
          skip_to_eol
          next
        end

        begin
          entry_line = current_line
          name = consume_identifier.value
          expect(TokenType::COLON)

          # Config entry type — could be a simple type or a complex one like Map<String, Decimal>
          # or it could be an untyped entry with just a value
          type_expr = if looks_like_type_expression?
                        parse_type_expression
                      else
                        AST::SimpleType.new(name: "Any")
                      end

          default_value = nil
          if match?(TokenType::EQUALS)
            advance
            skip_newlines
            default_value = parse_config_value
          end

          skip_to_eol
          entries << AST::ConfigEntry.new(name: name, type_expr: type_expr, default_value: default_value, line: entry_line)
        rescue ParseError => e
          @errors << e.message
          skip_to_eol_or_rbrace
        end
        skip_newlines
      end

      expect(TokenType::RBRACE)
      AST::ConfigDecl.new(entries: entries, line: line)
    end

    def parse_config_value
      if match?(TokenType::LBRACKET)
        parse_list_literal
      elsif match?(TokenType::LBRACE)
        parse_map_or_block_literal
      else
        parse_expression
      end
    end

    # ──────────────────────────────────────────────
    # Rule declaration (with error recovery)
    # ──────────────────────────────────────────────

    def parse_rule_decl
      line = current_line
      expect(TokenType::RULE)
      name = consume_identifier.value

      # Some rules use prose-style "when" without braces
      unless match?(TokenType::LBRACE)
        skip_to_next_declaration
        return AST::RuleDecl.new(
          name: name, when_clause: nil, let_bindings: [],
          requires_clauses: [], ensures_clauses: [], for_clause: nil, guidance: nil, line: line
        )
      end

      expect(TokenType::LBRACE)
      skip_newlines

      when_clause = nil
      let_bindings = []
      requires_clauses = []
      ensures_clauses = []
      for_clause = nil
      guidance = nil

      until match?(TokenType::RBRACE) || match?(TokenType::EOF)
        skip_newlines
        break if match?(TokenType::RBRACE)

        if match?(TokenType::MINUS) && peek.type == TokenType::MINUS
          skip_to_eol
          next
        end

        begin
          case current_type
          when TokenType::ANNOTATION
            ann_value = current_value
            advance
            if ann_value == "@guidance"
              # Collect prose lines until we hit a clause keyword or closing brace
              prose_parts = []
              skip_newlines
              until match?(TokenType::RBRACE) || match?(TokenType::EOF)
                break if clause_keyword?
                break if match?(TokenType::ANNOTATION)
                break if match?(TokenType::MINUS) && peek.type == TokenType::MINUS
                # Collect identifiers/values on this line as prose
                line_parts = []
                until match?(TokenType::NEWLINE) || match?(TokenType::EOF) || match?(TokenType::RBRACE)
                  line_parts << current_value.to_s
                  advance
                end
                prose_parts << line_parts.join(" ") unless line_parts.empty?
                skip_newlines
              end
              guidance = prose_parts.join(" ")
            else
              skip_to_eol
            end
          when TokenType::WHEN
            advance
            expect(TokenType::COLON) if match?(TokenType::COLON)
            trigger_expr = parse_trigger_expression
            when_clause = AST::WhenClause.new(trigger: trigger_expr, line: current_line)
          when TokenType::LET
            advance
            binding_name = if match?(TokenType::UNDERSCORE)
                            advance
                            "_"
                          else
                            consume_identifier.value
                          end
            expect(TokenType::EQUALS)
            expr = parse_expression_to_eol
            let_bindings << AST::LetBinding.new(name: binding_name, expression: expr, line: current_line)
          when TokenType::REQUIRES
            advance
            expect(TokenType::COLON) if match?(TokenType::COLON)
            cond = parse_expression_to_eol
            requires_clauses << AST::RequiresClause.new(condition: cond, line: current_line)
          when TokenType::ENSURES
            advance
            expect(TokenType::COLON) if match?(TokenType::COLON)
            mutation = parse_ensures_body
            ensures_clauses << AST::EnsuresClause.new(mutation: mutation, line: current_line)
          when TokenType::FOR
            advance
            var = consume_identifier.value
            expect(TokenType::IN)
            collection = parse_expression
            filter = nil
            if match?(TokenType::WITH)
              advance
              filter = parse_expression
            end
            consume_if(TokenType::COLON)
            skip_newlines

            body_clauses = parse_for_body
            for_clause = AST::ForClause.new(variable: var, collection: collection, filter: filter, body: body_clauses, line: current_line)
          else
            skip_to_eol
          end
        rescue ParseError => e
          @errors << e.message
          skip_to_eol_or_rbrace
        end

        skip_newlines
      end

      expect(TokenType::RBRACE)
      AST::RuleDecl.new(
        name: name, when_clause: when_clause,
        let_bindings: let_bindings, requires_clauses: requires_clauses,
        ensures_clauses: ensures_clauses, for_clause: for_clause, guidance: guidance, line: line
      )
    end

    # Parse a trigger expression in a when: clause.
    # Detects transitions_to: "var: EntityType.field transitions_to value"
    # Falls back to parse_expression_to_eol for all other forms.
    def parse_trigger_expression
      # Look ahead to detect "var: EntityType.field transitions_to value"
      # Pattern: IDENTIFIER COLON IDENTIFIER DOT IDENTIFIER TRANSITIONS_TO ...
      saved = @pos

      if match?(TokenType::IDENTIFIER)
        var_name = current_value
        advance

        if match?(TokenType::COLON)
          advance

          if match?(TokenType::IDENTIFIER)
            entity_type = current_value
            advance

            if match?(TokenType::DOT)
              advance

              if match?(TokenType::IDENTIFIER)
                field_name = current_value
                advance

                if match?(TokenType::TRANSITIONS_TO)
                  advance
                  to_value = consume_identifier.value rescue nil
                  skip_to_eol
                  return AST::TransitionTrigger.new(
                    variable: var_name,
                    entity_type: entity_type,
                    field: field_name,
                    to_value: to_value
                  )
                end
              end
            end
          end
        end
      end

      # Rewind and parse as normal expression
      @pos = saved
      parse_expression_to_eol
    end

    def parse_ensures_body
      # Ensures can contain complex multi-line blocks (if/else, entity creation).
      # For test extraction purposes, we just need the first expression.
      # Skip the rest of the ensures block.
      expr = parse_expression_to_eol
      skip_newlines

      # Skip indented continuation lines until we hit a clause keyword or closing brace
      skip_ensures_continuation

      expr
    end

    def skip_ensures_continuation
      while !match?(TokenType::RBRACE) && !match?(TokenType::EOF)
        break if clause_keyword?
        break if match?(TokenType::MINUS) && peek.type == TokenType::MINUS
        skip_to_eol
        skip_newlines
      end
    end

    def clause_keyword?
      %i[when requires ensures let for].include?(current_type)
    end

    def parse_for_body
      clauses = []
      until match?(TokenType::RBRACE) || match?(TokenType::EOF)
        skip_newlines
        break if match?(TokenType::RBRACE)

        if match?(TokenType::MINUS) && peek.type == TokenType::MINUS
          skip_to_eol
          next
        end

        # Stop if we hit a top-level clause keyword (not inside our for body)
        break if match?(TokenType::WHEN) || match?(TokenType::FOR)

        begin
          case current_type
          when TokenType::LET
            advance
            bn = consume_identifier.value
            expect(TokenType::EQUALS)
            bexpr = parse_expression_to_eol
            clauses << AST::LetBinding.new(name: bn, expression: bexpr, line: current_line)
          when TokenType::REQUIRES
            advance
            consume_if(TokenType::COLON)
            bc = parse_expression_to_eol
            clauses << AST::RequiresClause.new(condition: bc, line: current_line)
          when TokenType::ENSURES
            advance
            consume_if(TokenType::COLON)
            bm = parse_expression_to_eol
            clauses << AST::EnsuresClause.new(mutation: bm, line: current_line)
          else
            skip_to_eol
          end
        rescue ParseError => e
          @errors << e.message
          skip_to_eol
        end
        skip_newlines
      end
      clauses
    end

    # ──────────────────────────────────────────────
    # Context declaration
    # ──────────────────────────────────────────────

    def parse_context_decl
      line = current_line
      expect(TokenType::CONTEXT)
      expect(TokenType::LBRACE)
      skip_newlines

      entries = []
      until match?(TokenType::RBRACE) || match?(TokenType::EOF)
        skip_newlines
        break if match?(TokenType::RBRACE)

        if match?(TokenType::MINUS) && peek.type == TokenType::MINUS
          skip_to_eol
          next
        end

        begin
          name = consume_identifier.value
          expect(TokenType::COLON)
          type_name = consume_identifier.value
          skip_to_eol
          entries << { name: name, type: type_name }
        rescue ParseError => e
          @errors << e.message
          skip_to_eol
        end
        skip_newlines
      end

      expect(TokenType::RBRACE)
      AST::ContextDecl.new(entries: entries, line: line)
    end

    # ──────────────────────────────────────────────
    # Enum declaration
    # ──────────────────────────────────────────────

    def parse_enum_decl
      line = current_line
      expect(TokenType::ENUM)
      name = consume_identifier.value
      expect(TokenType::LBRACE)

      values = []
      skip_newlines
      until match?(TokenType::RBRACE) || match?(TokenType::EOF)
        values << consume_identifier.value
        consume_if(TokenType::PIPE)
        skip_newlines
      end

      expect(TokenType::RBRACE)
      AST::EnumDecl.new(name: name, values: values, line: line)
    end

    # ──────────────────────────────────────────────
    # Simple/skip declarations
    # ──────────────────────────────────────────────

    def parse_deferred_decl
      line = current_line
      expect(TokenType::DEFERRED)
      parts = [consume_identifier.value]
      while match?(TokenType::DOT)
        advance
        parts << consume_identifier.value
      end
      skip_to_eol
      AST::DeferredDecl.new(path: parts.join("."), line: line)
    end

    def parse_open_question_decl
      line = current_line
      expect(TokenType::OPEN_QUESTION)
      text = expect(TokenType::STRING).value
      skip_to_eol
      AST::OpenQuestionDecl.new(text: text, line: line)
    end

    def parse_use_decl
      line = current_line
      expect(TokenType::USE)
      path = expect(TokenType::STRING).value
      expect(TokenType::AS)
      alias_name = consume_identifier.value
      skip_to_eol
      AST::UseDecl.new(path: path, alias_name: alias_name, line: line)
    end

    def parse_default_decl
      line = current_line
      expect(TokenType::DEFAULT)
      entity_type = consume_identifier.value

      name = nil
      if match?(TokenType::IDENTIFIER)
        name = advance.value
      end

      expect(TokenType::EQUALS)
      skip_brace_block
      AST::DefaultDecl.new(entity_type: entity_type, name: name, fields: {}, line: line)
    end

    def parse_surface_decl
      line = current_line
      expect(TokenType::SURFACE)
      name = consume_identifier.value

      unless match?(TokenType::LBRACE)
        skip_to_next_declaration
        return AST::SurfaceDecl.new(name: name, guarantees: [], body: nil, line: line)
      end

      expect(TokenType::LBRACE)
      skip_newlines

      guarantees = []

      until match?(TokenType::RBRACE) || match?(TokenType::EOF)
        skip_newlines
        break if match?(TokenType::RBRACE) || match?(TokenType::EOF)

        if match?(TokenType::ANNOTATION) && current_value == "@guarantee"
          ann_line = current_line
          advance # consume @guarantee

          # Next token should be the guarantee name
          guar_name = if match?(TokenType::IDENTIFIER)
                        consume_identifier.value
                      else
                        "unnamed"
                      end

          skip_newlines

          # Collect the following indented prose lines
          prose_parts = []
          until match?(TokenType::RBRACE) || match?(TokenType::EOF)
            break if match?(TokenType::ANNOTATION)
            break if top_level_keyword?
            break if match?(TokenType::MINUS) && peek.type == TokenType::MINUS
            line_parts = []
            until match?(TokenType::NEWLINE) || match?(TokenType::EOF) || match?(TokenType::RBRACE)
              line_parts << current_value.to_s
              advance
            end
            prose_parts << line_parts.join(" ") unless line_parts.empty?
            skip_newlines
          end

          guarantees << AST::SurfaceGuarantee.new(
            name: guar_name,
            text: prose_parts.join(" "),
            line: ann_line
          )
        else
          skip_to_eol
        end

        skip_newlines
      end

      expect(TokenType::RBRACE) if match?(TokenType::RBRACE)
      AST::SurfaceDecl.new(name: name, guarantees: guarantees, body: nil, line: line)
    end

    def parse_actor_decl
      line = current_line
      expect(TokenType::ACTOR)
      name = consume_identifier.value
      skip_brace_block
      AST::ActorDecl.new(name: name, body: nil, line: line)
    end

    # ──────────────────────────────────────────────
    # Contract declaration
    # ──────────────────────────────────────────────

    def parse_contract_decl
      line = current_line
      expect(TokenType::CONTRACT)
      name = consume_identifier.value

      unless match?(TokenType::LBRACE)
        skip_to_next_declaration
        return AST::ContractDecl.new(name: name, methods: [], line: line)
      end

      expect(TokenType::LBRACE)
      skip_newlines

      methods = []

      until match?(TokenType::RBRACE) || match?(TokenType::EOF)
        skip_newlines
        break if match?(TokenType::RBRACE) || match?(TokenType::EOF)

        # Skip annotation lines (@invariant, @guidance, etc.)
        if match?(TokenType::ANNOTATION)
          skip_to_eol
          next
        end

        # Skip comment lines
        if match?(TokenType::MINUS) && peek.type == TokenType::MINUS
          skip_to_eol
          next
        end

        begin
          method_line = current_line
          method_name = consume_identifier.value
          expect(TokenType::COLON)

          # Parse params: (param: Type, ...)
          params = []
          if match?(TokenType::LPAREN)
            advance
            until match?(TokenType::RPAREN) || match?(TokenType::EOF)
              skip_newlines
              break if match?(TokenType::RPAREN)
              param_name = consume_identifier.value
              if match?(TokenType::COLON)
                advance
                param_type = consume_identifier.value rescue nil
              end
              params << { name: param_name, type: param_type }
              consume_if(TokenType::COMMA)
              skip_newlines
            end
            expect(TokenType::RPAREN) if match?(TokenType::RPAREN)
          end

          # Parse return type: -> ReturnType
          return_type = nil
          if match?(TokenType::ARROW)
            advance
            return_type = consume_identifier.value rescue nil
          end

          skip_to_eol
          methods << AST::ContractMethodDecl.new(
            name: method_name, params: params,
            return_type: return_type, line: method_line
          )
        rescue ParseError => e
          @errors << e.message
          skip_to_eol_or_rbrace
        end

        skip_newlines
      end

      expect(TokenType::RBRACE) if match?(TokenType::RBRACE)
      AST::ContractDecl.new(name: name, methods: methods, line: line)
    end

    # ──────────────────────────────────────────────
    # Given declaration
    # ──────────────────────────────────────────────

    def parse_given_decl
      line = current_line
      expect(TokenType::GIVEN)

      unless match?(TokenType::LBRACE)
        skip_to_next_declaration
        return AST::GivenDecl.new(bindings: [], line: line)
      end

      expect(TokenType::LBRACE)
      skip_newlines

      bindings = []

      until match?(TokenType::RBRACE) || match?(TokenType::EOF)
        skip_newlines
        break if match?(TokenType::RBRACE) || match?(TokenType::EOF)

        if match?(TokenType::MINUS) && peek.type == TokenType::MINUS
          skip_to_eol
          next
        end

        begin
          binding_line = current_line
          binding_name = consume_identifier.value
          expect(TokenType::COLON)
          entity_type = consume_identifier.value

          # Parse optional field block: { field: value, ... }
          fields = {}
          if match?(TokenType::LBRACE)
            advance
            skip_newlines
            until match?(TokenType::RBRACE) || match?(TokenType::EOF)
              skip_newlines
              break if match?(TokenType::RBRACE)
              begin
                fname = consume_identifier.value
                expect(TokenType::COLON)
                fval = parse_expression
                fields[fname] = fval
                consume_if(TokenType::COMMA)
              rescue ParseError => e
                @errors << e.message
                skip_to_eol
              end
              skip_newlines
            end
            expect(TokenType::RBRACE) if match?(TokenType::RBRACE)
          end

          skip_to_eol
          bindings << AST::GivenBinding.new(
            name: binding_name, entity_type: entity_type,
            fields: fields, line: binding_line
          )
        rescue ParseError => e
          @errors << e.message
          skip_to_eol_or_rbrace
        end

        skip_newlines
      end

      expect(TokenType::RBRACE) if match?(TokenType::RBRACE)
      AST::GivenDecl.new(bindings: bindings, line: line)
    end

    def parse_external_config_decl
      line = current_line
      mod = consume_identifier.value
      expect(TokenType::SLASH)
      consume_identifier # "config"
      expect(TokenType::LBRACE)
      skip_newlines

      entries = []
      until match?(TokenType::RBRACE) || match?(TokenType::EOF)
        skip_newlines
        break if match?(TokenType::RBRACE)

        if match?(TokenType::MINUS) && peek.type == TokenType::MINUS
          skip_to_eol
          next
        end

        begin
          name = consume_identifier.value
          expect(TokenType::COLON)
          value = parse_expression
          skip_to_eol
          entries << { name: name, value: value }
        rescue ParseError => e
          @errors << e.message
          skip_to_eol
        end
        skip_newlines
      end

      expect(TokenType::RBRACE)
      AST::ExternalConfigDecl.new(module_alias: mod, entries: entries, line: line)
    end

    # ──────────────────────────────────────────────
    # Type expression parser
    # ──────────────────────────────────────────────

    def parse_type_expression
      type = parse_base_type

      # Check for optional: T?
      if match?(TokenType::QUESTION)
        advance
        type = AST::OptionalType.new(inner: type)
      end

      type
    end

    def parse_base_type
      # Parenthesized union: (a | b | c)
      if match?(TokenType::LPAREN)
        advance
        members = [consume_identifier.value]
        while match?(TokenType::PIPE)
          advance
          skip_newlines
          members << consume_identifier.value
        end
        expect(TokenType::RPAREN)
        return AST::UnionType.new(members: members)
      end

      unless match?(TokenType::IDENTIFIER) || keyword_token?
        raise ParseError, "Expected type expression at #{current_line} in #{@filename}, got #{current_type}"
      end

      name = consume_identifier.value

      # Check for generic: Set<T>, List<T>, Map<K,V>
      if %w[Set List Map].include?(name)
        if match?(TokenType::LESS_THAN)
          advance
          params = [parse_type_expression]
          while match?(TokenType::COMMA)
            advance
            skip_newlines
            params << parse_type_expression
          end
          expect(TokenType::GREATER_THAN)
          return AST::CollectionType.new(collection_kind: name, type_params: params)
        else
          return AST::SimpleType.new(name: name)
        end
      end

      # Check for module-qualified: alias/Type
      if match?(TokenType::SLASH)
        advance
        qualified_name = consume_identifier.value
        return AST::QualifiedType.new(module_alias: name, name: qualified_name)
      end

      # Check for inline enum: val1 | val2 | val3
      if match?(TokenType::PIPE)
        members = [name]
        while match?(TokenType::PIPE)
          advance
          skip_newlines
          members << consume_identifier.value
        end
        return AST::UnionType.new(members: members)
      end

      AST::SimpleType.new(name: name)
    end

    # ──────────────────────────────────────────────
    # Expression parser (precedence climbing)
    # ──────────────────────────────────────────────

    def parse_expression
      parse_or_expr
    end

    def parse_expression_to_eol
      expr = parse_expression
      # Continue parsing on next lines if the expression continues (indented continuation)
      while match?(TokenType::NEWLINE)
        saved = @pos
        advance
        skip_newlines
        if continuation_token?
          expr = continue_expression(expr)
        else
          @pos = saved
          break
        end
      end
      expr
    end

    def continuation_token?
      match?(TokenType::AND) || match?(TokenType::OR) ||
        match?(TokenType::PLUS) || match?(TokenType::MINUS) ||
        match?(TokenType::STAR) || match?(TokenType::SLASH) ||
        match?(TokenType::DOT)
    end

    def continue_expression(left)
      case current_type
      when TokenType::AND
        advance
        right = parse_comparison
        AST::BinaryOp.new(left: left, operator: :and, right: right)
      when TokenType::OR
        advance
        right = parse_and_expr
        AST::BinaryOp.new(left: left, operator: :or, right: right)
      when TokenType::DOT
        advance
        field = consume_identifier.value
        AST::FieldAccess.new(object: left, field: field)
      else
        op = binary_operator
        advance
        right = parse_unary
        AST::BinaryOp.new(left: left, operator: op, right: right)
      end
    end

    def parse_or_expr
      left = parse_and_expr
      while match?(TokenType::OR)
        advance
        skip_newlines
        right = parse_and_expr
        left = AST::BinaryOp.new(left: left, operator: :or, right: right)
      end
      left
    end

    def parse_and_expr
      left = parse_comparison
      while match?(TokenType::AND)
        advance
        skip_newlines
        right = parse_comparison
        left = AST::BinaryOp.new(left: left, operator: :and, right: right)
      end
      left
    end

    def parse_comparison
      left = parse_addition

      case current_type
      when TokenType::EQUALS
        advance
        right = parse_addition
        AST::BinaryOp.new(left: left, operator: :eq, right: right)
      when TokenType::NOT_EQUALS
        advance
        right = parse_addition
        AST::BinaryOp.new(left: left, operator: :neq, right: right)
      when TokenType::LESS_THAN
        advance
        right = parse_addition
        AST::BinaryOp.new(left: left, operator: :lt, right: right)
      when TokenType::LESS_EQUAL
        advance
        right = parse_addition
        AST::BinaryOp.new(left: left, operator: :lte, right: right)
      when TokenType::GREATER_THAN
        advance
        right = parse_addition
        AST::BinaryOp.new(left: left, operator: :gt, right: right)
      when TokenType::GREATER_EQUAL
        advance
        right = parse_addition
        AST::BinaryOp.new(left: left, operator: :gte, right: right)
      when TokenType::IN
        advance
        collection = parse_primary
        AST::InExpr.new(value: left, collection: collection)
      when TokenType::NOT
        if peek.type == TokenType::IN
          advance # not
          advance # in
          collection = parse_primary
          AST::NotInExpr.new(value: left, collection: collection)
        else
          left
        end
      else
        left
      end
    end

    def parse_addition
      left = parse_multiplication
      while match?(TokenType::PLUS) || match?(TokenType::MINUS)
        op = current_type == TokenType::PLUS ? :add : :sub
        advance
        skip_newlines
        right = parse_multiplication
        left = AST::BinaryOp.new(left: left, operator: op, right: right)
      end
      left
    end

    def parse_multiplication
      left = parse_unary
      while match?(TokenType::STAR) || match?(TokenType::SLASH)
        op = current_type == TokenType::STAR ? :mul : :div
        advance
        skip_newlines
        right = parse_unary
        left = AST::BinaryOp.new(left: left, operator: op, right: right)
      end
      left
    end

    def parse_unary
      if match?(TokenType::NOT)
        advance
        skip_newlines
        if match?(TokenType::LPAREN)
          operand = parse_primary
        elsif match?(TokenType::EXISTS)
          advance
          target = parse_primary
          return AST::UnaryOp.new(operator: :not, operand: AST::ExistsExpr.new(target: target))
        else
          operand = parse_comparison
        end
        AST::UnaryOp.new(operator: :not, operand: operand)
      elsif match?(TokenType::EXISTS)
        advance
        target = parse_primary
        AST::ExistsExpr.new(target: target)
      else
        parse_postfix
      end
    end

    def parse_postfix
      expr = parse_primary

      loop do
        if match?(TokenType::DOT)
          advance
          if match?(TokenType::IDENTIFIER) || keyword_token?
            field_name = consume_identifier.value

            # Check for method call: .method(args)
            if match?(TokenType::LPAREN)
              advance
              skip_newlines
              args = []
              unless match?(TokenType::RPAREN)
                args << parse_lambda_or_expression
                while match?(TokenType::COMMA)
                  advance
                  skip_newlines
                  args << parse_lambda_or_expression
                end
              end
              skip_newlines
              expect(TokenType::RPAREN)
              expr = AST::MethodCall.new(object: expr, method_name: field_name, arguments: args)
            # Check for duration: number.hours, number.days
            elsif (expr.is_a?(AST::IntegerLiteral) || expr.is_a?(AST::DecimalLiteral)) && duration_unit?(field_name)
              expr = AST::DurationExpr.new(amount: expr.value, unit: field_name)
            else
              expr = AST::FieldAccess.new(object: expr, field: field_name)
            end
          elsif match?(TokenType::INTEGER) || match?(TokenType::DECIMAL)
            # Decimal number parsed as integer.integer
            int_part = expr.is_a?(AST::IntegerLiteral) ? expr.value : 0
            frac = advance
            expr = AST::DecimalLiteral.new(value: "#{int_part}.#{frac.value}".to_f)
          else
            break
          end
        else
          break
        end
      end

      expr
    end

    def parse_primary
      case current_type
      when TokenType::INTEGER
        val = advance.value
        AST::IntegerLiteral.new(value: val)
      when TokenType::DECIMAL
        val = advance.value
        AST::DecimalLiteral.new(value: val)
      when TokenType::STRING
        val = advance.value
        AST::StringLiteral.new(value: val)
      when TokenType::TRUE
        advance
        AST::BooleanLiteral.new(value: true)
      when TokenType::FALSE
        advance
        AST::BooleanLiteral.new(value: false)
      when TokenType::NULL
        advance
        AST::NullLiteral.instance
      when TokenType::NOW
        advance
        AST::NowLiteral.instance
      when TokenType::IF
        parse_conditional
      when TokenType::LPAREN
        advance
        skip_newlines
        expr = parse_expression
        skip_newlines
        expect(TokenType::RPAREN)
        AST::GroupExpr.new(expression: expr)
      when TokenType::LBRACKET
        parse_list_literal
      when TokenType::LBRACE
        parse_map_or_block_literal
      when TokenType::IDENTIFIER
        parse_identifier_expression
      when TokenType::MINUS
        advance
        operand = parse_primary
        if operand.is_a?(AST::IntegerLiteral)
          AST::IntegerLiteral.new(value: -operand.value)
        elsif operand.is_a?(AST::DecimalLiteral)
          AST::DecimalLiteral.new(value: -operand.value)
        else
          AST::UnaryOp.new(operator: :neg, operand: operand)
        end
      else
        # Keywords used as identifiers in expressions (but NOT structural keywords like else/ensures/etc.)
        if keyword_token? && !structural_keyword?
          name = advance.value.to_s
          AST::IdentifierExpr.new(name: name)
        else
          # Can't parse this as an expression — raise to let error recovery handle it
          raise ParseError,
                "Unexpected #{current_type}(#{current_value.inspect}) in expression at #{current_line} in #{@filename}"
        end
      end
    end

    def parse_identifier_expression
      name = advance.value

      # Check for module-qualified: alias/Entity.field or alias/config.param
      if match?(TokenType::SLASH)
        advance
        if match?(TokenType::IDENTIFIER) || keyword_token?
          qualified = consume_identifier.value
          if qualified == "config" && match?(TokenType::DOT)
            advance
            param = consume_identifier.value
            return AST::ConfigRef.new(module_alias: name, param_name: param)
          end
          return AST::IdentifierExpr.new(name: "#{name}/#{qualified}")
        end
      end

      # Check for function call: Name(args)
      if match?(TokenType::LPAREN)
        advance
        skip_newlines
        args = []
        unless match?(TokenType::RPAREN)
          args << parse_lambda_or_expression
          while match?(TokenType::COMMA)
            advance
            skip_newlines
            args << parse_lambda_or_expression
          end
        end
        skip_newlines
        expect(TokenType::RPAREN)
        return AST::MethodCall.new(object: nil, method_name: name, arguments: args)
      end

      # Check for config reference: config.param
      if name == "config" && match?(TokenType::DOT)
        advance
        param = consume_identifier.value
        return AST::ConfigRef.new(module_alias: nil, param_name: param)
      end

      # Check for "this" keyword
      return AST::IdentifierExpr.new(name: "this") if name == "this"

      AST::IdentifierExpr.new(name: name)
    end

    def parse_lambda_or_expression
      # Check if this is a lambda: param => body
      if match?(TokenType::IDENTIFIER) && peek.type == TokenType::FAT_ARROW
        param = advance.value
        advance # =>
        body = parse_expression
        AST::Lambda.new(param: param, body: body)
      else
        # Handle named arguments: name: value
        if match?(TokenType::IDENTIFIER) && peek.type == TokenType::COLON
          # Could be a named argument or a field access
          saved = @pos
          name = advance.value
          advance # :
          skip_newlines
          value = parse_expression
          return AST::BinaryOp.new(
            left: AST::IdentifierExpr.new(name: name),
            operator: :named_arg,
            right: value
          )
        end
        parse_expression
      end
    end

    def parse_conditional
      advance # if
      skip_newlines
      condition = parse_expression
      consume_if(TokenType::COLON)
      skip_newlines
      then_branch = parse_expression_to_eol
      skip_newlines

      else_branch = nil
      if match?(TokenType::ELSE)
        advance
        consume_if(TokenType::COLON)
        skip_newlines
        else_branch = parse_expression_to_eol
      end

      AST::ConditionalExpr.new(condition: condition, then_branch: then_branch, else_branch: else_branch)
    end

    def parse_list_literal
      expect(TokenType::LBRACKET)
      skip_newlines
      elements = []

      unless match?(TokenType::RBRACKET)
        elements << parse_expression
        while match?(TokenType::COMMA)
          advance
          skip_newlines
          break if match?(TokenType::RBRACKET)
          elements << parse_expression
        end
      end
      skip_newlines

      expect(TokenType::RBRACKET)
      AST::ListLiteral.new(elements: elements)
    end

    def parse_map_or_block_literal
      expect(TokenType::LBRACE)
      skip_newlines

      # Empty braces
      if match?(TokenType::RBRACE)
        advance
        return AST::MapLiteral.new(entries: [])
      end

      entries = []

      # Try to parse as map: { "key": value } or { key: value }
      begin
        if match?(TokenType::STRING)
          key = advance.value
          expect(TokenType::COLON)
          skip_newlines
          value = parse_expression
          entries << { key: key, value: value }

          while match?(TokenType::COMMA)
            advance
            skip_newlines
            break if match?(TokenType::RBRACE)
            key = expect(TokenType::STRING).value
            expect(TokenType::COLON)
            skip_newlines
            value = parse_expression
            entries << { key: key, value: value }
          end
        elsif match?(TokenType::IDENTIFIER) || keyword_token?
          # Could be { name: value, ... }
          key = consume_identifier.value
          if match?(TokenType::COLON)
            advance
            skip_newlines
            value = parse_expression
            entries << { key: key, value: value }

            while match?(TokenType::COMMA)
              advance
              skip_newlines
              break if match?(TokenType::RBRACE)
              key = consume_identifier.value
              expect(TokenType::COLON)
              skip_newlines
              value = parse_expression
              entries << { key: key, value: value }
            end
          else
            # Just an expression in braces
            skip_newlines
          end
        else
          # Expression block: { expr }
          expr = parse_expression
          skip_newlines
          expect(TokenType::RBRACE)
          return AST::GroupExpr.new(expression: expr)
        end
      rescue ParseError
        # Failed to parse structured map — skip contents
        skip_brace_contents
        return AST::MapLiteral.new(entries: entries)
      end

      skip_newlines
      expect(TokenType::RBRACE) if match?(TokenType::RBRACE)
      AST::MapLiteral.new(entries: entries)
    end

    # ──────────────────────────────────────────────
    # Helpers
    # ──────────────────────────────────────────────

    def duration_unit?(name)
      %w[hours days minutes seconds hour minute second day].include?(name)
    end

    def binary_operator
      case current_type
      when TokenType::PLUS then :add
      when TokenType::MINUS then :sub
      when TokenType::STAR then :mul
      when TokenType::SLASH then :div
      else :unknown
      end
    end

    def skip_to_eol
      advance until match?(TokenType::NEWLINE) || match?(TokenType::EOF)
    end

    def skip_to_eol_or_rbrace
      depth = 0
      loop do
        break if match?(TokenType::EOF)

        if match?(TokenType::LBRACE)
          depth += 1
        elsif match?(TokenType::RBRACE)
          break if depth <= 0
          depth -= 1
        elsif match?(TokenType::NEWLINE) && depth <= 0
          break
        end
        advance
      end
    end

    def skip_to_next_declaration
      depth = 0
      loop do
        break if match?(TokenType::EOF)

        if match?(TokenType::LBRACE)
          depth += 1
        elsif match?(TokenType::RBRACE)
          if depth <= 0
            advance
            break
          end
          depth -= 1
        end

        break if depth <= 0 && top_level_keyword?

        advance
      end
    end

    def skip_brace_block
      unless match?(TokenType::LBRACE)
        skip_to_next_declaration
        return
      end

      expect(TokenType::LBRACE)
      depth = 1
      until depth == 0 || match?(TokenType::EOF)
        if match?(TokenType::LBRACE)
          depth += 1
        elsif match?(TokenType::RBRACE)
          depth -= 1
        end
        advance unless depth == 0
      end
      expect(TokenType::RBRACE) if depth == 0
    end

    def skip_brace_contents
      depth = 0
      loop do
        break if match?(TokenType::EOF)

        if match?(TokenType::LBRACE)
          depth += 1
        elsif match?(TokenType::RBRACE)
          break if depth <= 0
          depth -= 1
        end
        advance
      end
    end

    def skip_unknown_line
      skip_to_eol
    end
  end
end
