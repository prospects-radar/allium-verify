# Allium Language Reference

> Source: https://github.com/juxt/allium/blob/main/references/language-reference.md

## Top-Level Declaration Types

### Entity Declarations

**Internal Entity:**

```
entity EntityName {
    field1: Type
    field2: Type

    relationship: RelatedEntity for this entity_name
    plural_relationship: RelatedEntity for this entity_name

    projection_name: relationship with condition = value
    derived_name: computed_expression
}
```

**External Entity:**

```
external entity EntityName {
    field1: Type
    field2: Type
}
```

### Value Type Declarations

```
value ValueName {
    field1: Type
    field2: Type

    derived_name: computed_expression
}
```

### Sum Type Declarations

**Base entity with discriminator:**

```
entity BaseEntity {
    field1: Type
    discriminator_field: VariantA | VariantB | VariantC
}
```

**Variant declarations:**

```
variant VariantA : BaseEntity {
    variant_specific_field: Type
}

variant VariantB : BaseEntity {
    other_field: Type
}
```

### Enumeration Declarations

**Inline enum (lowercase values):**

```
status: pending | active | completed | cancelled
```

**Named enum:**

```
enum EnumName { value1 | value2 | value3 }
```

### Rule Declarations

```
rule RuleName {
    when: TriggerCondition

    let binding1 = expression

    requires: Precondition1
    requires: Precondition2

    let binding2 = expression

    ensures: Postcondition1
    ensures: Postcondition2
}
```

**With iteration:**

```
rule RuleName {
    when: TriggerCondition
    for element in collection with filter_condition:
        let binding = expression
        requires: Precondition
        ensures: Postcondition
}
```

### Config Declaration

```
config {
    parameter_name: Type = default_value
    another_param: Type = default_value
}
```

**External config assignment:**

```
module_alias/config {
    parameter_name: value
}
```

### Default Declaration

```
default EntityType = { field: value, field2: value }

default EntityType name = {
    field: value,
    inherits_from: other_default
}
```

### Context Declaration

```
context {
    binding_name: EntityType
    another_binding: AnotherType
}
```

### Deferred Specification

```
deferred ModuleName.operation_name
deferred ModuleName.another_operation
```

### Open Question Declaration

```
open_question "Question text describing unresolved decision"
```

### Module Import

```
use "github.com/org/spec-name/hash" as alias
use "./relative/path.allium" as alias
```

### Surface Declaration

```
surface SurfaceName {
    for actor_var: ActorType [with predicate]

    context entity_var: EntityType [with predicate]

    let binding = expression

    exposes:
        entity_var.field [when condition]
        for item in collection:
            item.field [when condition]

    requires:
        contribution_name [when condition]

    provides:
        TriggerName(actor_var, entity_var) [when condition]
        for item in collection:
            TriggerName(actor_var, item) [when condition]

    invariant: ConstraintName
        -- description text

    guidance:
        -- non-normative advice

    related:
        OtherSurface(entity_var.relationship) [when condition]
        for item in collection:
            OtherSurface(item.relationship) [when condition]
}
```

### Actor Declaration

```
actor ActorName {
    identified_by: entity_reference
}

actor ActorName {
    identified_by: EntityType with field = value
}
```

## Field Types and Type System

### Primitive Types

| Type        | Purpose                                 |
| ----------- | --------------------------------------- |
| `String`    | Text data                               |
| `Integer`   | Whole numbers                           |
| `Decimal`   | Fractional numbers (money, percentages) |
| `Boolean`   | true/false values                       |
| `Timestamp` | Point in time                           |
| `Duration`  | Length of time                          |
| `Email`     | Email address (validated)               |
| `URL`       | Web address (validated)                 |

### Compound Types

```
Set<T>              -- Unordered unique collection
List<T>             -- Ordered collection
T?                  -- Optional (may be null)
Type1 | Type2       -- Union/sum type (inline enum)
```

### Type Checking Syntax

```
requires: field = null         -- field is absent
requires: field != null        -- field has value
requires: field in [v1, v2]    -- membership in list
```

### Entity and Value References

```
field: EntityName
field: ValueName
field: module_alias/EntityName
```

## Expression Language

### Navigation

```
entity.field
entity.relationship
entity.relationship.field
entity.relationship.field.nested_field
module_alias/EntityName.field
```

### Join Lookups

```
let entity = JoinEntity{field1, field2}
requires: exists JoinEntity{field1, field2}
```

### Collection Operations

**Counting and membership:**

```
collection.count
element in collection
element not in collection
```

**Filtering:**

```
relationship with status = value
relationship with status in [val1, val2]
relationship with field > value and other = val2
```

**Iteration:**

```
for element in collection:
    -- body

for element in collection with predicate:
    -- body

collection.each(item => item.field = new_value)
```

**Aggregation:**

```
collection.any(item => item.field = value)
collection.all(item => item.condition)
collection.first
collection.last
```

**Set mutation:**

```
set.add(element)
set.remove(element)
```

### Comparison Operations

```
field = value               -- equality
field != value              -- inequality
field > value               -- greater than
field < value               -- less than
field >= value              -- greater or equal
field <= value              -- less or equal
field in [v1, v2, v3]       -- membership
```

### Arithmetic Operations

```
number + number
number - number
number * number
number / number
timestamp + duration
timestamp - timestamp
timestamp - duration
duration + duration
```

### Boolean Operations

```
condition1 and condition2
condition1 or condition2
not condition
not (condition1 or condition2)
```

### Existence Checking

```
exists entity
exists JoinEntity{field1, field2}
not exists entity
not exists JoinEntity{field1, field2}
```

### Projection Extraction

```
relationships with status = confirmed -> field_name
confirmations with status = confirmed -> entity.nested_field
```

### Conditional Expressions

```
if condition:
    statement1
    statement2
else:
    statement3
    statement4
```

## Trigger Types and Syntax

### External Stimulus

```
when: EventName(param1, param2, param3)
when: EventName(param1, param2, optional_param?)
```

### State Transition

```
when: var: EntityType.field becomes value
when: var: EntityType.status becomes active
```

### Entity Creation

```
when: var: EntityType.created
when: batch: DigestBatch.created
```

### Temporal Condition

```
when: var: EntityType.field <= now
when: var: EntityType.field + duration <= now
when: var: EntityType.relationship.field - duration <= now
```

### Derived Condition

```
when: var: EntityType.derived_field
when: var: EntityType.is_valid
```

### Chained from Rule

```
when: RuleName(param1, param2)
```

## Clause Types and Syntax

### When Clause

```
when: TriggerCondition
```

### For Clause (Rule-Level Iteration)

```
for element in collection:
    -- requires and ensures clauses follow

for element in collection with predicate:
    -- requires and ensures clauses follow
```

### Let Clause (Local Bindings)

```
let binding = expression
let binding = entity.field + entity.other_field
let binding = Entity{field1, field2}
let binding = collection with status = pending -> field_name
```

**Discard bindings:**

```
let _ = unused_value
when: Event(_, second_param)
```

### Requires Clause (Preconditions)

```
requires: condition
requires: field = value and other_field != null
requires: collection.any(item => item.condition)
requires: not circular_reference
requires: element in collection
```

### Ensures Clause (Postconditions)

**State mutation:**

```
ensures: entity.field = new_value
ensures: entity.status = completed
```

**Entity creation:**

```
ensures: EntityType.created(
    field: value,
    relationship: other_entity,
    list_field: [item1, item2]
)
```

**Bulk entity creation within ensures:**

```
ensures:
    let created_entity = EntityType.created(...)
    for item in collection:
        RelatedEntity.created(parent: created_entity, ...)
```

**Entity removal:**

```
ensures: not exists entity
ensures: not exists JoinEntity{field1, field2}
ensures:
    for item in collection:
        not exists item
```

**Bulk updates:**

```
ensures: collection.each(item => item.status = cancelled)
```

**Communications:**

```
ensures: Notification.sent(
    to: recipients,
    channel: slack,
    template: template_name,
    data: { field: value }
)

ensures: Email.sent(
    to: email_address,
    template: template_name,
    data: { field: value }
)

ensures: CalendarInvite.created(
    attendees: [person1, person2],
    time: timestamp,
    duration: duration_value
)

ensures: NotificationTrigger(
    recipient: entity,
    about: topic,
    with: { context_field: value }
)
```

**Conditional outcomes:**

```
ensures:
    if condition:
        entity.field = value1
        OtherEntity.created(...)
    else:
        entity.field = value2
```

## Surface Syntax Details

### For Clause (Actor Specification)

```
for actor_var: ActorType
for actor_var: ActorType with field = value
for actor_var: ActorType with relationship.field = value
```

### Context Clause (Parametric Scope)

```
context entity_var: EntityType
context entity_var: EntityType with field = value
```

### Exposes Clause

```
exposes:
    entity.field
    entity.nested.field
    entity.relationship.field [when condition]
    for item in collection:
        item.field [when condition]
```

### Requires Clause (Contributions)

```
requires:
    contribution_name [when condition]
    another_requirement [when condition]
```

### Provides Clause (Capabilities)

```
provides:
    EventName(actor, context_entity) [when condition]
    EventName(actor, context_entity, param) [when condition]
    for item in collection:
        EventName(actor, item) [when condition]
```

### Invariant Clause

```
invariant: ConstraintName
    -- Description of the constraint
```

### Guidance Clause

```
guidance:
    -- Non-normative implementation advice
```

### Related Clause (Navigation)

```
related:
    OtherSurface(entity.relationship)
    OtherSurface(entity.relationship) [when condition]
    for item in collection:
        OtherSurface(item.relationship) [when condition]
```

## Relationships Syntax

### One-to-One

```
singular_name: RelatedEntity for this entity_name
```

### One-to-Many

```
plural_name: RelatedEntity for this entity_name
```

## Projections Syntax

### Simple Filter

```
projection_name: relationship with status = value
```

### Multiple Conditions

```
projection_name: relationship with status = pending and created_at > cutoff
```

### With Field Extraction

```
projection_name: relationship with status = confirmed -> extracted_field
```

## Derived Values Syntax

```
is_valid: boolean_expression
has_expired: timestamp_field <= now
time_remaining: deadline_field - now
count_ready: related_items with condition = value -> count
```

## Temporal Duration Syntax

```
24.hours
7.days
15.minutes
1.hour
30.seconds
```

Duration values can be used in arithmetic operations with timestamps.

## Module System Syntax

### Local Import

```
use "./path/to/spec.allium" as alias
use "./other.allium" as other_alias
```

### Remote Import

```
use "github.com/organization/spec-name/sha256hash" as alias
use "github.com/org/another-spec/contenthash" as other
```

### External Config Reference

```
alias/config.parameter_name
oauth/config.session_duration
scheduling/config.max_slots
```

### Qualified Entity Reference

```
alias/EntityName
oauth/Session
feedback/Request
module_alias/EntityType
```

### Qualified Trigger Reference

```
when: module_alias/EventName(param1, param2)
when: oauth/SessionCreated(session)
```

### Qualified State Transition

```
when: var: module_alias/Entity.field becomes value
when: req: feedback/Request.status becomes submitted
```

## Comments

```
-- Single line comment
-- Another comment
```

Comments use double-dash prefix and extend to end of line.

## File Structure Template

```
-- Comments and use declarations

------------------------------------------------------------
-- Context
------------------------------------------------------------

context { ... }

------------------------------------------------------------
-- External Entities
------------------------------------------------------------

external entity Name { ... }

------------------------------------------------------------
-- Value Types
------------------------------------------------------------

value Name { ... }

------------------------------------------------------------
-- Entities and Variants
------------------------------------------------------------

entity Name { ... }
variant Variant : Base { ... }

------------------------------------------------------------
-- Config
------------------------------------------------------------

config { ... }

------------------------------------------------------------
-- Defaults
------------------------------------------------------------

default EntityType = { ... }

------------------------------------------------------------
-- Rules
------------------------------------------------------------

rule Name { ... }

------------------------------------------------------------
-- Actor Declarations
------------------------------------------------------------

actor Name { identified_by: ... }

------------------------------------------------------------
-- Surfaces
------------------------------------------------------------

surface Name { ... }

------------------------------------------------------------
-- Deferred Specifications
------------------------------------------------------------

deferred Module.operation

------------------------------------------------------------
-- Open Questions
------------------------------------------------------------

open_question "..."
```

## Key Syntax Patterns

### Type Guards in Requires

```
requires: entity.discriminator_field = VariantName
```

### Type Guards in If Expressions

```
ensures:
    if entity.kind = BranchVariant:
        -- variant-specific field access
        for child in entity.children:
            Process(child)
    else:
        -- alternate variant fields accessible
        Result.created(data: entity.data)
```

### Variant Creation

```
ensures: VariantName.created(
    inherited_field: value,
    variant_field: value
)
```

### Collection Filtering with Multiple Conditions

```
entity.relationships with status = pending and priority > 5 and assigned = false
```

### Lambda Expressions (Always Explicit)

```
collection.any(item => item.field = value)
collection.all(item => item.condition)
collection.each(item => item.status = new_status)
```
