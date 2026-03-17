# frozen_string_literal: true

require_relative "token"

module Allium
  class LexerError < StandardError; end

  # Tokenizer for the Allium specification language.
  # Produces a stream of tokens from raw .allium source text.
  #
  # Resilient to unknown characters — skips them with a warning rather than
  # crashing, since .allium files may contain prose-like comments and
  # Ruby-style operators (!, &., %) in informal spec sections.
  class Lexer
    KEYWORDS = {
      "entity" => TokenType::ENTITY,
      "external" => TokenType::EXTERNAL,
      "value" => TokenType::VALUE,
      "variant" => TokenType::VARIANT,
      "rule" => TokenType::RULE,
      "config" => TokenType::CONFIG,
      "surface" => TokenType::SURFACE,
      "actor" => TokenType::ACTOR,
      "context" => TokenType::CONTEXT,
      "deferred" => TokenType::DEFERRED,
      "open_question" => TokenType::OPEN_QUESTION,
      "use" => TokenType::USE,
      "default" => TokenType::DEFAULT,
      "enum" => TokenType::ENUM,
      "when" => TokenType::WHEN,
      "requires" => TokenType::REQUIRES,
      "ensures" => TokenType::ENSURES,
      "let" => TokenType::LET,
      "for" => TokenType::FOR,
      "in" => TokenType::IN,
      "with" => TokenType::WITH,
      "not" => TokenType::NOT,
      "and" => TokenType::AND,
      "or" => TokenType::OR,
      "if" => TokenType::IF,
      "else" => TokenType::ELSE,
      "as" => TokenType::AS,
      "exists" => TokenType::EXISTS,
      "null" => TokenType::NULL,
      "true" => TokenType::TRUE,
      "false" => TokenType::FALSE,
      "now" => TokenType::NOW,
      "becomes" => TokenType::BECOMES,
      "transitions_to" => TokenType::TRANSITIONS_TO,
      "contract" => TokenType::CONTRACT,
      "given" => TokenType::GIVEN,
      "invariant" => TokenType::IDENTIFIER,
      "otherwise" => TokenType::IDENTIFIER,
      "ensure" => TokenType::IDENTIFIER
    }.freeze

    def initialize(source, filename: "<input>")
      @source = source
      @filename = filename
      @pos = 0
      @line = 1
      @column = 1
      @tokens = []
      @warnings = []
    end

    attr_reader :warnings

    def tokenize
      @tokens = []

      until eof?
        skip_whitespace_on_line
        break if eof?

        case current_char
        when "\n"
          @tokens << make_token(TokenType::NEWLINE, "\n")
          advance
        when "-"
          if peek_char == "-"
            tokenize_comment_or_separator
          else
            @tokens << make_token(TokenType::MINUS, "-")
            advance
          end
        when "{"
          @tokens << make_token(TokenType::LBRACE, "{")
          advance
        when "}"
          @tokens << make_token(TokenType::RBRACE, "}")
          advance
        when "("
          @tokens << make_token(TokenType::LPAREN, "(")
          advance
        when ")"
          @tokens << make_token(TokenType::RPAREN, ")")
          advance
        when "["
          @tokens << make_token(TokenType::LBRACKET, "[")
          advance
        when "]"
          @tokens << make_token(TokenType::RBRACKET, "]")
          advance
        when ":"
          @tokens << make_token(TokenType::COLON, ":")
          advance
        when "."
          @tokens << make_token(TokenType::DOT, ".")
          advance
        when ","
          @tokens << make_token(TokenType::COMMA, ",")
          advance
        when "|"
          @tokens << make_token(TokenType::PIPE, "|")
          advance
        when "+"
          @tokens << make_token(TokenType::PLUS, "+")
          advance
        when "*"
          @tokens << make_token(TokenType::STAR, "*")
          advance
        when "/"
          @tokens << make_token(TokenType::SLASH, "/")
          advance
        when "?"
          @tokens << make_token(TokenType::QUESTION, "?")
          advance
        when ";"
          # Semicolons are used as field separators in inline entity declarations
          @tokens << make_token(TokenType::NEWLINE, ";")
          advance
        when "_"
          if peek_char =~ /[a-zA-Z0-9_]/
            tokenize_identifier
          else
            @tokens << make_token(TokenType::UNDERSCORE, "_")
            advance
          end
        when "="
          if peek_char == ">"
            @tokens << make_token(TokenType::FAT_ARROW, "=>")
            advance
            advance
          else
            @tokens << make_token(TokenType::EQUALS, "=")
            advance
          end
        when "!"
          if peek_char == "="
            @tokens << make_token(TokenType::NOT_EQUALS, "!=")
            advance
            advance
          else
            # Bang method (e.g., mark_as_used!) — emit as part of identifier or skip
            # Skip the ! and continue — the identifier was already emitted
            advance
          end
        when "&"
          if peek_char == "."
            # Safe navigation operator &. — skip the & and emit the dot
            advance
            @tokens << make_token(TokenType::DOT, ".")
            advance
          else
            # Skip unknown &
            advance
          end
        when "<"
          if peek_char == "="
            @tokens << make_token(TokenType::LESS_EQUAL, "<=")
            advance
            advance
          else
            @tokens << make_token(TokenType::LESS_THAN, "<")
            advance
          end
        when ">"
          if peek_char == "="
            @tokens << make_token(TokenType::GREATER_EQUAL, ">=")
            advance
            advance
          else
            @tokens << make_token(TokenType::GREATER_THAN, ">")
            advance
          end
        when '"'
          tokenize_string
        when "'"
          # Single-quoted string or apostrophe in prose — skip to next whitespace/newline
          tokenize_single_quote_or_skip
        when /[0-9]/
          tokenize_number
        when /[a-zA-Z]/
          tokenize_identifier
        when "#"
          # Alternative comment style — skip to end of line
          skip_to_newline
        when "@"
          tokenize_annotation
        else
          # Skip unknown characters gracefully
          @warnings << "Skipping unknown character '#{current_char}' at #{@line}:#{@column} in #{@filename}"
          advance
        end
      end

      @tokens << make_token(TokenType::EOF, nil)
      @tokens
    end

    private

    def current_char
      @source[@pos]
    end

    def peek_char
      @source[@pos + 1]
    end

    def eof?
      @pos >= @source.length
    end

    def advance
      if current_char == "\n"
        @line += 1
        @column = 1
      else
        @column += 1
      end
      @pos += 1
    end

    def skip_whitespace_on_line
      advance while !eof? && current_char =~ /[ \t]/
    end

    def skip_to_newline
      advance while !eof? && current_char != "\n"
    end

    def make_token(type, value)
      Token.new(type: type, value: value, line: @line, column: @column)
    end

    def tokenize_comment_or_separator
      start_line = @line
      start_col = @column

      # Check if this is a section separator (line of dashes)
      line_start = @pos
      separator = true
      temp_pos = @pos
      while temp_pos < @source.length && @source[temp_pos] != "\n"
        separator = false unless @source[temp_pos] == "-"
        temp_pos += 1
      end
      dash_count = temp_pos - line_start

      if separator && dash_count >= 10
        # Section separator line
        content = @source[line_start...temp_pos]
        @tokens << Token.new(type: TokenType::SECTION_SEPARATOR, value: content, line: start_line, column: start_col)
        @pos = temp_pos
        @column += dash_count
      else
        # Comment: skip to end of line
        while !eof? && current_char != "\n"
          advance
        end
      end
    end

    def tokenize_string
      start_line = @line
      start_col = @column
      advance # skip opening quote
      value = ""
      until eof? || current_char == '"'
        if current_char == "\\"
          advance
          case current_char
          when "n" then value += "\n"
          when "t" then value += "\t"
          when '"' then value += '"'
          when "\\" then value += "\\"
          else value += current_char
          end
        elsif current_char == "\n"
          # Allow multiline strings
          value += "\n"
        else
          value += current_char
        end
        advance
      end

      if eof?
        @warnings << "Unterminated string at #{start_line}:#{start_col} in #{@filename}"
        @tokens << Token.new(type: TokenType::STRING, value: value, line: start_line, column: start_col)
        return
      end

      advance # skip closing quote
      @tokens << Token.new(type: TokenType::STRING, value: value, line: start_line, column: start_col)
    end

    def tokenize_single_quote_or_skip
      # Apostrophe in prose (e.g., "endpoint's") — just skip it
      advance
    end

    def tokenize_number
      start_line = @line
      start_col = @column
      value = ""
      is_decimal = false

      while !eof? && current_char =~ /[0-9._]/
        if current_char == "."
          # Check if next char is a digit (decimal) or identifier (duration like 24.hours)
          if peek_char =~ /[0-9]/
            is_decimal = true
            value += current_char
            advance
          else
            # Could be a duration like 24.hours — emit integer, let parser handle dot
            break
          end
        elsif current_char == "_"
          # Numeric separator, skip
          advance
        else
          value += current_char
          advance
        end
      end

      if is_decimal
        @tokens << Token.new(type: TokenType::DECIMAL, value: value.to_f, line: start_line, column: start_col)
      else
        @tokens << Token.new(type: TokenType::INTEGER, value: value.to_i, line: start_line, column: start_col)
      end
    end

    def tokenize_identifier
      start_line = @line
      start_col = @column
      value = ""

      while !eof? && current_char =~ /[a-zA-Z0-9_]/
        value += current_char
        advance
      end

      type = KEYWORDS[value] || TokenType::IDENTIFIER
      @tokens << Token.new(type: type, value: value, line: start_line, column: start_col)
    end

    def tokenize_annotation
      start_line = @line
      start_col = @column
      advance # skip @

      # Read the identifier following @
      ident = ""
      while !eof? && current_char =~ /[a-zA-Z0-9_]/
        ident += current_char
        advance
      end

      full_value = "@#{ident}"
      @tokens << Token.new(type: TokenType::ANNOTATION, value: full_value, line: start_line, column: start_col)
    end
  end
end
