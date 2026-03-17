# frozen_string_literal: true

require_relative "../spec_helper"

RSpec.describe Allium::Lexer do
  def tokenize(source)
    described_class.new(source).tokenize
  end

  def token_types(source)
    tokenize(source).map(&:type)
  end

  def token_values(source)
    tokenize(source).map(&:value)
  end

  # Helper: return tokens excluding EOF
  def tokens(source)
    tokenize(source).reject { |t| t.type == :eof }
  end

  describe "#tokenize" do
    context "keywords" do
      it "tokenizes entity keyword" do
        t = tokens("entity")
        expect(t.first.type).to eq(:entity)
      end

      it "tokenizes rule keyword" do
        t = tokens("rule")
        expect(t.first.type).to eq(:rule)
      end

      it "tokenizes all recognized keywords" do
        {
          "entity" => :entity, "external" => :external, "value" => :value,
          "variant" => :variant, "rule" => :rule, "config" => :config,
          "surface" => :surface, "actor" => :actor, "context" => :context,
          "deferred" => :deferred, "use" => :use, "default" => :default,
          "enum" => :enum, "when" => :when, "requires" => :requires,
          "ensures" => :ensures, "let" => :let, "for" => :for, "in" => :in,
          "with" => :with, "not" => :not, "and" => :and, "or" => :or,
          "if" => :if, "else" => :else, "as" => :as, "exists" => :exists,
          "null" => :null, "true" => :true_lit, "false" => :false_lit,
          "now" => :now, "becomes" => :becomes, "transitions_to" => :transitions_to,
          "contract" => :contract, "given" => :given
        }.each do |word, expected_type|
          t = tokens(word)
          expect(t.first.type).to eq(expected_type), "expected #{word.inspect} to produce #{expected_type}"
        end
      end

      it "tokenizes invariant as identifier (not a keyword)" do
        t = tokens("invariant")
        expect(t.first.type).to eq(:identifier)
        expect(t.first.value).to eq("invariant")
      end

      it "tokenizes otherwise as identifier" do
        t = tokens("otherwise")
        expect(t.first.type).to eq(:identifier)
      end

      it "tokenizes ensure as identifier" do
        t = tokens("ensure")
        expect(t.first.type).to eq(:identifier)
      end
    end

    context "identifiers" do
      it "tokenizes a simple identifier" do
        t = tokens("foo_bar")
        expect(t.first.type).to eq(:identifier)
        expect(t.first.value).to eq("foo_bar")
      end

      it "tokenizes identifiers starting with underscore" do
        t = tokens("_private")
        expect(t.first.type).to eq(:identifier)
        expect(t.first.value).to eq("_private")
      end

      it "tokenizes CamelCase identifier" do
        t = tokens("ActionInstance")
        expect(t.first.type).to eq(:identifier)
        expect(t.first.value).to eq("ActionInstance")
      end

      it "treats standalone underscore as UNDERSCORE token" do
        t = tokens("_")
        expect(t.first.type).to eq(:underscore)
      end
    end

    context "string literals" do
      it "tokenizes a double-quoted string" do
        t = tokens('"hello world"')
        expect(t.first.type).to eq(:string)
        expect(t.first.value).to eq("hello world")
      end

      it "handles escape sequences" do
        t = tokens('"line\\nbreak"')
        expect(t.first.value).to eq("line\nbreak")
      end

      it "handles escaped tab" do
        t = tokens('"col\\ttab"')
        expect(t.first.value).to eq("col\ttab")
      end

      it "handles escaped quote" do
        t = tokens('"say \\"hi\\""')
        expect(t.first.value).to eq('say "hi"')
      end

      it "handles escaped backslash" do
        t = tokens('"back\\\\slash"')
        expect(t.first.value).to eq('back\\slash')
      end

      it "records a warning for unterminated string" do
        lexer = described_class.new('"unterminated')
        lexer.tokenize
        expect(lexer.warnings).not_to be_empty
        expect(lexer.warnings.first).to include("Unterminated string")
      end

      it "still produces a string token for unterminated strings" do
        t = tokens('"unterminated')
        expect(t.first.type).to eq(:string)
        expect(t.first.value).to eq("unterminated")
      end
    end

    context "numeric literals" do
      it "tokenizes an integer" do
        t = tokens("42")
        expect(t.first.type).to eq(:integer)
        expect(t.first.value).to eq(42)
      end

      it "tokenizes zero" do
        t = tokens("0")
        expect(t.first.type).to eq(:integer)
        expect(t.first.value).to eq(0)
      end

      it "tokenizes a decimal" do
        t = tokens("3.14")
        expect(t.first.type).to eq(:decimal)
        expect(t.first.value).to eq(3.14)
      end

      it "skips numeric separators (underscores)" do
        t = tokens("1_000_000")
        expect(t.first.type).to eq(:integer)
        expect(t.first.value).to eq(1_000_000)
      end

      it "stops at dot followed by non-digit (duration)" do
        t = tokens("24.hours")
        expect(t[0].type).to eq(:integer)
        expect(t[0].value).to eq(24)
        expect(t[1].type).to eq(:dot)
      end
    end

    context "operators and delimiters" do
      it "tokenizes braces" do
        t = tokens("{}")
        expect(t[0].type).to eq(:lbrace)
        expect(t[1].type).to eq(:rbrace)
      end

      it "tokenizes parentheses" do
        t = tokens("()")
        expect(t[0].type).to eq(:lparen)
        expect(t[1].type).to eq(:rparen)
      end

      it "tokenizes brackets" do
        t = tokens("[]")
        expect(t[0].type).to eq(:lbracket)
        expect(t[1].type).to eq(:rbracket)
      end

      it "tokenizes fat arrow =>" do
        t = tokens("=>")
        expect(t.first.type).to eq(:fat_arrow)
        expect(t.first.value).to eq("=>")
      end

      it "tokenizes equals =" do
        t = tokens("=")
        expect(t.first.type).to eq(:equals)
      end

      it "tokenizes not_equals !=" do
        t = tokens("!=")
        expect(t.first.type).to eq(:not_equals)
      end

      it "tokenizes less_equal <=" do
        t = tokens("<=")
        expect(t.first.type).to eq(:less_equal)
      end

      it "tokenizes less_than < alone" do
        t = tokens("<")
        expect(t.first.type).to eq(:less_than)
      end

      it "tokenizes greater_equal >=" do
        t = tokens(">=")
        expect(t.first.type).to eq(:greater_equal)
      end

      it "tokenizes greater_than > alone" do
        t = tokens(">")
        expect(t.first.type).to eq(:greater_than)
      end

      it "tokenizes colon, dot, comma, pipe" do
        t = tokens(":.,|")
        expect(t.map(&:type)).to eq(%i[colon dot comma pipe])
      end

      it "tokenizes plus, minus, star, slash" do
        t = tokens("+-*/")
        expect(t.map(&:type)).to eq(%i[plus minus star slash])
      end

      it "treats semicolon as newline token" do
        t = tokens(";")
        expect(t.first.type).to eq(:newline)
      end

      it "skips bare ! (bang) character" do
        t = tokens("foo!")
        # 'foo' becomes an identifier, '!' is skipped
        expect(t.first.type).to eq(:identifier)
        expect(t.first.value).to eq("foo")
        expect(t.length).to eq(1) # only the identifier (no token for !)
      end

      it "tokenizes safe navigation &. as a dot" do
        t = tokens("obj&.method")
        types = t.map(&:type)
        expect(types).to include(:dot)
      end
    end

    context "annotations" do
      it "tokenizes @annotation" do
        t = tokens("@guidance")
        expect(t.first.type).to eq(:annotation)
        expect(t.first.value).to eq("@guidance")
      end

      it "tokenizes @rails annotation" do
        t = tokens("@rails")
        expect(t.first.type).to eq(:annotation)
        expect(t.first.value).to eq("@rails")
      end
    end

    context "comments and separators" do
      it "skips line comments starting with --" do
        t = tokens("foo -- this is a comment\nbar")
        types = t.map(&:type)
        expect(types).to include(:identifier)
        values = t.select { |tok| tok.type == :identifier }.map(&:value)
        expect(values).to include("foo", "bar")
      end

      it "emits SECTION_SEPARATOR for 10+ dash lines" do
        t = tokens("----------")
        expect(t.first.type).to eq(:section_separator)
      end

      it "does not emit SECTION_SEPARATOR for fewer than 10 dashes" do
        t = tokens("---------")  # 9 dashes — treated as comment
        types = t.map(&:type)
        expect(types).not_to include(:section_separator)
      end

      it "skips # comments to end of line" do
        t = tokens("foo # ignore this\nbar")
        values = t.select { |tok| tok.type == :identifier }.map(&:value)
        expect(values).to include("foo", "bar")
      end
    end

    context "newlines and whitespace" do
      it "emits NEWLINE tokens for actual newlines" do
        t = tokens("a\nb")
        expect(t.map(&:type)).to include(:newline)
      end

      it "skips horizontal whitespace (spaces and tabs)" do
        t = tokens("  a   b  ")
        types = t.map(&:type)
        expect(types).to eq(%i[identifier identifier])
      end
    end

    context "unknown characters" do
      it "skips unknown characters with a warning" do
        lexer = described_class.new("foo ` bar")
        lexer.tokenize
        expect(lexer.warnings).not_to be_empty
        expect(lexer.warnings.first).to include("Skipping unknown character")
      end

      it "does not crash on unknown characters" do
        expect { tokenize("foo ` bar") }.not_to raise_error
      end
    end

    context "EOF token" do
      it "always ends with an EOF token" do
        ts = tokenize("foo bar")
        expect(ts.last.type).to eq(:eof)
      end

      it "produces only an EOF token for empty input" do
        ts = tokenize("")
        expect(ts.length).to eq(1)
        expect(ts.first.type).to eq(:eof)
      end
    end

    context "line and column tracking" do
      it "tracks line numbers" do
        ts = tokenize("a\nb")
        first_id = ts.find { |t| t.type == :identifier && t.value == "a" }
        second_id = ts.find { |t| t.type == :identifier && t.value == "b" }
        expect(first_id.line).to eq(1)
        expect(second_id.line).to eq(2)
      end

      it "tracks column numbers" do
        ts = tokenize("a b")
        ids = ts.select { |t| t.type == :identifier }
        expect(ids[0].column).to eq(1)
        expect(ids[1].column).to be > 1
      end
    end
  end
end
