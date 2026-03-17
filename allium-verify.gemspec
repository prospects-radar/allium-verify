# frozen_string_literal: true

Gem::Specification.new do |spec|
  spec.name    = "allium-verify"
  spec.version = "0.1.0"
  spec.authors = ["Enterprise Modules"]
  spec.email   = ["info@enterprisemodules.com"]

  spec.summary     = "Allium spec verifier — property-based conformance testing from .allium specs"
  spec.description = "Parses .allium specification files and runs property-based conformance tests " \
                     "against the Rails implementation using real models and FactoryBot instances."
  spec.license              = "MIT"
  spec.required_ruby_version = ">= 3.2.0"

  spec.files         = Dir["{exe,lib}/**/*", "allium-verify.gemspec"]
  spec.bindir        = "exe"
  spec.require_paths = ["lib"]
  spec.executables   = ["allium-verify"]

  spec.add_dependency "prop_check", ">= 0.19"
end
