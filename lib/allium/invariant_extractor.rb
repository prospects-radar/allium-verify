# frozen_string_literal: true

require_relative "ast"

module Allium
  # Extracts invariant blocks from .allium source text.
  #
  # Since `invariant` is not a parser keyword (it's lexed as IDENTIFIER),
  # this uses regex-based extraction to find invariant blocks and then
  # attempts to parse their body expressions using the Allium parser.
  #
  # Returns an array of hashes:
  #   { name:, expression:, line:, raw_body: }
  #
  # The expression is an AST node when parseable, nil otherwise.
  # raw_body is always the original text for diagnostic purposes.
  module InvariantExtractor
    INVARIANT_PATTERN = /^invariant\s+(\w+)\s*\{/

    def self.extract(source)
      invariants = []
      source = source.encode("UTF-8", invalid: :replace, undef: :replace)
      lines = source.lines

      lines.each_with_index do |line, idx|
        match = line.match(INVARIANT_PATTERN)
        next unless match

        name = match[1]
        line_number = idx + 1

        # Extract the body between { and }
        body = extract_body(lines, idx)
        next if body.nil? || body.strip.empty?

        # Strip comments from body
        clean_body = body.lines.map { |l| l.sub(/--.*$/, "").rstrip }.reject(&:empty?).join("\n").strip

        # Try to parse the body as an expression
        expression = try_parse_expression(clean_body)

        invariants << {
          name: name,
          expression: expression,
          line: line_number,
          raw_body: body.strip
        }
      end

      invariants
    end

    class << self
      private

      def extract_body(lines, start_idx)
        brace_depth = 0
        body_lines = []
        past_open_line = false

        lines[start_idx..].each_with_index do |line, offset|
          line.each_char do |ch|
            if ch == "{"
              brace_depth += 1
            elsif ch == "}"
              brace_depth -= 1
              return body_lines.join if brace_depth == 0 && past_open_line
            end
          end
          if brace_depth >= 1 && past_open_line
            body_lines << line
          end
          # After processing the line that opens the brace, start collecting
          past_open_line = true if brace_depth >= 1
        end

        nil
      end

      def try_parse_expression(body)
        # Wrap the body as a derived value expression and parse it.
        # Uses `name: expr` syntax (no type annotation) so the parser
        # treats it as a derived value, not a field declaration.
        wrapped = "entity __Invariant {\n  __check: #{body}\n}\n"
        begin
          ast = Allium.parse(wrapped, filename: "<invariant>")
          entity = ast.declarations.first
          return nil unless entity.is_a?(AST::EntityDecl)
          dv = entity.derived_values.first
          dv&.expression
        rescue
          nil
        end
      end
    end
  end
end
