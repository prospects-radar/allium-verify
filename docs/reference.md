# Allium Verify — Reference

The `allium-verify` gem verifies that the Rails implementation conforms to behavioral specifications defined in `.allium` files. It runs a **direct AST runner** that parses specs, extracts testable constructs, and verifies them against actual Rails models using FactoryBot.

## Table of Contents

- [Architecture Overview](#architecture-overview)
- [What It Tests](#what-it-tests)
- [What It Does NOT Test](#what-it-does-not-test)
- [How Allium Specs Map to Tests](#how-allium-specs-map-to-tests)
- [Pipeline Internals](#pipeline-internals)
- [Running the Verifier](#running-the-verifier)
- [Annotations Reference](#annotations-reference)
- [Troubleshooting](#troubleshooting)

---

## Architecture Overview

```
spec/allium/*.allium          Allium specifications
         │
         ▼
┌─────────────────────────┐
│   allium-verify          │
│   (Direct AST Runner)    │
│                          │
│  Lexer → Parser          │
│  → TestExtractor         │
│  → ValidationClassifier  │
│  → StateMachineExtractor │
│  → InvariantExtractor    │
│  → RuleMethodResolver    │
│  → PropCheckGenerators   │
│  → Interpreter           │
│                          │
│  Tests:                  │
│  • config constants      │
│  • enum membership       │
│  • derived values        │
│  • oracle comparison     │
│  • validation rules      │
│  • positive validation   │
│  • state machine         │
│  • let binding eval      │
│  • invariants            │
│  • ensures postconds     │
│  • rule execution        │
│  • for-loop postconds    │
└─────────────────────────┘
         │
         ▼
   Verifies spec internal
   consistency + Rails
   model conformance
```

---

## What It Tests

### 1. Config Constants

Every `config { }` block is verified to have valid, non-nil default values.

```allium
config {
    max_failures: Integer = 5        -- ✅ Verified: constant exists, value = 5
    token_length: Integer = 32       -- ✅ Verified: constant exists, value = 32
}
```

**How:** The runner reads each config entry's default value and reports it as a passing test. If a default is missing or unparseable, it fails.

### 2. Enum Alignment

Every `enum` declaration is verified against the Rails model's actual enum values.

```allium
enum ProviderType {
    google_workspace     -- ✅ Verified: spec values match Rails enum
    microsoft_365
    smtp
    platform_hosted
}
```

**How:** For Rails-backed entities, `model.defined_enums` is compared against the spec's declared values. Mismatches fail. For entities without a Rails model, non-empty check is used as fallback.

### 3. Derived Value Type Correctness (`:derived_rails`)

Every `derived` value expression is called as a real model method on FactoryBot instances.

```allium
entity EmailProviderIntegration {
    -- ✅ Called on 200 real instances; always returns boolean
    oauth_provider: Boolean = provider_type in [google_workspace, microsoft_365]

    -- ✅ Called on 200 real instances; always returns boolean
    needs_token_refresh: Boolean =
        oauth_provider and
        token_expires_at exists and
        token_expires_at < now + config.token_refresh_window
}
```

**How:** FactoryBot builds instances with randomly varied attributes and `instance.send(method_name)` is called. The runner asserts the result is the expected type.

### 4. Derived Value Oracle Comparison (`:derived_oracle`)

The spec expression is evaluated with the Interpreter and compared against the Rails method's return value.

**How:** `ContractVerifier.instance_to_entity_hash` converts a real AR instance to a data hash. The `Interpreter` evaluates the spec expression against that hash. If the result differs from `instance.send(method_name)`, the test fails. Best-effort: comparison is skipped when expression references data unavailable in the hash (associations, complex traversals). Numeric comparison uses 0.001 tolerance.

### 5. Association Tests (`:association`)

Every relationship declared in the spec is verified to exist on the Rails model.

```allium
entity User {
    subscriptions: Subscription for this user
}
```

**How:** `model.reflect_on_association(name)` is called. If the reflection is nil, the test fails.

### 6. Projection Tests (`:projection`)

Every projection declared in the spec is verified to exist as a scope or method on the Rails model.

**How:** `model.respond_to?(name)` is checked.

### 7. Rule Trigger Field Tests (`:rule_field`)

Fields referenced in rule trigger conditions are verified to exist on the Rails model.

**How:** `model.method_defined?(field)` or column presence check.

### 8. Validation Rule Tests — Negative (`:validation`)

`require` statements from `rule Validate*` blocks are tested with violating values.

**Recognized patterns:**

| Allium Pattern | Classification | Test Strategy |
|---|---|---|
| `require field exists` | `:presence` | Set field to `nil`, assert model invalid |
| `require field in [a, b, c]` | `:inclusion` | Set field to invalid value, assert model invalid |
| `require field >= N` | `:bound_gte` | Set field to `N-1`, assert model invalid |
| `require field <= N` | `:bound_lte` | Set field to `N+1`, assert model invalid |
| `require field unique` | `:uniqueness` | Create duplicate, assert model invalid (`@unique:` required) |
| `require field unique within [scope]` | `:uniqueness` | Create scoped duplicate (`@unique:` required) |
| `require A = B implies C` | `:conditional_*` | Set condition, test inner pattern (`@implies:` required) |

**How:** The `ValidationClassifier` pattern-matches on the AST condition expression. `FactoryBot.build` creates an instance, the violating attribute is set, and `instance.valid?` is asserted false.

### 9. Positive Validation Tests (`:validation_pos`)

Factory defaults are verified to pass all `require`-clause validations.

**How:** `FactoryBot.build(factory_name).valid?` is asserted true. Catches factory/validation mismatches.

### 10. State Machine Tests (`:state_machine`)

Illegal state transitions are verified to be rejected by the Rails model.

**How:**
1. `StateMachineExtractor` builds the transition graph from `@transition:` annotations (preferred) or regex extraction from raw text
2. For every state pair NOT in the transition graph, a FactoryBot instance is set to the source state and the target state is assigned
3. If the model rejects it (validation error, AASM `InvalidTransition`, Rails enum `ArgumentError`) → pass
4. If the model accepts it → **skipped** (many Rails models rely on service-layer enforcement)

### 11. Let Binding Evaluation (`:let_eval`)

`let` binding chains in rules are evaluated on real model data without errors.

**How:** A FactoryBot instance is built, converted to an entity hash, and each `let` binding is evaluated in sequence with the `Interpreter`. Type mismatches and nil dereferences are caught and reported.

### 12. Invariant Tests (`:invariant`)

Invariant conditions are verified to hold across random FactoryBot instances.

**How:** `InvariantExtractor` extracts `invariant { condition }` blocks via regex (the parser has no `InvariantDecl` node). For each parseable invariant on a Rails-backed entity, N random FactoryBot instances are built and the condition is evaluated with the `Interpreter`. If the condition is false for any instance, the test fails.

### 13. Ensures Postcondition Tests (`:ensures_postcond`)

`ensures: set field = value` assignments are verified to hold after Rails method execution.

**How:** `RuleMethodResolver` maps rule names to Rails methods via `@method:` annotation, snake_case convention, or prefix stripping. An instance is created, the method is called, and `ensures` assignments are verified on the reloaded instance.

### 14. Rule Execution Tests (`:rule_execution`)

Full `given/when/then` rule execution is tested against real Rails models.

**How:** The rule's `when` clause establishes precondition state via a FactoryBot instance (using `@trait:` or convention). The rule method is called. All `requires` and `ensures` clauses are verified.

### 15. For-Loop Postcondition Tests (`:for_loop`)

`for x in xs: ensures P(x)` postconditions are verified on real data.

**How:** A collection is built from a FactoryBot association, the rule method is called, and postconditions are verified on each member of the collection.

---

## What It Does NOT Test

### Cross-Spec Interactions

Each `.allium` spec is tested in isolation. External entities are taken at face value.

### Database Schema Conformance

The verifier does not compare entity field declarations against the actual database schema. Type mismatches will only surface as runtime errors.

### Authorization and Multi-Tenancy

`acts_as_tenant :account` and CanCan ability checks are not part of the Allium spec language. The verifier sets `ActsAsTenant.current_tenant` to enable model creation but does not test access control.

### Controller/API Layer

Allium specs describe model-level behavior. HTTP status codes, Turbo Stream responses, API serialization, route existence — none of these are tested.

### Concurrency and Race Conditions

Tests run sequentially within a single rolled-back database transaction.

### External Service Integration

Real external APIs (Stripe, OAuth providers, SMTP) are not called.

### Performance and Scalability

Query performance, N+1 queries, memory usage, rate limiting — not tested.

### UI/View Layer

HTML rendering, Stimulus controllers, Turbo Frames, CSS — not tested.

---

## How Allium Specs Map to Tests

| Allium Construct | What the Runner Tests |
|---|---|
| `config { key: Type = value }` | Verifies value exists and is parseable |
| `enum Name { a \| b \| c }` | Verifies values match Rails enum (or non-empty fallback) |
| `entity Name { field: Type }` | Generates random field data for derived value tests |
| `external entity Name { ... }` | Skipped entirely |
| `derived field: expression` | Type check + oracle comparison against Rails method |
| `relationship: Entity for this entity` | Verifies association exists on Rails model |
| `projection_name: rel with cond = val` | Verifies scope/method exists on Rails model |
| `rule Validate* { require ... }` | Negative + positive validation tests |
| `rule Action { when/ensures }` | State machine, postcondition, rule execution tests |
| `invariant name { condition }` | Verified to hold on random FactoryBot instances |
| `let binding = expression` | Evaluated in sequence on real model data |

---

## Pipeline Internals

### Pipeline

```
.allium file
    → Lexer (tokenizes)
    → Parser (builds AST)
    → AnnotationParser (extracts @key: hints from comments)
    → TestExtractor (extracts testable constructs)
    → ValidationClassifier (classifies require patterns from Validate* rules)
    → StateMachineExtractor (builds transition graph)
    → InvariantExtractor (regex extraction of invariant blocks)
    → RuleMethodResolver (maps rule names → Rails methods)
    → PropCheckGenerators (builds generators from entity field types)
    → Runner (evaluates all test types)
    → Results (pass/fail/error/skip)
```

### What the Interpreter Evaluates

| AST Node | Behavior |
|---|---|
| `IntegerLiteral`, `DecimalLiteral`, `StringLiteral` | Returns the literal value |
| `BooleanLiteral` | Returns `true` or `false` |
| `NullLiteral` | Returns `nil` |
| `NowLiteral` | Returns `Time.now` |
| `IdentifierExpr` | Looks up field in the entity data hash |
| `FieldAccess` | Dot-access on nested hashes |
| `ConfigRef` | Looks up value in the config hash |
| `BinaryOp` | Arithmetic, comparison, logical operations |
| `UnaryOp` | `not` |
| `InExpr` | Membership check |
| `ExistsExpr` | Nil check |
| `ConditionalExpr` | If/else branching |
| `DurationExpr` | Converts to seconds via multiplier |
| `MethodCall` | Delegates to method on evaluated object |

### Generator Strategy

| Allium Type | PropCheck Generator |
|---|---|
| `String` | Random ASCII strings |
| `Email` | Random ASCII strings |
| `Integer` | Integers in a reasonable range |
| `Decimal` | Floats |
| `Boolean` | `true` or `false` |
| `Timestamp` | Random `Time` objects |
| `Duration` | Random durations in seconds |
| `JSON` | Empty hash `{}` |
| `List<T>` | Arrays of generator for `T` |
| Union type | One-of from the enum values |
| Optional | Value or `nil` |
| Reference | Empty hash (external entity stub) |

---

## Running the Verifier

```bash
# Run all specs in spec/allium/
bundle exec allium-verify

# Run a single spec
bundle exec allium-verify spec/allium/email-integration.allium

# More iterations for higher confidence
bundle exec allium-verify --iterations 500

# Reproducible run with fixed seed
bundle exec allium-verify --seed 42

# Verbose output (per-test progress on stderr)
bundle exec allium-verify --verbose

# Output formats
bundle exec allium-verify --format progress       # dots (default)
bundle exec allium-verify --format documentation  # one line per test
bundle exec allium-verify --format summary        # failures at end only
```

---

## Annotations Reference

Annotations are comments beginning with `@key:` that provide mapping hints. They can appear inline (trailing) or on the preceding line.

| Annotation | Placement | Purpose | Example |
|---|---|---|---|
| `@rails: name` | Fields, derived values, relationships, projections | Override the Rails method/association/scope name | `-- @rails: token_expired?` |
| `@model: Class` | Entity declarations | Override the Rails model class name | `-- @model: UserIdentity` |
| `@validates: Entity` | `rule Validate*` declaration | Map validation rule to a specific entity | `-- @validates: AddonPrice` |
| `@transition: from -> to` | Rule declaration | Declare explicit state transition | `-- @transition: pending -> processing` |
| `@transition: * -> state` | Rule declaration | Wildcard: from any state | `-- @transition: * -> error` |
| `@unique: scope` | `require` line | Declare uniqueness constraint | `-- @unique: account,user` |
| `@unique: global` | `require` line | Declare global uniqueness | `-- @unique: global` |
| `@implies: field=value` | `require` line | Conditional context for `implies` | `-- @implies: provider_type=smtp` |
| `@method: name` | Rule declaration | Map rule name to Rails method | `-- @method: record_failure!` |
| `@trait: name` | Rule `when` clause | FactoryBot trait for precondition | `-- @trait: :active` |
| `@factory: name` | Rule `given` | Override factory for a given param | `-- @factory: active_subscription` |

### Why Annotations Are Needed

Without annotations, the parser loses information for three patterns:

1. **`implies` keyword** — not a parser keyword, so `require A = B implies C exists` captures only `A = B`. With `@implies: A=B`, the classifier knows to test `C` only when `A` equals `B`.

2. **`unique` / `unique within`** — not parser keywords. With `@unique: scope1,scope2`, the runner creates duplicate records scoped appropriately.

3. **`then { set ... }`** — `then` and `set` aren't parser keywords; state transitions are extracted via regex fallback. With `@transition: from -> to`, the transition is declared explicitly.

### Usage Example

```allium
-- @validates: EmailProviderIntegration
rule ValidateEmailProvider {
    require provider_type exists
    require email_address exists
    require provider_type in [smtp, gmail, outlook, platform_hosted]
    require provider_type unique within [account, user]  -- @unique: account,user
    require provider_type = smtp implies smtp_host exists -- @implies: provider_type=smtp
}

-- @transition: pending -> processing
rule ProcessInboundEmail { ... }

-- @transition: processing -> completed
rule CompleteInboundEmail { ... }

-- @transition: * -> error
rule MarkError { ... }
```

---

## Troubleshooting

### "Oracle mismatch: spec=X vs rails=Y"

The spec expression evaluates to a different value than the Rails method returns. Either:
- The implementation has drifted from the spec — fix the implementation
- The spec has drifted from the implementation — update the spec
- The Interpreter can't fully evaluate the expression (association traversal, complex method calls) — add `@rails: skip` to suppress the oracle test for this field

### "Property failed N/M times (seed: 12345)"

The failure message includes the RNG seed. Re-run with that seed to reproduce:

```bash
bundle exec allium-verify --seed 12345 spec/allium/file.allium
```

Then examine the "Failed on:" output to understand which generated values caused the failure.

### Runner fails with "parse error"

The Allium lexer/parser may not support a language construct used in the spec. Check `lib/allium/lexer.rb` and `lib/allium/parser.rb` for supported syntax. Complex `ensures` bodies and `then { set ... }` blocks are not fully parsed — use `@transition:` and `@method:` annotations as workarounds.

### "PropCheck::Errors::FailureFound"

PropCheck automatically shrinks to the minimal failing input. The shrunk input is shown in "Failed on:" — it's the simplest data that triggers the bug.

### Tests are slow

Reduce iteration counts with `--iterations`. Validation and state machine tests create real database records, so high iteration counts are slower. Use `--iterations 50` for faster feedback during development.

### State machine tests show "skipped" not "failed"

Many Rails models enforce state transitions at the service layer, not the model layer. A skip means the model accepted an illegal transition — this is reported as a warning, not a hard failure, because it may be intentional.
