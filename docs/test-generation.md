# Allium Test Generation Framework

> Source: https://github.com/juxt/allium/blob/main/references/test-generation.md

This framework provides systematic coverage for specification validation across
functional, state, temporal, communicative, and architectural dimensions.

## Core Test Categories

### 1. Contract Tests

Verify preconditions and postconditions:

- Dedicated failure cases for each precondition
- Boundary value testing for numeric/temporal conditions
- Success cases confirming postconditions hold

### 2. State Transition Tests

Confirm valid transitions succeed while invalid ones are rejected:

- Each valid transition path verified
- Invalid transitions return appropriate errors
- Terminal states have no outbound paths

### 3. Temporal Tests

Address time-based triggers at three critical points:

- **Before deadline:** No action triggered
- **At deadline:** Trigger fires correctly
- **After deadline:** No re-firing occurs

### 4. Communication Tests

Validate notifications are triggered correctly:

- Right recipients receive notifications
- Proper template data is included
- Channel routing respects user preferences

### 5. Scenario Tests

Cover end-to-end behavioral flows:

- Happy paths from start to finish
- Edge cases at boundaries
- Error handling and recovery paths
- Concurrent trigger scenarios

### 6. Sum Type Tests

Ensure variant handling is correct:

- Type discrimination works for each variant
- Exhaustiveness of variant handling (all variants covered)
- Prevention of invalid multi-variant states
- Correct type guard behavior in conditionals

### 7. Surface Tests

Verify boundary contracts:

- Exposure of items to specified parties only
- Capabilities provided based on conditions
- Rejection of interactions missing required contributions
- Navigation between surfaces works correctly
- Party restrictions enforced
- Invariant maintenance across interactions

## Key Principle

Rules are assumed to be atomic -- a rule either completes entirely or not at all.
This requires consistency verification when multiple rules fire simultaneously on
the same entity.

## Test Generation Approach

Allium generates integration and end-to-end tests rather than unit tests. This
forces ambiguities into the open before developers write code, ensuring behavioral
coverage at the domain level rather than implementation level.
