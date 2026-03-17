# frozen_string_literal: true

$LOAD_PATH.unshift File.expand_path("../lib", __dir__)

require "allium"
require "allium/interpreter"
require "allium/annotation_parser"
require "allium/invariant_extractor"
require "allium/validation_classifier"
require "allium/test_extractor"
require "allium/state_machine_extractor"
require "allium/rule_method_resolver"
require "allium/formatters"

RSpec.configure do |config|
  config.expect_with :rspec do |expectations|
    expectations.include_chain_clauses_in_custom_matcher_descriptions = true
  end

  config.mock_with :rspec do |mocks|
    mocks.verify_partial_doubles = true
  end

  config.shared_context_metadata_behavior = :apply_to_host_groups
  config.order = :random
end
