# allium-verify

Property-based conformance testing from [Allium](https://github.com/juxt/allium) `.allium` specification files.

Parses `.allium` specs and runs **17 test types** against the real Rails implementation using FactoryBot — no hand-written test files required.

## What it does

Given a `.allium` behavioral specification, `allium-verify` verifies that the Rails implementation conforms to it by:

- Calling real model methods on randomly-generated FactoryBot instances
- Comparing derived value results against spec expressions (oracle comparison)
- Testing that validations reject what the spec says is invalid
- Verifying state machine transitions match the declared graph
- Checking invariants hold across random model instances
- Verifying postconditions after rule method execution

This is **specification verification** — checking that the implementation matches the spec — not unit testing.

## Installation

Add to your `Gemfile`:

```ruby
gem "allium-verify", path: "vendor/local_gems/allium-verify"
```

Create `spec/allium_helper.rb` in your Rails app to boot Rails for verification tests:

```ruby
# frozen_string_literal: true

ENV["RAILS_ENV"] ||= "test"
require_relative "../config/environment"

ActiveRecord::Migration.maintain_test_schema!

require "prop_check"

module Allium
  module DatabaseTransaction
    def self.wrap
      ActiveRecord::Base.connection.begin_transaction(joinable: false)
      yield
    ensure
      ActiveRecord::Base.connection.rollback_transaction
    end
  end
end
```

## Usage

```bash
# Run all specs in spec/allium/
bundle exec allium-verify

# Run a single spec
bundle exec allium-verify spec/allium/user-and-identity.allium

# More iterations for higher confidence
bundle exec allium-verify --iterations 500

# Reproducible run with fixed seed
bundle exec allium-verify --seed 42

# Output formats
bundle exec allium-verify --format progress       # dots (default)
bundle exec allium-verify --format documentation  # one line per test
bundle exec allium-verify --format summary        # failures only

# Verbose (per-test progress on stderr)
bundle exec allium-verify --verbose
```

## Test Types

| Type | What it checks |
|---|---|
| `:config` | Config block constants are well-formed |
| `:enum_alignment` | Inline enum values match the Rails model enum |
| `:enum_spec` | Standalone enum is non-empty |
| `:derived_rails` | Real model method runs without errors on FactoryBot instances |
| `:derived_oracle` | Spec expression result matches Rails method return value |
| `:derived_spec` | Spec interpreter fallback (entities without a Rails model) |
| `:association` | Declared relationship exists on the Rails model |
| `:projection` | Declared projection exists as a scope/method on the Rails model |
| `:rule_field` | Field referenced in a rule trigger exists on the Rails model |
| `:validation` | `require` statement from `Validate*` rule is enforced (negative test) |
| `:validation_pos` | Factory defaults pass all `require`-clause validations |
| `:state_machine` | Illegal state transition is rejected by the Rails model |
| `:let_eval` | `let` binding chain evaluates without errors on real model data |
| `:invariant` | Invariant condition holds on random FactoryBot instances |
| `:ensures_postcond` | `ensures` set-assignments hold after Rails method execution |
| `:rule_execution` | Full `given/when/then` rule execution against Rails models |
| `:for_loop` | `for`-clause iteration postconditions hold on real data |

## Annotations

Annotations are `-- @key: value` comments in `.allium` files that provide mapping hints for the verifier.

| Annotation | Placement | Purpose |
|---|---|---|
| `@rails: name` | Fields, derived values, relationships, projections | Override the Rails method/scope name |
| `@model: Class` | Entity declarations | Override the Rails model class name |
| `@validates: Entity` | `rule Validate*` declaration | Map validation rule to a specific entity |
| `@transition: from -> to` | Rule declaration | Declare explicit state transition |
| `@transition: * -> state` | Rule declaration | Wildcard: from any state |
| `@unique: scope` | `require` line | Declare uniqueness constraint scope |
| `@unique: global` | `require` line | Declare global uniqueness |
| `@implies: field=value` | `require` line | Conditional context for `implies` patterns |
| `@method: name` | Rule declaration | Map rule name to Rails method |
| `@trait: name` | Rule `when` clause | FactoryBot trait for precondition state |
| `@factory: name` | Rule `given` | Override factory for a given parameter |

## Architecture

```
spec/allium/*.allium
        │
        ▼
┌─────────────────────────────┐
│       allium-verify          │
│                              │
│  Lexer → Parser → AST        │
│  → TestExtractor             │
│  → AnnotationParser          │
│  → ValidationClassifier      │
│  → StateMachineExtractor     │
│  → InvariantExtractor        │
│  → RuleMethodResolver        │
│  → PropCheckGenerators       │
│  → Interpreter               │
│  → Runner                   │
│  → Formatters                │
└─────────────────────────────┘
        │
        ▼
  Rails models + FactoryBot
  (real database, rolled back)
```

## Ruby API

```ruby
require "allium-verify"

# Parse a spec file
ast = Allium.parse_file("spec/allium/user-and-identity.allium")

# Extract testable constructs
extraction = Allium.extract_file("spec/allium/user-and-identity.allium")
# => extraction.entities, extraction.rules, extraction.config, ...

# Run verification programmatically
runner = Allium::Runner.new(iterations: 100, seed: 42)
results = runner.run_file("spec/allium/user-and-identity.allium")
results.each { |r| puts "#{r.test_name}: #{r.status}" }
```

## Further Reading

- [Reference](docs/reference.md) — complete test type documentation, annotations, troubleshooting
- [Extension Research](docs/extension-research.md) — design decisions and implementation notes for the 17 test types
- [Language Reference](docs/language-reference.md) — Allium language syntax (from JUXT)
- [Test Generation](docs/test-generation.md) — Allium's test coverage framework (from JUXT)

## License

MIT
