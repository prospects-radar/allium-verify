# frozen_string_literal: true

module Allium
  # Extracts inline and preceding-line annotations from .allium source text.
  #
  # Annotations are Allium comments that begin with @key: and provide mapping
  # hints for the contract verifier.  They can appear:
  #
  #   (a) On the same line as the element they annotate (trailing):
  #         instances: ActionInstance for this action_rule  -- @rails: action_instances
  #
  #   (b) On the line immediately preceding the element they annotate:
  #         -- @rails: enabled?
  #         active: enabled = true
  #
  # Supported annotation keys
  # ─────────────────────────
  #   @rails: name       Override the Rails method / association / scope name used
  #                      when verifying derived values, relationships, and projections.
  #
  #   @model: Class      Override the Rails model class resolved for an entity.
  #                      Useful when the spec entity name differs from the model name.
  #
  #   @validates: Entity Map a Validate* rule to the entity it validates.
  #                      Used when the rule name doesn't match the entity name directly.
  #                      Example:
  #                        -- @validates: AddonPrice
  #                        rule ValidateAddonPricing { ... }
  #
  #   @transition: from -> to
  #                      Explicitly declare the state transition for a rule.
  #                      Replaces text-based regex extraction with reliable AST data.
  #                      The field is inferred from the entity's enum fields.
  #                      Example:
  #                        -- @transition: pending -> processing
  #                        rule ProcessInboundEmail { ... }
  #                      Wildcard from (*) means "from any state":
  #                        -- @transition: * -> error
  #                        rule MarkError { ... }
  #
  #   @unique: scope     On a `require` line, declares that the parser-dropped
  #                      `unique` or `unique within [...]` pattern should be tested.
  #                      Value is the uniqueness scope (comma-separated fields) or
  #                      "global" for unscoped uniqueness.
  #                      Example:
  #                        require provider_type unique within [account, user]  -- @unique: account,user
  #                        require stripe_price_id unique                       -- @unique: global
  #
  #   @implies: field=value
  #                      On a `require` line, declares the conditional context that
  #                      `implies` would have provided. The require is only tested
  #                      when the specified field has the specified value.
  #                      Example:
  #                        require provider_type = smtp implies smtp_host exists  -- @implies: provider_type=smtp
  #
  #   @entity: EntityName
  #                      Override the primary entity for a rule whose when-clause
  #                      trigger cannot be resolved automatically (e.g. UserAction
  #                      triggers like `when: FollowProspect(user, prospect, ...)`).
  #                      Maps the rule to the named entity's Rails model + factory.
  #                      Example:
  #                        -- @entity: Prospect
  #                        rule FollowProspect { ... }
  #
  #   @method: method_name
  #                      Map a rule to a specific Rails model method.  Combined with
  #                      @entity this allows any rule to be execution-tested.
  #                      Example:
  #                        -- @method: follow!
  #                        rule FollowProspect { ... }
  #
  #   @method_args: key=value,key=value
  #                      Keyword arguments to pass when invoking the rule method.
  #                      Values are auto-coerced: "true"/"false" → Boolean,
  #                      "null"/"nil" → nil, digits → Integer.
  #                      Example:
  #                        -- @method_args: skip_type=temporary
  #                        rule SkipProspect { ... }
  #
  #   @preconditions: field=value,field=FACTORY:name
  #                      Factory attribute overrides applied when building the
  #                      pre-state instance.  FACTORY: prefix creates a related
  #                      record via FactoryBot.create.
  #                      Example:
  #                        -- @preconditions: skipped=true,skip_type=temporary
  #                        rule UnskipProspect { ... }
  #                        -- @preconditions: assigned_to=FACTORY:user
  #                        rule UnassignProspect { ... }
  #
  #   @skip: reason text
  #                      Skip all tests for this rule and show the reason in
  #                      the documentation output.  The rule appears as skipped
  #                      rather than "not yet directly verifiable".
  #                      Example:
  #                        -- @skip: deferred AI callback — no direct invocation point
  #                        rule EnrichmentCompleted { ... }
  #
  #   @service: ClassName
  #                      Marks a rule as service-executed rather than model-method.
  #                      The runner instantiates the service and calls it via
  #                      BaseService action dispatch instead of invoking a model method.
  #                      Example:
  #                        -- @service: ProspectService
  #                        rule DiscoverProspectsForProduct { ... }
  #
  #   @service_action: action_name
  #                      The action to dispatch (becomes params[:action]).
  #                      Defaults to snake_case of the rule name if omitted.
  #                      Example:
  #                        -- @service_action: discover_new_prospects
  #
  #   @service_factories: specs
  #                      Ordered FactoryBot records to create for the test.
  #                      Comma-separated, processed in order.  Each spec:
  #                        name=factory_name
  #                        name=factory_name(key=val key=$ref key=a|b|c)
  #                      $references resolve to previously created records.
  #                      Pipe-delimited values become arrays.
  #                      Space-separated key=val pairs inside parentheses.
  #                      Example:
  #                        -- @service_factories: acct=account, user=user_with_account(account=$acct), prod=product(account=$acct search_terms=enterprise|software)
  #
  #   @service_tenant: $name
  #                      Set the tenant context (ActsAsTenant) from a created record.
  #                      Example:
  #                        -- @service_tenant: $acct
  #
  #   @service_user: $name
  #                      Set Current.current_user from a created record.
  #                      Example:
  #                        -- @service_user: $user
  #
  #   @service_params: key=value,key=value
  #                      Extra params to pass to the service.  Supports dotted
  #                      keys for nested hashes and $name.attr interpolation.
  #                      Example:
  #                        -- @service_params: product_id=$prod.id,data.company_name=Test Corp
  #
  # Returns
  # ───────
  #   { line_number (Integer) => { "rails" => "name", ... } }
  #
  module AnnotationParser
    PATTERN = /--\s*@(\w+):\s*(\S.*?)(?:\s*(?:--|$))/.freeze

    def self.parse(source)
      annotations = {}

      source.each_line.with_index(1) do |line, lineno|
        line.scan(PATTERN) do |key, value|
          annotations[lineno] ||= {}
          annotations[lineno][key.downcase] = value.strip
        end
      end

      annotations
    end

    # Look up an annotation key for a given source line.
    # Checks the element's own line first (trailing inline annotation), then
    # scans up to 10 preceding lines to support multi-annotation blocks like:
    #
    #   -- @entity: Prospect
    #   -- @method: follow!
    #   -- @preconditions: skipped=false
    #   rule FollowProspect { ... }
    #
    def self.lookup(annotations, line, key)
      return nil unless line
      return annotations[line][key] if annotations.dig(line, key)

      # Walk backwards through preceding comment-annotation lines
      1.upto(10) do |offset|
        candidate_line = line - offset
        val = annotations.dig(candidate_line, key)
        return val if val
        # Stop if the line before has no annotations at all — it's not a
        # contiguous annotation block (avoid picking up annotations from
        # unrelated elements further up the file).
        break if annotations[candidate_line].nil?
      end

      nil
    end
  end
end
