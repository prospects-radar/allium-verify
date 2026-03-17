# frozen_string_literal: true

module Allium
  module AST
    # Top-level module containing all AST node definitions.
    # Each node is a frozen value object using Data.define.

    # ──────────────────────────────────────────────
    # Top-level document
    # ──────────────────────────────────────────────

    # Root of the AST — a complete .allium file
    Module = Data.define(:filename, :declarations)

    # ──────────────────────────────────────────────
    # Top-level declarations
    # ──────────────────────────────────────────────

    # entity EntityName { ... }
    EntityDecl = Data.define(:name, :external, :fields, :derived_values, :relationships, :projections, :line)

    # value ValueName { ... }
    ValueDecl = Data.define(:name, :fields, :derived_values, :line)

    # variant VariantName : BaseEntity { ... }
    VariantDecl = Data.define(:name, :base_entity, :fields, :derived_values, :line)

    # config { ... }
    ConfigDecl = Data.define(:entries, :line)

    # rule RuleName { ... }
    RuleDecl = Data.define(:name, :when_clause, :let_bindings, :requires_clauses, :ensures_clauses, :for_clause, :guidance, :line)

    # surface SurfaceName { ... }
    SurfaceDecl = Data.define(:name, :guarantees, :body, :line)

    # actor ActorName { ... }
    ActorDecl = Data.define(:name, :body, :line)

    # context { ... }
    ContextDecl = Data.define(:entries, :line)

    # enum EnumName { val1 | val2 | val3 }
    EnumDecl = Data.define(:name, :values, :line)

    # deferred Module.operation
    DeferredDecl = Data.define(:path, :line)

    # open_question "..."
    OpenQuestionDecl = Data.define(:text, :line)

    # use "path" as alias
    UseDecl = Data.define(:path, :alias_name, :line)

    # contract ContractName { method: (params) -> ReturnType }
    ContractDecl = Data.define(:name, :methods, :line)
    ContractMethodDecl = Data.define(:name, :params, :return_type, :line)

    # given { name: EntityType { field: value } }
    GivenDecl = Data.define(:bindings, :line)
    GivenBinding = Data.define(:name, :entity_type, :fields, :line)

    # @guidance annotation
    GuidanceAnnotation = Data.define(:text, :line)

    # @guarantee in surface
    SurfaceGuarantee = Data.define(:name, :text, :line)

    # default EntityType = { ... }
    DefaultDecl = Data.define(:entity_type, :name, :fields, :line)

    # External config: module_alias/config { ... }
    ExternalConfigDecl = Data.define(:module_alias, :entries, :line)

    # ──────────────────────────────────────────────
    # Entity members
    # ──────────────────────────────────────────────

    # A field declaration: name: Type or name: Type?
    FieldDecl = Data.define(:name, :type_expr, :optional, :line)

    # A derived value: name: expression
    DerivedValue = Data.define(:name, :expression, :line)

    # A relationship: name: EntityType for this entity_name
    RelationshipDecl = Data.define(:name, :target_entity, :foreign_key, :line)

    # A projection: name: relationship with condition
    ProjectionDecl = Data.define(:name, :source, :filter_expr, :extract_field, :line)

    # ──────────────────────────────────────────────
    # Config entries
    # ──────────────────────────────────────────────

    ConfigEntry = Data.define(:name, :type_expr, :default_value, :line)

    # ──────────────────────────────────────────────
    # Type expressions
    # ──────────────────────────────────────────────

    # Simple type: String, Integer, Boolean, etc.
    SimpleType = Data.define(:name)

    # Optional type: T?
    OptionalType = Data.define(:inner)

    # Collection type: Set<T>, List<T>, Map<K,V>
    CollectionType = Data.define(:collection_kind, :type_params)

    # Union/inline enum type: val1 | val2 | val3
    UnionType = Data.define(:members)

    # Module-qualified type: module_alias/EntityName
    QualifiedType = Data.define(:module_alias, :name)

    # ──────────────────────────────────────────────
    # Expressions
    # ──────────────────────────────────────────────

    # Literal values
    IntegerLiteral = Data.define(:value)
    DecimalLiteral = Data.define(:value)
    StringLiteral = Data.define(:value)
    BooleanLiteral = Data.define(:value)
    NullLiteral = Data.define(:dummy) { def self.instance = new(dummy: nil) }
    NowLiteral = Data.define(:dummy) { def self.instance = new(dummy: nil) }

    # Identifier reference: field_name
    IdentifierExpr = Data.define(:name)

    # Field access: entity.field or entity.field.nested
    FieldAccess = Data.define(:object, :field)

    # Binary operations: a + b, a = b, a and b, etc.
    BinaryOp = Data.define(:left, :operator, :right)

    # Unary operations: not x
    UnaryOp = Data.define(:operator, :operand)

    # In-check: field in [v1, v2, v3]
    InExpr = Data.define(:value, :collection)

    # Not-in: field not in [v1, v2]
    NotInExpr = Data.define(:value, :collection)

    # List literal: [v1, v2, v3]
    ListLiteral = Data.define(:elements)

    # Map/object literal: { key: value, ... }
    MapLiteral = Data.define(:entries)

    # Function/method call: collection.any(item => expr)
    MethodCall = Data.define(:object, :method_name, :arguments)

    # Lambda: item => item.condition
    Lambda = Data.define(:param, :body)

    # Duration literal: 24.hours, 7.days
    DurationExpr = Data.define(:amount, :unit)

    # Config reference: config.param_name
    ConfigRef = Data.define(:module_alias, :param_name)

    # Conditional: if/else
    ConditionalExpr = Data.define(:condition, :then_branch, :else_branch)

    # Exists check: exists entity
    ExistsExpr = Data.define(:target)

    # Parenthesized expression
    GroupExpr = Data.define(:expression)

    # ──────────────────────────────────────────────
    # Rule clauses
    # ──────────────────────────────────────────────

    # when: TriggerCondition
    WhenClause = Data.define(:trigger, :line)

    # let binding = expression
    LetBinding = Data.define(:name, :expression, :line)

    # requires: condition
    RequiresClause = Data.define(:condition, :line)

    # ensures: mutation
    EnsuresClause = Data.define(:mutation, :line)

    # for element in collection [with predicate]:
    ForClause = Data.define(:variable, :collection, :filter, :body, :line)

    # ──────────────────────────────────────────────
    # Triggers
    # ──────────────────────────────────────────────

    # EventName(param1, param2)
    EventTrigger = Data.define(:event_name, :params)

    # var: EntityType.field becomes value
    StateTrigger = Data.define(:variable, :entity_type, :field, :new_value)

    # var: EntityType.field transitions_to value (from a different state)
    TransitionTrigger = Data.define(:variable, :entity_type, :field, :to_value)

    # var: EntityType.created
    CreationTrigger = Data.define(:variable, :entity_type)

    # var: EntityType.field <= now (temporal)
    TemporalTrigger = Data.define(:variable, :expression)

    # var: EntityType.derived_field (derived condition)
    DerivedTrigger = Data.define(:variable, :entity_type, :field)

    # RuleName(params) (chained)
    ChainedTrigger = Data.define(:rule_name, :params)
  end
end
