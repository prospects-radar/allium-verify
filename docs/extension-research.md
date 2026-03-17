# Extending the Allium Verifier: Automatic Property Testing Against Rails Code

## Research Summary

This document explores how `bin/allium` can be extended to automatically infer and execute more property tests against real Rails code, without requiring hand-written RSpec test files.

---

## Current State

The Allium verifier already tests against real Rails code for several construct types:

| Test Type | Uses Real Rails Code? | What It Verifies |
|---|---|---|
| Config constants | No | Value exists and is parseable |
| Enum alignment | **Yes** — `model.defined_enums` | Spec enum values match Rails enum |
| Derived values | **Yes** — `FactoryBot.build` + `instance.send(method)` | Method exists, returns correct type |
| Associations | **Yes** — `reflect_on_association` | Relationship exists on model |
| Projections/Scopes | **Yes** — `respond_to?(scope)` | Scope/method exists |
| Rule trigger fields | **Yes** — `method_defined?` / column check | Field exists |
| Validation rules | **Yes** — `FactoryBot.build` + `instance.valid?` | Negative validation (invalid input rejected) |
| State machines | **Yes** — `FactoryBot.create` + transition attempt | Illegal transitions rejected |

**Key insight:** The verifier already has full Rails integration — FactoryBot, model resolution, transaction wrapping, tenant isolation. The infrastructure to test against real code is already there. The gap is in _what_ gets tested, not _whether_ it can talk to Rails.

---

## What the Parser Already Captures (AST)

```
RuleDecl:
  name, when_clause, let_bindings[], requires_clauses[], ensures_clauses[], for_clause, line

WhenClause → trigger (StateTrigger | DerivedTrigger | expression)
LetBinding → name, expression
RequiresClause → condition (expression)
EnsuresClause → mutation (expression — partially parsed, skips complex blocks)
ForClause → variable, collection, filter, body
```

**What the parser does NOT capture:**
- `invariant` blocks (no AST node exists)
- Complex `ensures` bodies (skipped after first expression)
- `then { set ... }` blocks (extracted via regex fallback)
- `given` parameter declarations (not in AST)
- `deferred` declarations

---

## Extension Opportunities (Ordered by Feasibility)

### Tier 1: Low-Hanging Fruit (Parser Already Has the AST)

#### 1A. Derived Value Oracle Comparison

**Current:** Verifier checks that `model.method` returns the _correct type_ (boolean/numeric).
**Extension:** Also check that the return value _matches the spec's expression_.

The infrastructure for this already exists in two halves:
- `Interpreter` can evaluate the expression against a data hash
- `ContractVerifier.instance_to_entity_hash` converts an AR instance to a hash

**Implementation:**
```ruby
# In run_rails_derived_value_test, after calling instance.send(method_name):
entity_hash = ContractVerifier.instance_to_entity_hash(instance, entity)
expected    = Interpreter.new(config: config, now: now).evaluate(dv.expression, entity: entity_hash)
if result != expected && !expected.nil?
  raise "#{method_name} returned #{result.inspect}, spec expects #{expected.inspect}"
end
```

**Caveats:**
- `instance_to_entity_hash` skips reference fields (associations) — derived values that traverse associations (e.g., `signals.any(...)`) won't have data
- The Interpreter can't evaluate `.any()`, `.all()` with lambdas against AR collections
- Need a "best effort" mode: compare when possible, skip when expression references unavailable data

**Complexity:** Low — ~30 lines in `runner.rb`
**Value:** HIGH — catches implementation drift for every simple derived value across all 32 specs

---

#### 1B. Positive Validation Testing

**Current:** Only tests that invalid input is rejected (negative tests).
**Extension:** Also test that valid input is accepted (positive tests).

For every `require` pattern, we already know what valid looks like:
- `:presence` → field is non-nil (factory default)
- `:inclusion` → field is one of the allowed values
- `:bound_gte` / `:bound_lte` → field is within bounds

**Implementation:**
```ruby
# After each negative validation test, add a positive counterpart:
valid_instance = FactoryBot.build(factory_name)  # factory defaults should be valid
unless valid_instance.valid?
  # Report which validations fail on a default factory build
end
```

**Complexity:** Very low — ~15 lines
**Value:** Medium — catches factory/validation mismatches

---

#### 1C. Let Binding Evaluation

**Current:** `let_bindings` are parsed into AST but never tested.
**Extension:** Evaluate let bindings in sequence, building up a context, then verify the final state.

The `Interpreter` already supports bindings:
```ruby
interp.evaluate(expr, entity: data, bindings: { var_name: value })
```

**Implementation:** For each rule with let bindings:
1. Build a FactoryBot instance
2. Convert to entity hash
3. Evaluate each let binding in order, accumulating bindings
4. Verify no evaluation errors (type mismatches, nil dereferences)

**Complexity:** Medium — ~50 lines, new test type `:let_eval`
**Value:** Medium — catches expression errors in let chains

---

### Tier 2: Medium Effort (Needs Parser Enhancement)

#### 2A. Invariant Verification

**Current:** Parser has no `InvariantDecl` AST node.
**Extension:** Parse `invariant` blocks and test them.

Invariants are simple: `condition` that must always hold. Most are implications:
```
invariant auto_deactivation {
    failure_count >= config.max_failures implies active = false
}
```

**Implementation:**
1. Add `InvariantDecl = Data.define(:name, :condition, :line)` to AST
2. Add parser rule for `invariant name { condition }`
3. In Runner: for each invariant on an entity with a Rails model:
   - Generate N random FactoryBot instances (varying relevant fields)
   - Convert to entity hash
   - Evaluate condition with Interpreter
   - If false → fail (the invariant is violated for this data point)

**Complexity:** Medium — parser change + ~40 lines in runner
**Value:** HIGH — invariants are the highest-confidence spec constructs

---

#### 2B. Ensures Postcondition Verification

**Current:** `ensures` clauses are partially parsed (first expression only, rest skipped).
**Extension:** Parse ensures fully, especially `set field = value` assignments.

Most `ensures` are one of:
- `set entity.field = expression` (field assignment)
- `Entity.created(field: value, ...)` (record creation)

**Phase 1 — Set assignments only:**
1. Parse `set target.field = expression` into `SetAssignment = Data.define(:target, :field, :expression)`
2. For rules with a `when` clause matching a state:
   - Create a FactoryBot instance in the precondition state
   - Call the rule's corresponding Rails method (needs `@rails:` annotation or convention)
   - Verify each `set` assignment holds on the reloaded instance

**Key challenge:** Mapping `rule RecordFailure` → `model.record_failure!` requires either:
- A naming convention (snake_case of rule name → method name)
- An `@rails:` annotation on the rule

**Complexity:** High — parser enhancement + method resolution + ~100 lines
**Value:** Very HIGH — this is the core of behavioral contract testing

---

#### 2C. Requires Precondition Verification (for non-Validate rules)

**Current:** Only `Validate*` rules have their `requires` tested.
**Extension:** For action rules (non-Validate), verify that the precondition holds before the action succeeds.

```allium
rule RecordFailure {
    when subscription.active = true
    requires subscription.failure_count < config.max_failures * 2
    ...
}
```

**Implementation:**
1. Create instance in precondition state
2. Call the rule method
3. If method succeeds → verify requires was satisfied
4. Create instance violating requires → call method → expect failure

**Complexity:** Medium-high — depends on method resolution (same as 2B)
**Value:** Medium — catches guard condition drift

---

### Tier 3: Ambitious (Significant Architecture)

#### 3A. Rule Execution Testing (Full Given/When/Then)

Full behavioral testing: execute a rule against a real model and verify all postconditions.

Requires:
- Method resolution: `rule Name` → `model.method_name` (annotation or convention)
- Input resolution: `given param: Type` → build FactoryBot instances for each
- Pre-state setup: `when field = value` → create instance in that state
- Post-state verification: `ensures field = value` → reload and compare

This is essentially what the hand-written property tests do, but automated.

**Complexity:** Very high
**Value:** Transformative — would make hand-written property tests obsolete

---

#### 3B. Collection/Loop Testing

For `for x in xs: requires/ensures P(x)`:
- Build collection of N items
- Verify precondition on each
- Execute rule
- Verify postcondition on each created record

**Complexity:** Very high — needs collection generation + record counting
**Value:** High for specs with bulk operations

---

## Recommended Implementation Order

```
Phase 1 (quick wins, no parser changes):
  1A. Derived value oracle comparison    [~30 lines, HIGH value]
  1B. Positive validation testing        [~15 lines, medium value]
  1C. Let binding evaluation             [~50 lines, medium value]

Phase 2 (parser enhancements):
  2A. Invariant verification             [medium effort, HIGH value]
  2B. Set-assignment postconditions      [high effort, VERY HIGH value]

Phase 3 (full behavioral):
  3A. Rule execution testing             [very high effort, transformative]
  3B. Collection loop testing            [very high effort, high value]
```

---

## Annotation Extensions Needed

| Annotation | Purpose | Example |
|---|---|---|
| `@method:` on rule | Map rule name → Rails method | `-- @method: record_failure!` |
| `@factory:` on given | Override factory for given param | `-- @factory: active_subscription` |
| `@trait:` on when | FactoryBot trait for precondition | `-- @trait: :active` |

These would allow Phase 2B and 3A to resolve methods without naming conventions.

---

## Key Architectural Decision

**Should oracle comparison be strict or best-effort?**

- **Strict:** If the Interpreter can't evaluate an expression (missing association data, unsupported method), the test fails
- **Best-effort:** Skip comparison when data is unavailable, only compare when possible

Recommendation: **Best-effort with coverage reporting.** Report which derived values were oracle-compared vs type-checked-only. This gives visibility into coverage gaps without false failures.

---

## Implementation Status

All three tiers have been implemented. The verifier now supports **16 test types** (up from 9).

### Implemented Test Types

| Test Type | Tier | Status | Module |
|---|---|---|---|
| `:derived_oracle` | 1A | **Done** | `runner.rb` — `run_derived_oracle_test` |
| `:validation_pos` | 1B | **Done** | `runner.rb` — `run_positive_validation_test` |
| `:let_eval` | 1C | **Done** | `runner.rb` — `run_let_eval_test` |
| `:invariant` | 2A | **Done** | `invariant_extractor.rb` + `runner.rb` |
| `:ensures_postcond` | 2B | **Done** | `rule_method_resolver.rb` + `runner.rb` |
| `:rule_execution` | 3A | **Done** | `runner.rb` — `run_rule_execution_test` |
| `:for_loop` | 3B | **Done** | `runner.rb` — `run_for_loop_test` |

### New Supporting Modules

| Module | Purpose |
|---|---|
| `lib/allium/invariant_extractor.rb` | Regex-based extraction of `invariant {}` blocks + expression parsing via existing parser |
| `lib/allium/rule_method_resolver.rb` | Maps rule names → Rails methods via `@method:` annotation, snake_case convention, and prefix stripping |

### Design Decisions Made

- **Best-effort oracle:** Compares spec vs Rails when possible, skips when data is unavailable (e.g., association traversal)
- **No parser changes for invariants:** Used regex extraction instead of adding `InvariantDecl` to the parser, since invariant syntax is too varied (prose, maps, lists) for a single grammar rule
- **Numeric tolerance:** Oracle comparison allows 0.001 tolerance for floating-point comparisons
- **Symbol/string normalization:** Oracle matching treats `:active` and `"active"` as equivalent
- **Transaction wrapping:** All tests that create records use `run_in_transaction` for isolation

### Coverage Numbers

From the real `.allium` specs:
- **175 invariants** extracted across all specs
- **72 parseable** as expressions (41%) — the rest are prose/taxonomy/map-style declarations
- All existing test types continue to work unchanged
