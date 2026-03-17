# frozen_string_literal: true

require_relative "allium/token"
require_relative "allium/lexer"
require_relative "allium/ast"
require_relative "allium/parser"
require_relative "allium/annotation_parser"
require_relative "allium/test_extractor"
require_relative "allium/test_emitter"

module Allium
  # Parse an .allium file and return the AST
  def self.parse_file(path)
    source = File.read(path)
    parse(source, filename: path)
  end

  # Parse allium source text and return the AST
  def self.parse(source, filename: "<input>")
    lexer = Lexer.new(source, filename: filename)
    tokens = lexer.tokenize
    parser = Parser.new(tokens, filename: filename)
    parser.parse
  end

  # Parse and extract testable constructs
  def self.extract(source, filename: "<input>")
    ast = parse(source, filename: filename)
    annotations = AnnotationParser.parse(source)
    extractor = TestExtractor.new(ast, annotations: annotations)
    extractor.extract
  end

  # Parse an .allium file and extract testable constructs
  def self.extract_file(path)
    source = File.read(path)
    ast = parse(source, filename: path)
    annotations = AnnotationParser.parse(source)
    extractor = TestExtractor.new(ast, annotations: annotations)
    extractor.extract
  end

  # Full pipeline: parse → extract → emit test code
  def self.generate_tests(path, domain_name: nil)
    domain = domain_name || File.basename(path, ".allium")
    result = extract_file(path)
    emitter = TestEmitter.new(result, domain_name: domain)
    emitter.emit
  end

  # Derive domain name from allium filename
  def self.domain_from_filename(filename)
    File.basename(filename, ".allium")
  end
end
