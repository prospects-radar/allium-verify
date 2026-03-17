# frozen_string_literal: true

module Allium
  # Token types produced by the Allium lexer
  module TokenType
    # Keywords
    ENTITY = :entity
    EXTERNAL = :external
    VALUE = :value
    VARIANT = :variant
    RULE = :rule
    CONFIG = :config
    SURFACE = :surface
    ACTOR = :actor
    CONTEXT = :context
    DEFERRED = :deferred
    OPEN_QUESTION = :open_question
    USE = :use
    DEFAULT = :default
    ENUM = :enum

    # Rule/expression keywords
    WHEN = :when
    REQUIRES = :requires
    ENSURES = :ensures
    LET = :let
    FOR = :for
    IN = :in
    WITH = :with
    NOT = :not
    AND = :and
    OR = :or
    IF = :if
    ELSE = :else
    AS = :as
    EXISTS = :exists
    NULL = :null
    TRUE = :true_lit
    FALSE = :false_lit
    NOW = :now
    BECOMES = :becomes
    TRANSITIONS_TO = :transitions_to
    CONTRACT = :contract
    GIVEN = :given

    # Annotations
    ANNOTATION = :annotation

    # Delimiters
    LBRACE = :lbrace
    RBRACE = :rbrace
    LPAREN = :lparen
    RPAREN = :rparen
    LBRACKET = :lbracket
    RBRACKET = :rbracket

    # Operators
    COLON = :colon
    DOT = :dot
    COMMA = :comma
    PIPE = :pipe
    EQUALS = :equals
    NOT_EQUALS = :not_equals
    LESS_THAN = :less_than
    LESS_EQUAL = :less_equal
    GREATER_THAN = :greater_than
    GREATER_EQUAL = :greater_equal
    PLUS = :plus
    MINUS = :minus
    STAR = :star
    SLASH = :slash
    QUESTION = :question
    ARROW = :arrow       # ->
    FAT_ARROW = :fat_arrow # =>
    UNDERSCORE = :underscore

    # Literals
    IDENTIFIER = :identifier
    INTEGER = :integer
    DECIMAL = :decimal
    STRING = :string

    # Special
    NEWLINE = :newline
    INDENT = :indent
    DEDENT = :dedent
    EOF = :eof
    COMMENT = :comment
    SECTION_SEPARATOR = :section_separator
  end

  Token = Data.define(:type, :value, :line, :column) do
    def to_s
      "#{type}(#{value.inspect}) at #{line}:#{column}"
    end
  end
end
