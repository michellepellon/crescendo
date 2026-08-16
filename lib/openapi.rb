# ABOUTME: Generates the OpenAPI 3.1 description and the RFC 9264 linkset served at /.well-known/api-catalog.
# ABOUTME: Fields come from Store, Clinic and Org, errors from Problem, so the description cannot drift from the code.

# frozen_string_literal: true

require 'json'

require_relative 'clinic'
require_relative 'idempotency'
require_relative 'identity'
require_relative 'org'
require_relative 'password'
require_relative 'problem'
require_relative 'store'

# The API description is generated, not written.
#
# A hand-maintained YAML file is a second statement of the same facts, and the
# two diverge the first week someone is in a hurry. Everything here that *can*
# be read off the code is read off the code: the field list comes from
# Store::CLINIC_COLUMNS, the writable subset and every pattern and bound come
# from Clinic, the organization field lists come from Org::UNIT_COLUMNS,
# Org::TYPE_COLUMNS and Org::PLACEMENT_COLUMNS, and the error catalogue comes
# from Problem::TYPES. What remains hand-written is prose -- summaries,
# descriptions, the reasons behind a header -- which is the part that has no
# machine-readable source.
#
# The routes themselves are the one thing Roda cannot be asked for: it compiles
# its routing into a block and keeps no table. That gap is closed from the other
# side, by a test that drives every documented operation against the real app.
module OpenAPI
  SPEC_VERSION = '3.1.0'

  MEDIA_JSON        = 'application/json'
  MEDIA_MERGE_PATCH = 'application/merge-patch+json'
  MEDIA_LINKSET     = 'application/linkset+json'

  # Which members a client may send is Clinic's decision, not ours.
  SERVER_OWNED = Clinic::SERVER_KEYS

  # The members Clinic.validate reports as 'is required'. There is no constant
  # in Clinic to read this off, so it is stated here and pinned by a test that
  # drops each one from a valid body and demands an error at that pointer.
  WRITE_REQUIRED = %i[
    name status capacity time_zone
    addr_line1 addr_locality addr_region addr_postal_code phone
  ].freeze

  # The org unit columns a client never sends. Subtracted from Org::UNIT_COLUMNS
  # rather than listed positively, so a column added to the tree lands in the
  # input document unless somebody decides otherwise -- the loud direction.
  #
  # `path` and `depth` are here because they are a derived cache of
  # org_placements with exactly one writer, and `is_root` because rootness is a
  # property of the type rather than a claim a client gets to make.
  ORG_UNIT_SERVER_OWNED = %i[id path depth is_root retired_at created_at updated_at version].freeze

  # The two structural members. Settable at creation, and after that only by
  # POST /org-units/{id}/move, which is what keeps parent_id single-writer.
  # Subtracting them from the input set is how the merge patch document is
  # derived rather than retyped.
  ORG_UNIT_STRUCTURAL = %i[unit_type parent_id].freeze

  # The members validate_org_unit in api.rb reports as 'is required'. As with
  # WRITE_REQUIRED there is no constant to read this off, so it is stated here
  # and left to the drift suite to keep honest. parent_id is deliberately absent:
  # whether a unit needs one is org_unit_types.requires_parent, which is data.
  ORG_UNIT_WRITE_REQUIRED = %i[unit_type name].freeze

  # A placement's opening date travels with the create and the move bodies even
  # though it is not a column of org_units, because the placement and the unit
  # are written in one transaction and a client that could not date the opening
  # placement would have to accept "today" for a move entered after the fact.
  ORG_PLACEMENT_INPUT = %i[effective_from].freeze

  module_function

  # ---------------------------------------------------------------------------
  # Field descriptors
  #
  # A descriptor per column, keyed by the column name. It is a lookup table, not
  # a field list: the list comes from Store, and a column with no descriptor
  # here raises rather than being quietly dropped. Shipping a description that
  # omits a field a client can send is worse than not shipping one, so the
  # failure is loud and lands on the test suite before it lands on a client.
  # ---------------------------------------------------------------------------

  # Translates a Ruby anchored regexp into a JSON Schema pattern. ECMA-262 has
  # no \A/\z, and ^/$ are line anchors there rather than string anchors, but
  # every consumer treats a fully anchored pattern the same way. Anything not
  # anchored at both ends cannot be translated safely, so it raises.
  def pattern(regexp)
    source = regexp.source
    unless source.start_with?('\A') && source.end_with?('\z')
      raise ArgumentError, "#{regexp.inspect} is not anchored; it cannot become a JSON Schema pattern"
    end

    "^#{source.delete_prefix('\A').delete_suffix('\z')}$"
  end

  def clinic_fields
    {
      id: {
        nullable: false,
        schema: {
          'type' => 'string', 'format' => 'uuid', 'readOnly' => true,
          'description' => 'Server-assigned UUIDv7. Time-ordered, which is what lets the identifier double ' \
                           'as the pagination cursor.'
        }
      },
      name: {
        nullable: false,
        schema: {
          'type' => 'string', 'minLength' => 1, 'maxLength' => Clinic::NAME_MAX,
          'description' => 'Display name. Measured after trimming, so leading and trailing whitespace ' \
                           'cannot be used to pad it past the limit.'
        }
      },
      status: {
        nullable: false,
        schema: {
          'type' => 'string',
          'description' => 'A code from /v1/clinic-statuses. The set is reference data rather than an ' \
                           'enum in this document, because a new status arrives as a row and must not ' \
                           'require a client release. A retired status stays readable on clinics that ' \
                           'already reference it, but may not be newly assigned.'
        }
      },
      npi: {
        nullable: true,
        schema: {
          'type' => 'string', 'pattern' => pattern(Clinic::NPI_RE),
          'description' => 'National Provider Identifier. Ten digits whose last is the Luhn check digit ' \
                           'over "80840" plus the first nine, which this API verifies.'
        }
      },
      cost_center: {
        nullable: true,
        schema: { 'type' => 'string', 'minLength' => 1, 'description' => 'Finance cost centre code. Opaque here.' }
      },
      capacity: {
        nullable: false,
        schema: {
          'type' => 'integer',
          'minimum' => Clinic::CAPACITY_RANGE.min, 'maximum' => Clinic::CAPACITY_RANGE.max,
          'description' => 'Licensed client capacity. A whole number: a decimal is rejected rather than ' \
                           'rounded, because a client sending one has a different model of the field.'
        }
      },
      time_zone: {
        nullable: false,
        schema: {
          'type' => 'string', 'example' => 'America/Chicago',
          'description' => 'IANA time zone name, validated against the system tz database. Never an ' \
                           'offset and never an abbreviation: an offset is a snapshot of one instant, ' \
                           'and "CST" is wrong two thirds of the year.'
        }
      },
      addr_line1: {
        nullable: false,
        schema: { 'type' => 'string', 'minLength' => 1, 'description' => 'Street address, first line.' }
      },
      addr_line2: {
        nullable: true,
        schema: { 'type' => 'string', 'minLength' => 1, 'description' => 'Suite or unit. Omit it rather than sending a blank string.' }
      },
      addr_locality: {
        nullable: false,
        schema: { 'type' => 'string', 'minLength' => 1, 'description' => 'City or town.' }
      },
      addr_region: {
        nullable: false,
        schema: { 'type' => 'string', 'minLength' => 1, 'description' => 'State or province.' }
      },
      addr_postal_code: {
        nullable: false,
        schema: {
          'type' => 'string', 'minLength' => 1,
          'description' => 'Postal code. When addr_country is ' \
                           "#{Clinic::DEFAULT_COUNTRY} it must match #{Clinic::US_POSTAL_RE.source} " \
                           '(12345 or 12345-6789); for every other country it is accepted as given, ' \
                           'because a wrong national pattern rejects valid addresses.'
        }
      },
      addr_country: {
        nullable: false,
        schema: {
          'type' => 'string', 'pattern' => pattern(Clinic::COUNTRY_RE),
          'default' => Clinic::DEFAULT_COUNTRY,
          'description' => 'ISO 3166-1 alpha-2 country code, upper case.'
        }
      },
      latitude: {
        nullable: true,
        schema: {
          'type' => 'number', 'minimum' => -90, 'maximum' => 90,
          'description' => 'Decimal degrees. Must be sent together with longitude: half a coordinate is ' \
                           'worse than none, because it still renders on a map.'
        }
      },
      longitude: {
        nullable: true,
        schema: {
          'type' => 'number', 'minimum' => -180, 'maximum' => 180,
          'description' => 'Decimal degrees. Must be sent together with latitude.'
        }
      },
      phone: {
        nullable: false,
        schema: {
          'type' => 'string', 'pattern' => pattern(Clinic::E164_RE), 'example' => '+15125550101',
          'description' => 'E.164, canonical: no spaces, dashes or parentheses. One stored form is what ' \
                           'makes matching against payroll, the EHR and the phone system work.'
        }
      },
      fax: {
        nullable: true,
        schema: {
          'type' => 'string', 'pattern' => pattern(Clinic::E164_RE),
          'description' => 'E.164, same rule as phone.'
        }
      },
      email: {
        nullable: true,
        schema: {
          'type' => 'string', 'format' => 'email', 'maxLength' => Clinic::EMAIL_MAX,
          'description' => 'Checked loosely -- one @, no whitespace, at most the SMTP path limit. The ' \
                           'only check that proves an address works is sending to it, and every short ' \
                           'strict pattern rejects deliverable addresses.'
        }
      },
      hours: {
        nullable: false,
        schema: {
          '$ref' => '#/components/schemas/ClinicHours'
        }
      },
      opened_on: {
        nullable: true,
        schema: {
          'type' => 'string', 'format' => 'date',
          'description' => 'The day the clinic opened. A date, not a timestamp: a clinic opens on a day, ' \
                           'and pretending otherwise invents a time zone question with no correct ' \
                           'answer. Required when the chosen status says requires_open_date.'
        }
      },
      closed_on: {
        nullable: true,
        schema: {
          'type' => 'string', 'format' => 'date',
          'description' => 'The day the clinic closed; never earlier than opened_on. Required when the ' \
                           'chosen status says requires_close_date.'
        }
      },
      org_unit_id: {
        nullable: true,
        schema: {
          'type' => 'string', 'format' => 'uuid', 'readOnly' => true,
          'description' => 'The market this clinic belongs to, or null while it is unplaced. Read-only ' \
                           'here: it is a cache of the currently open row in the placement record, and a ' \
                           'second writer would make that cache unreliable. Move a clinic with ' \
                           'POST /v1/clinics/{id}/move, which writes the placement and this together.'
        }
      },
      created_at: {
        nullable: false,
        schema: {
          'type' => 'string', 'format' => 'date-time', 'readOnly' => true,
          'description' => 'UTC, second precision. Unchanged by PUT: a replace that rewrote it would ' \
                           'make the resource look newly created.'
        }
      },
      updated_at: {
        nullable: false,
        schema: {
          'type' => 'string', 'format' => 'date-time', 'readOnly' => true,
          'description' => 'UTC, second precision.'
        }
      },
      version: {
        nullable: false,
        schema: {
          'type' => 'integer', 'minimum' => 1, 'readOnly' => true,
          'description' => 'Optimistic concurrency token, incremented by every write. It is also the ' \
                           'entity tag: the ETag of a clinic is this number in quotes.'
        }
      }
    }
  end

  def status_fields
    {
      code: {
        nullable: false,
        schema: {
          'type' => 'string', 'pattern' => '^[a-z][a-z_]{1,30}$',
          'description' => 'The value that goes in a clinic\'s status member.'
        }
      },
      label: {
        nullable: false,
        schema: { 'type' => 'string', 'minLength' => 1, 'description' => 'Human-readable name, for pickers and reports.' }
      },
      description: {
        nullable: true,
        schema: { 'type' => 'string', 'description' => 'What the status means, in one sentence.' }
      },
      display_order: {
        nullable: false,
        schema: {
          'type' => 'integer', 'minimum' => 0,
          'description' => 'Presentation order. Explicit, because alphabetical order of the codes is ' \
                           'meaningless to a human.'
        }
      },
      is_operational: {
        nullable: false,
        schema: { 'type' => 'boolean', 'description' => 'Is a clinic in this status serving clients right now?' }
      },
      counts_toward_capacity: {
        nullable: false,
        schema: {
          'type' => 'boolean',
          'description' => 'Does its capacity count toward network totals? Distinct from is_operational: ' \
                           'a temporarily closed clinic still holds its capacity in the plan.'
        }
      },
      requires_open_date: {
        nullable: false,
        schema: {
          'type' => 'boolean',
          'description' => 'When true, a clinic in this status must carry opened_on. This is the ' \
                           'cross-field rule expressed as data rather than as a constraint, which is ' \
                           'what lets a new status arrive without a schema change.'
        }
      },
      requires_close_date: {
        nullable: false,
        schema: { 'type' => 'boolean', 'description' => 'When true, a clinic in this status must carry closed_on.' }
      },
      retired_at: {
        nullable: true,
        schema: {
          'type' => 'string', 'format' => 'date-time',
          'description' => 'Set when the status was soft-retired. A retired status is still readable, so ' \
                           'a clinic that already references it can still be rendered, but it may not be ' \
                           'newly assigned. Retired statuses are omitted from this collection unless ' \
                           'include_retired=true.'
        }
      }
    }
  end

  # The organization tree.
  #
  # Three registries because there are three shapes and one of them is not a
  # cache of the others: org_placements is the record of where a subject sat and
  # when, and org_units.parent_id, .path and .depth are derived from it. The
  # prose below is where that distinction is explained to a client, since
  # nothing in the field list says which of two columns is the source.
  def org_unit_fields
    {
      id: {
        nullable: false,
        schema: {
          'type' => 'string', 'format' => 'uuid', 'readOnly' => true,
          'description' => 'Server-assigned UUIDv7. It is also the segment this unit contributes to its ' \
                           'own path and to every descendant\'s.'
        }
      },
      unit_type: {
        nullable: false,
        schema: {
          'type' => 'string',
          'description' => 'A code from /v1/org-unit-types. Reference data rather than an enum in this ' \
                           'document, because the set of levels is data: an operator that grows a Region ' \
                           'tier between Area and Market adds a row, not a release. The type fixes the ' \
                           'unit\'s depth, so it is chosen at creation and never changes afterwards -- a ' \
                           'unit at a different level is a different unit.'
        }
      },
      name: {
        nullable: false,
        schema: {
          'type' => 'string', 'minLength' => 1, 'maxLength' => 200,
          'description' => 'Display name, measured after trimming. Unique among live siblings: two markets ' \
                           'under one area may not share a name, but a retired one releases its name back.'
        }
      },
      code: {
        nullable: true,
        schema: {
          'type' => 'string', 'minLength' => 1,
          'description' => 'The operator\'s own short identifier for this unit, if it has one. Opaque here ' \
                           'and never used to resolve a unit; ids do that.'
        }
      },
      parent_id: {
        nullable: true,
        schema: {
          'type' => 'string', 'format' => 'uuid',
          'description' => 'The unit directly above this one, and null on the single root. Set at ' \
                           'creation, and after that written by exactly one route: ' \
                           'POST /v1/org-units/{id}/move. A patch that tries to change it is answered 422 ' \
                           'rather than applied, because a second writer of this member is a second writer ' \
                           'of the derived path cache.'
        }
      },
      path: {
        nullable: false,
        schema: {
          'type' => 'string', 'readOnly' => true,
          'example' => "#{Org::SEPARATOR}019203ff-0000-7000-8000-000000000001#{Org::SEPARATOR}" \
                       "019203ff-0000-7000-8000-000000000002#{Org::SEPARATOR}",
          'description' => 'The ancestor chain as ids, root first, with a leading and a trailing ' \
                           "\"#{Org::SEPARATOR}\". Ids and not names, so renaming a unit does not " \
                           'invalidate the path of everything beneath it; both delimiters, so a prefix ' \
                           'match cannot run one id into the next. To render a breadcrumb, split on the ' \
                           'delimiter and resolve the ids against the collection.' \
                           "\n\n" \
                           'It answers "now", not "then". A path is a current-state artifact: each edge ' \
                           'in the chain has its own validity interval, so the chain that was valid on ' \
                           'some past date is the composition of the edges valid on it, and no single ' \
                           'stored string can hold that. Historical questions go to ' \
                           '/v1/org-units/{id}/placements.'
        }
      },
      depth: {
        nullable: false,
        schema: {
          'type' => 'integer', 'minimum' => 0, 'readOnly' => true,
          'description' => 'How far below the root this unit sits, taken from its type rather than from ' \
                           'where it happens to hang. That is why a move never changes any depth, its ' \
                           'own or a descendant\'s -- only the leading segment of a path.'
        }
      },
      is_root: {
        nullable: false,
        schema: {
          'type' => 'boolean', 'readOnly' => true,
          'description' => 'True on the single unit at depth 0 and false everywhere else. There is exactly ' \
                           'one, and it is the only unit whose parent_id is null.'
        }
      },
      retired_at: {
        nullable: true,
        schema: {
          'type' => 'string', 'format' => 'date-time',
          'description' => 'Set when the unit was retired by DELETE. Retirement is not deletion: a unit ' \
                           'that has held clinics stays readable so their history keeps resolving, and a ' \
                           'retired unit is omitted from the collection unless include_retired=true.'
        }
      },
      org_unit_id: {
        nullable: true,
        schema: {
          'type' => 'string', 'format' => 'uuid', 'readOnly' => true,
          'description' => 'The market this clinic belongs to, or null while it is unplaced. Read-only ' \
                           'here: it is a cache of the currently open row in the placement record, and a ' \
                           'second writer would make that cache unreliable. Move a clinic with ' \
                           'POST /v1/clinics/{id}/move, which writes the placement and this together.'
        }
      },
      created_at: {
        nullable: false,
        schema: { 'type' => 'string', 'format' => 'date-time', 'readOnly' => true,
                  'description' => 'UTC, second precision.' }
      },
      updated_at: {
        nullable: false,
        schema: {
          'type' => 'string', 'format' => 'date-time', 'readOnly' => true,
          'description' => 'UTC, second precision. A move touches this on the unit that moved; a ' \
                           'descendant\'s path is rewritten in the same transaction, so its timestamp ' \
                           'moves too.'
        }
      },
      version: {
        nullable: false,
        schema: {
          'type' => 'integer', 'minimum' => 1, 'readOnly' => true,
          'description' => 'Optimistic concurrency token, incremented by every write. It is also the ' \
                           'entity tag: the ETag of a unit is this number in quotes.'
        }
      }
    }
  end

  def org_type_fields
    {
      code: {
        nullable: false,
        schema: {
          'type' => 'string', 'pattern' => '^[a-z][a-z_]{1,30}$',
          'description' => 'The value that goes in a unit\'s unit_type member.'
        }
      },
      label: {
        nullable: false,
        schema: { 'type' => 'string', 'minLength' => 1, 'description' => 'Human-readable name, for pickers and reports.' }
      },
      description: {
        nullable: true,
        schema: { 'type' => 'string', 'description' => 'What this level of the organization is, in one sentence.' }
      },
      display_order: {
        nullable: false,
        schema: {
          'type' => 'integer', 'minimum' => 0,
          'description' => 'Presentation order, which is also tree order for a picker: shallower types ' \
                           'sort first.'
        }
      },
      depth: {
        nullable: false,
        schema: {
          'type' => 'integer', 'minimum' => 0,
          'description' => 'The level every unit of this type sits at. Depth is a property of the type, ' \
                           'never of the placement, which is the invariant that makes a move cheap.'
        }
      },
      is_root: {
        nullable: false,
        schema: {
          'type' => 'boolean',
          'description' => 'True on exactly one type, the one at depth 0. A unit of this type takes no ' \
                           'parent and there may be only one of it.'
        }
      },
      requires_parent: {
        nullable: false,
        schema: {
          'type' => 'boolean',
          'description' => 'When true, creating a unit of this type without parent_id is a 422. True for ' \
                           'every type except the root, and expressed as data rather than as a schema ' \
                           'rule so that a new level needs no client release.'
        }
      },
      can_contain_units: {
        nullable: false,
        schema: { 'type' => 'boolean', 'description' => 'May units hang directly under a unit of this type?' }
      },
      can_contain_clinics: {
        nullable: false,
        schema: {
          'type' => 'boolean',
          'description' => 'May clinics hang directly under a unit of this type? Ask this collection ' \
                           'rather than hardcoding "market": which level holds clinics is data, and it ' \
                           'moves the day a level is added.'
        }
      },
      allows_leader: {
        nullable: false,
        schema: {
          'type' => 'boolean',
          'description' => 'May a unit of this type carry a leader? Nothing in this API reads it yet. It ' \
                           'is described because it is served, and it is served because the reference ' \
                           'table\'s shape is expensive to change once units point at it.'
        }
      },
      counts_toward_rollup: {
        nullable: false,
        schema: { 'type' => 'boolean', 'description' => 'Does this level appear as a grouping in rolled-up reporting?' }
      },
      is_scope_assignable: {
        nullable: false,
        schema: {
          'type' => 'boolean',
          'description' => 'May a user\'s access be scoped to a unit of this type? Scoped authorization ' \
                           'reads this; until it lands, nothing does.'
        }
      },
      retired_at: {
        nullable: true,
        schema: {
          'type' => 'string', 'format' => 'date-time',
          'description' => 'Set when the type was soft-retired. Units already carrying it stay readable ' \
                           'and renderable, but it may not be newly assigned. Retired types are omitted ' \
                           'from this collection unless include_retired=true.'
        }
      }
    }
  end

  def org_placement_fields
    {
      id: {
        nullable: false,
        schema: { 'type' => 'string', 'format' => 'uuid', 'readOnly' => true,
                  'description' => 'Server-assigned UUIDv7 for this assertion.' }
      },
      subject_kind: {
        nullable: false,
        schema: {
          'type' => 'string', 'example' => 'org_unit',
          'description' => 'What kind of thing was placed. Every placement reached through this route is ' \
                           'an org_unit; the same record also carries clinic placements, which are read ' \
                           'through the clinic rather than through its parent.'
        }
      },
      subject_id: {
        nullable: false,
        schema: { 'type' => 'string', 'format' => 'uuid',
                  'description' => 'The unit this assertion is about, which is the {id} in the request.' }
      },
      parent_id: {
        nullable: true,
        schema: {
          'type' => 'string', 'format' => 'uuid',
          'description' => 'The unit the subject sat under for this interval. Null only on the root\'s own ' \
                           'placement, which exists so that the root is not a special case everywhere else.'
        }
      },
      effective_from: {
        nullable: false,
        schema: {
          'type' => 'string', 'format' => 'date',
          'description' => 'The day this placement began, inclusive. A date and not a timestamp: a unit ' \
                           'moves on a day, and pretending otherwise invents a time zone question with no ' \
                           'correct answer.'
        }
      },
      effective_to: {
        nullable: true,
        schema: {
          'type' => 'string', 'format' => 'date',
          'description' => 'The day this placement ended, EXCLUSIVE, or null while it is still open. The ' \
                           'interval is half-open, [effective_from, effective_to), so a move dated the ' \
                           '1st closes the previous placement at the 1st and the 1st itself belongs to ' \
                           'the newer one. No date is ever covered twice, and asking "where did this sit ' \
                           'on date d" is one predicate with no boundary special case.'
        }
      },
      recorded_at: {
        nullable: false,
        schema: {
          'type' => 'string', 'format' => 'date-time', 'readOnly' => true,
          'description' => 'When the assertion was recorded, as opposed to when it took effect. The two ' \
                           'differ whenever a move is entered after the fact, which is the normal case.'
        }
      },
      recorded_by: {
        nullable: true,
        schema: { 'type' => 'string', 'format' => 'uuid', 'readOnly' => true,
                  'description' => 'The user who recorded it, when the request carried a session.' }
      },
      superseded_at: {
        nullable: true,
        schema: {
          'type' => 'string', 'format' => 'date-time',
          'description' => 'Set when a correction withdrew this assertion. Null means it still stands. ' \
                           'Corrections are append-with-tombstone rather than edits, so the record keeps ' \
                           'both what was believed and what it was corrected to.'
        }
      },
      superseded_by: {
        nullable: true,
        schema: {
          'type' => 'string', 'format' => 'uuid',
          'description' => 'The id of the placement that replaced this one. Always present when ' \
                           'superseded_at is.'
        }
      },
      note: {
        nullable: true,
        schema: {
          'type' => 'string',
          'description' => 'Why the correction was made. Required on a correction, because a correction ' \
                           'nobody can explain later is barely better than an overwrite.'
        }
      }
    }
  end

  CLINIC_FIELDS = clinic_fields.freeze
  STATUS_FIELDS = status_fields.freeze
  ORG_UNIT_FIELDS = org_unit_fields.freeze
  ORG_TYPE_FIELDS = org_type_fields.freeze
  ORG_PLACEMENT_FIELDS = org_placement_fields.freeze

  # A column with no descriptor is a field a client can see and cannot
  # understand. Raising is the point.
  def property_schema(column, registry)
    field = registry.fetch(column) do
      raise ArgumentError,
            "#{column} has no OpenAPI descriptor; add one to OpenAPI so the description covers every column"
    end

    field[:nullable] ? nullable(field[:schema]) : field[:schema]
  end

  # JSON Schema 2020-12, which OpenAPI 3.1 uses unmodified: null is a type, not
  # a flag. A $ref cannot take sibling keywords meaningfully, so it is wrapped
  # instead of merged.
  def nullable(schema)
    return { 'anyOf' => [schema, { 'type' => 'null' }] } unless schema.key?('type')

    schema.merge('type' => Array(schema['type']) | ['null'])
  end

  def properties_for(columns, registry)
    columns.to_h { |column| [column.to_s, property_schema(column, registry)] }
  end

  # ---------------------------------------------------------------------------
  # Schemas
  # ---------------------------------------------------------------------------

  def clinic_schema
    {
      'type' => 'object',
      'description' => 'A clinic as the API renders it. Every member is always present; an unset ' \
                       'optional member is null rather than absent, so a client can tell "not set" ' \
                       'from "not returned".',
      'required' => Store::CLINIC_COLUMNS.map(&:to_s),
      'properties' => properties_for(Store::CLINIC_COLUMNS, CLINIC_FIELDS)
    }
  end

  def clinic_input_schema
    {
      'type' => 'object',
      'description' => 'The clinic document a client sends. It is the stored representation minus the ' \
                       "members the server owns (#{SERVER_OWNED.join(', ')}); sending one of those is " \
                       'an error rather than a silently ignored field.',
      'required' => WRITE_REQUIRED.map(&:to_s),
      'additionalProperties' => false,
      'properties' => properties_for(Store::CLINIC_COLUMNS - SERVER_OWNED, CLINIC_FIELDS)
    }
  end

  # Every member nullable and none required, because that is exactly what RFC
  # 7396 means: an absent member is left alone and a null member is deleted.
  def clinic_merge_patch_schema
    {
      'type' => 'object',
      'description' => 'An RFC 7396 merge patch over a clinic. A member you omit is left alone; a member ' \
                       'set to null is deleted, which then has to survive validation -- null on a ' \
                       'required member is a 422, not a no-op. Arrays are replaced wholesale and never ' \
                       'merged, so a patch touching hours must send the whole week.',
      'additionalProperties' => false,
      'properties' => clinic_input_schema['properties'].transform_values { |schema| nullable(schema) }
    }
  end

  def clinic_hours_schema
    {
      'type' => 'array',
      'description' => 'Opening hours as local wall-clock times, one entry per day the clinic opens. A ' \
                       'day may appear at most once, and the array is replaced whole on every write.',
      'items' => {
        'type' => 'object',
        'required' => Clinic::HOURS_MEMBERS.map(&:to_s),
        'additionalProperties' => false,
        'properties' => {
          'day' => { 'type' => 'string', 'enum' => Clinic::DAYS },
          'opens' => { 'type' => 'string', 'pattern' => pattern(Clinic::CLOCK_RE), 'example' => '08:00' },
          'closes' => {
            'type' => 'string', 'pattern' => pattern(Clinic::CLOCK_RE), 'example' => '17:30',
            'description' => 'Strictly after opens. Zero-padded 24-hour clock; "8:00" is rejected.'
          }
        }
      }
    }
  end

  def clinic_status_schema
    {
      'type' => 'object',
      'description' => 'A clinic status. This is reference data, so a client renders a status picker ' \
                       'from this collection rather than hardcoding the codes shipped today.',
      'required' => (Store::STATUS_COLUMNS - %i[description retired_at]).map(&:to_s),
      'properties' => properties_for(Store::STATUS_COLUMNS, STATUS_FIELDS)
    }
  end

  # ---------------------------------------------------------------------------
  # The organization tree
  # ---------------------------------------------------------------------------

  def org_unit_schema
    {
      'type' => 'object',
      'description' => 'A unit of the organization tree -- an Organization, an Area, a Market, or whatever ' \
                       'levels /v1/org-unit-types currently lists. Every member is always present; an ' \
                       'unset optional member is null rather than absent.' \
                       "\n\n" \
                       'parent_id, path and depth are a derived cache of the unit\'s currently-open ' \
                       'placement. They exist so that "everything under this unit" is a prefix scan on ' \
                       'path rather than a recursive walk, which is the predicate scoped authorization ' \
                       'will put on every list query. They describe where the unit sits today; where it ' \
                       'sat before is a question for /v1/org-units/{id}/placements.',
      'required' => Org::UNIT_COLUMNS.map(&:to_s),
      'properties' => properties_for(Org::UNIT_COLUMNS, ORG_UNIT_FIELDS)
    }
  end

  # The create body: the unit columns a client owns, plus the placement's own
  # opening date, which belongs to the record the cache is derived from rather
  # than to the unit.
  def org_unit_input_schema
    {
      'type' => 'object',
      'description' => 'The unit to create. It is the stored representation minus the members the server ' \
                       "owns (#{ORG_UNIT_SERVER_OWNED.join(', ')}), plus effective_from, which dates the " \
                       'opening placement rather than the row.' \
                       "\n\n" \
                       'Whether parent_id is required is not a fact about this schema: it is ' \
                       'requires_parent on the chosen type. The root type refuses a parent and every ' \
                       'other type demands one, and both are answered 422. The parent must also sit ' \
                       'exactly one level above the new unit\'s type, which is the only structural ' \
                       'mistake a create can make, because depth comes from the type.',
      'required' => ORG_UNIT_WRITE_REQUIRED.map(&:to_s),
      'additionalProperties' => false,
      'properties' => properties_for(Org::UNIT_COLUMNS - ORG_UNIT_SERVER_OWNED, ORG_UNIT_FIELDS)
                      .merge(properties_for(ORG_PLACEMENT_INPUT, ORG_PLACEMENT_FIELDS))
    }
  end

  # Rename only. The structural members are subtracted rather than omitted by
  # hand, so a member that becomes structural later cannot be left patchable by
  # forgetting to delete it from a list.
  def org_unit_merge_patch_schema
    patchable = Org::UNIT_COLUMNS - ORG_UNIT_SERVER_OWNED - ORG_UNIT_STRUCTURAL

    {
      'type' => 'object',
      'description' => 'An RFC 7396 merge patch over an org unit, and a deliberately narrow one: it can ' \
                       "change #{patchable.join(' and ')} and nothing else. Sending unit_type or " \
                       'parent_id is answered 422, not applied.' \
                       "\n\n" \
                       'That is not tidiness. parent_id has exactly one writer -- ' \
                       'POST /v1/org-units/{id}/move -- and that is what makes the derived path cache ' \
                       'defensible: one route rewrites the placement, the unit and every descendant\'s ' \
                       'path prefix in a single transaction. A second writer here would be a second way ' \
                       'for the cache and its source to part company. A move is also a different act ' \
                       'from a rename: it changes who can see what once scoping lands, and it is dated, ' \
                       'while a rename is neither.' \
                       "\n\n" \
                       'A member set to null is deleted, which then has to survive validation -- null on ' \
                       'name is a 422, not a no-op.',
      'additionalProperties' => false,
      'properties' => properties_for(patchable, ORG_UNIT_FIELDS).transform_values { |schema| nullable(schema) }
    }
  end

  def org_unit_move_schema
    {
      'type' => 'object',
      'description' => 'Where a unit moves to, and from when. The new parent must sit exactly one level ' \
                       'above the unit\'s type; since depth comes from the type, no depth changes, ' \
                       'neither the unit\'s nor any descendant\'s -- only the leading segment of their ' \
                       'paths.',
      'required' => %w[parent_id],
      'additionalProperties' => false,
      'properties' => properties_for(%i[parent_id], ORG_UNIT_FIELDS)
                      .merge(properties_for(ORG_PLACEMENT_INPUT, ORG_PLACEMENT_FIELDS))
    }
  end

  def clinic_move_schema
    {
      'type' => 'object',
      'description' => 'Which unit a clinic moves under, and from when. The unit must be one whose ' \
                       'level can contain clinics -- an area cannot hold one directly, only the ' \
                       'markets under it can.',
      'required' => %w[org_unit_id],
      'additionalProperties' => false,
      'properties' => destination_property.merge(properties_for(ORG_PLACEMENT_INPUT, ORG_PLACEMENT_FIELDS))
    }
  end

  # org_unit_id described as a request member rather than a response one.
  #
  # Taking it straight from CLINIC_FIELDS carries `readOnly: true` across, and
  # in a request body readOnly means "the client must omit this" -- so the
  # generated schema said the one required member must not be sent, and a strict
  # generator would drop it. The flag is right where it came from and wrong
  # here: this route is precisely the exception that makes the column writable.
  def destination_property
    inherited = properties_for(%i[org_unit_id], CLINIC_FIELDS).fetch('org_unit_id')

    {
      'org_unit_id' => inherited.reject { |key, _| key == 'readOnly' }.merge(
        'type' => 'string',
        'description' => 'The unit to place this clinic under. It must be one whose level can contain ' \
                         'clinics -- a market, not the area above it. Null is not a value here: ' \
                         'unplacing a clinic is not an operation, because a clinic that was somewhere ' \
                         'and is now nowhere is a state nothing in the system asks for.'
      )
    }
  end

  def org_unit_type_schema
    {
      'type' => 'object',
      'description' => 'One level of the organization tree. This is reference data: the set of levels is ' \
                       'rows rather than schema, so an operator that grows a Region tier between Area and ' \
                       'Market adds one here and no client ships. Render your level picker, and every ' \
                       'question of the form "may this hold clinics", from this collection.',
      'required' => Org::TYPE_COLUMNS.map(&:to_s),
      'properties' => properties_for(Org::TYPE_COLUMNS, ORG_TYPE_FIELDS)
    }
  end

  def org_placement_schema
    {
      'type' => 'object',
      'description' => 'One assertion that a subject sat under a parent over an interval. Placements are ' \
                       'the record; a unit\'s parent_id, path and depth are a cache of the currently-open ' \
                       'one, and when the two disagree the placement is right.' \
                       "\n\n" \
                       'The interval is half-open, [effective_from, effective_to), so consecutive ' \
                       'placements share a boundary date without both being current on it: the boundary ' \
                       'belongs to the newer one.' \
                       "\n\n" \
                       'A placement is never edited. A correction stamps superseded_at on the assertion ' \
                       'it withdraws, names its replacement in superseded_by, and says why in note, so ' \
                       'the history keeps both what was believed and what it was corrected to. Withdrawn ' \
                       'assertions are hidden unless include_superseded=true, because the ordinary ' \
                       'question is "where has this unit sat" and not "what did we once think".',
      'required' => Org::PLACEMENT_COLUMNS.map(&:to_s),
      'properties' => properties_for(Org::PLACEMENT_COLUMNS, ORG_PLACEMENT_FIELDS)
    }
  end

  def problem_schema
    {
      'type' => 'object',
      'description' => 'RFC 9457 problem details. `type` is the stable identifier to branch on; `title` ' \
                       'and `detail` are prose and may be reworded at any time. Members you do not ' \
                       'recognise must be ignored, which is what makes adding one backward compatible.',
      'required' => %w[type title status],
      'properties' => {
        'type' => {
          'type' => 'string', 'format' => 'uri-reference',
          'description' => 'Identifies the problem type and dereferences to its documentation.'
        },
        'title' => { 'type' => 'string', 'description' => 'A short, human-readable summary of the type.' },
        'status' => {
          'type' => 'integer', 'minimum' => 100, 'maximum' => 599,
          'description' => 'The HTTP status code, always equal to the one on the response itself.'
        },
        'detail' => { 'type' => 'string', 'description' => 'What went wrong with this particular request.' },
        'instance' => {
          'type' => 'string', 'format' => 'uri-reference',
          'description' => 'The request path this occurrence relates to.'
        }
      }
    }
  end

  def validation_problem_schema
    {
      'allOf' => [{ '$ref' => '#/components/schemas/Problem' }],
      'description' => 'A problem carrying the `errors` extension. RFC 9457 uses exactly this shape in ' \
                       'its own example but registers nothing, and IANA registers no validation problem ' \
                       'type at all, so `errors` is an extension this API mints. It is additive: a ' \
                       'client that ignores it still gets a conforming problem document.',
      'required' => %w[errors],
      'properties' => {
        'errors' => {
          'type' => 'array',
          'description' => 'One entry per field that failed. All failures are reported at once, because ' \
                           'bailing on the first turns a ten-field form into ten round trips.',
          'items' => {
            'type' => 'object',
            'required' => %w[detail pointer],
            'properties' => {
              'detail' => { 'type' => 'string', 'description' => 'What is wrong with this field.' },
              'pointer' => {
                'type' => 'string',
                'description' => 'RFC 6901 JSON Pointer into the request body, e.g. /hours/2/opens. ' \
                                 'The empty string points at the whole document.',
                'example' => '/phone'
              }
            }
          }
        }
      }
    }
  end

  def health_schema
    {
      'type' => 'object',
      'description' => 'A health report. The contract is the status code -- that is all anything ' \
                       'automated reads -- and this body is for humans. It deliberately does not claim ' \
                       'application/health+json: that media type is unregistered and its draft expired ' \
                       'in 2022.',
      'required' => %w[status],
      'properties' => {
        'status' => { 'type' => 'string', 'enum' => %w[pass fail] },
        'checks' => {
          'type' => 'object',
          'description' => 'One entry per backing service, present on the readiness report only.',
          'additionalProperties' => {
            'type' => 'object',
            'required' => %w[status],
            'properties' => { 'status' => { 'type' => 'string', 'enum' => %w[pass fail] } }
          }
        }
      }
    }
  end

  def collection_schema(item_ref, description)
    {
      'type' => 'object',
      'description' => description,
      'required' => %w[data],
      'properties' => { 'data' => { 'type' => 'array', 'items' => { '$ref' => item_ref } } }
    }
  end

  # ---------------------------------------------------------------------------
  # Errors, generated from the registry
  # ---------------------------------------------------------------------------

  def response_name(slug) = slug.to_s.split('_').map(&:capitalize).join

  # Mirrors Problem.base_uri's construction from the same base URL, so the
  # documented type URI is the one a client will actually receive. A test
  # compares these against bodies Problem.build really produced.
  def problem_type_uri(base_url, slug) = "#{base_url}/problems/#{slug.to_s.tr('_', '-')}"

  def problem_example(base_url, slug)
    status, title = Problem::TYPES.fetch(slug)
    example = {
      'type' => problem_type_uri(base_url, slug),
      'title' => title,
      'status' => status,
      'instance' => '/v1/clinics'
    }
    return example unless slug == :validation_error

    example.merge(
      'detail' => '1 field failed validation.',
      'errors' => [{ 'detail' => 'must be an E.164 number such as +15125550101, with no spaces or punctuation',
                     'pointer' => '/phone' }]
    )
  end

  def problem_schema_ref(slug)
    name = slug == :validation_error ? 'ValidationProblem' : 'Problem'
    { '$ref' => "#/components/schemas/#{name}" }
  end

  # Headers a particular problem carries. RFC 9110 15.5.6 requires a 405 to name
  # the methods the resource does support, rather than making a client probe for
  # them, so that one problem type carries a header the others do not.
  def problem_response_headers(slug)
    return {} unless slug == :method_not_allowed

    { 'Allow' => { '$ref' => '#/components/headers/Allow' } }
  end

  # One reusable response per registered problem type. Generated, so a type
  # added to Problem::TYPES is documented the moment it exists.
  def problem_response_components(base_url)
    Problem::TYPES.keys.to_h do |slug|
      status, title = Problem::TYPES.fetch(slug)
      response = { 'description' => "#{status} -- #{title}" }
      headers = problem_response_headers(slug)
      response['headers'] = headers unless headers.empty?
      response['content'] = {
        Problem::MEDIA_TYPE => {
          'schema' => problem_schema_ref(slug),
          'example' => problem_example(base_url, slug)
        }
      }
      [response_name(slug), response]
    end
  end

  # Several problem types can share a status code -- 400 covers a malformed
  # body, a bad parameter, a bad cursor and a bad Idempotency-Key. OpenAPI keys
  # responses by status, so a shared status becomes one response that names
  # every type it can carry and gives an example of each.
  def problem_responses(base_url, slugs)
    slugs.group_by { |slug| Problem::TYPES.fetch(slug).first }.to_h do |status, group|
      response =
        if group.length == 1
          { '$ref' => "#/components/responses/#{response_name(group.first)}" }
        else
          {
            'description' => "#{status} -- one of: #{group.map { |s| problem_type_uri(base_url, s) }.join(', ')}. " \
                             'Branch on the `type` member.',
            'content' => {
              Problem::MEDIA_TYPE => {
                'schema' => { 'oneOf' => group.map { |slug| problem_schema_ref(slug) }.uniq },
                'examples' => group.to_h do |slug|
                  [slug.to_s, { 'summary' => Problem::TYPES.fetch(slug).last,
                                'value' => problem_example(base_url, slug) }]
                end
              }
            }
          }
        end
      [status.to_s, response]
    end
  end

  # ---------------------------------------------------------------------------
  # Components
  # ---------------------------------------------------------------------------

  def parameter_components(api_version)
    {
      'ClinicId' => {
        'name' => 'id', 'in' => 'path', 'required' => true,
        'description' => 'The clinic\'s UUIDv7, as returned in `id` or in the Location header of a POST.',
        'schema' => { 'type' => 'string', 'format' => 'uuid' }
      },
      'Limit' => {
        'name' => 'limit', 'in' => 'query', 'required' => false,
        'description' => "Page size. The maximum is a memory bound rather than a nicety: without it one " \
                         'request can ask for the whole table.',
        'schema' => {
          'type' => 'integer', 'minimum' => 1,
          'maximum' => API::MAX_LIMIT, 'default' => API::DEFAULT_LIMIT
        }
      },
      'Cursor' => {
        'name' => 'cursor', 'in' => 'query', 'required' => false,
        'description' => 'Opaque keyset cursor. Take it from the `next` link rather than constructing ' \
                         'it; it is currently the id of the last clinic on the previous page, and that ' \
                         'is an implementation detail. A malformed cursor is a 400 rather than an empty ' \
                         'page, so a client bug surfaces now instead of in production.',
        'schema' => { 'type' => 'string', 'format' => 'uuid' }
      },
      'OrgUnitFilter' => {
        'name' => 'org_unit', 'in' => 'query', 'required' => false,
        'description' => 'Restrict the page to the clinics in one unit\'s subtree, given the unit\'s ' \
                         'id. This reaches all the way down rather than one level: filtering by an ' \
                         'area returns the clinics in every market under it, which is the useful ' \
                         'question, and filtering by an area on direct children alone would return ' \
                         'nothing at all, because no clinic hangs off an area. Filtering by the root ' \
                         'returns every placed clinic -- which is not every clinic, since one that has ' \
                         'not been placed yet is under no unit.' \
                         "\n\n" \
                         'Composes with `status` and with the cursor: it constrains a different column ' \
                         'from the one the page is ordered by, and filtering never reorders, so pages ' \
                         'stay stable and the `next` link carries the filter forward. An unknown id is ' \
                         '400, not an empty page, because an empty page reads as "this area has no ' \
                         'clinics" and a typo would say exactly that.',
        'schema' => { 'type' => 'string', 'format' => 'uuid' }
      },
      'StatusFilter' => {
        'name' => 'status', 'in' => 'query', 'required' => false,
        'description' => "Restrict the page to one status code. Must be a code from /#{api_version}/clinic-statuses.",
        'schema' => { 'type' => 'string' }
      },
      'IncludeRetired' => {
        'name' => 'include_retired', 'in' => 'query', 'required' => false,
        'description' => 'Include soft-retired statuses. A client rendering a historical clinic needs ' \
                         'them; a client rendering a picker does not.',
        'schema' => { 'type' => 'boolean', 'default' => false }
      },
      'OrgUnitId' => {
        'name' => 'id', 'in' => 'path', 'required' => true,
        'description' => 'The unit\'s UUIDv7, as returned in `id` or in the Location header of a POST. It ' \
                         'is also the segment this unit contributes to a path, so an id read out of a ' \
                         'path is a usable one.',
        'schema' => { 'type' => 'string', 'format' => 'uuid' }
      },
      'OrgParentFilter' => {
        'name' => 'parent', 'in' => 'query', 'required' => false,
        'description' => 'Return only the direct children of this unit, ordered by name. One level, not ' \
                         'the whole subtree -- that is `subtree`. An id that matches nothing yields an ' \
                         'empty collection rather than a 404: the filter narrows a collection that ' \
                         'exists, and no unit was addressed.',
        'schema' => { 'type' => 'string', 'format' => 'uuid' }
      },
      'OrgSubtreeFilter' => {
        'name' => 'subtree', 'in' => 'query', 'required' => false,
        'description' => 'Return this unit and everything beneath it, in tree order. Implemented as a ' \
                         'prefix scan on path, which is exactly the predicate scoped authorization will ' \
                         'put on every list query, so it is the filter to build against. The unit itself ' \
                         'is included, because someone scoped to a market can see the market. Takes ' \
                         'precedence over `parent` when both are sent.',
        'schema' => { 'type' => 'string', 'format' => 'uuid' }
      },
      'OrgTypeFilter' => {
        'name' => 'type', 'in' => 'query', 'required' => false,
        'description' => "Keep only units of one type. Must be a code from /#{api_version}/org-unit-types; " \
                         'an unknown one is a 400 rather than an empty collection, so a typo surfaces now. ' \
                         'Applied after `parent` or `subtree`, so it filters that selection rather than ' \
                         'replacing it -- which means a type filter over a subtree can return a set with ' \
                         'gaps in the chain between its members.',
        'schema' => { 'type' => 'string' }
      },
      'IncludeRetiredOrgUnits' => {
        'name' => 'include_retired', 'in' => 'query', 'required' => false,
        'description' => 'Include retired units. A client resolving the path of a historical placement ' \
                         'needs them, because retirement is not deletion and the ids in an old path still ' \
                         'have to resolve; a client rendering the live tree does not.',
        'schema' => { 'type' => 'boolean', 'default' => false }
      },
      'IncludeSuperseded' => {
        'name' => 'include_superseded', 'in' => 'query', 'required' => false,
        'description' => 'Include placements a later correction withdrew. Off by default because the ' \
                         'ordinary question is "where has this unit sat", and a tombstoned assertion is ' \
                         'an answer to "what did we once think". Turn it on to audit a correction: the ' \
                         'withdrawn row carries superseded_at, the id of its replacement, and the note ' \
                         'saying why.',
        'schema' => { 'type' => 'boolean', 'default' => false }
      },
      'IfMatchRequired' => {
        'name' => 'If-Match', 'in' => 'header', 'required' => true,
        'description' => 'The ETag from a GET of the resource being written. Required, not optional: an ' \
                         'unconditional write on a resource two coordinators edit is a lost update by ' \
                         'construction, ' \
                         'and a request without this header is answered 428. ' \
                         'RFC 9110 13.1.1 defines If-Match using the STRONG comparison function, under ' \
                         'which a weak validator never matches -- not even itself -- so this API emits ' \
                         'and requires strong entity tags only. Send the tag exactly as received, ' \
                         'quotes included.',
        'schema' => { 'type' => 'string', 'example' => '"7"' }
      },
      'IfMatchOptional' => {
        'name' => 'If-Match', 'in' => 'header', 'required' => false,
        'description' => 'Strong entity tag, compared per RFC 9110 13.1.1. On a read this is rarely ' \
                         'useful, but it is honoured: a tag that does not match the current ' \
                         'representation is answered 412 rather than the representation.',
        'schema' => { 'type' => 'string' }
      },
      'IfNoneMatch' => {
        'name' => 'If-None-Match', 'in' => 'header', 'required' => false,
        'description' => 'The ETag from a previous read. If it still matches, the answer is 304 with no ' \
                         'body -- the cheap revalidation this endpoint\'s Cache-Control invites. ' \
                         'Compared weakly, per RFC 9110 13.1.2.',
        'schema' => { 'type' => 'string' }
      },
      'IdempotencyKey' => {
        'name' => 'Idempotency-Key', 'in' => 'header', 'required' => false,
        'description' => 'An opaque client-generated key, at most ' \
                         "#{Idempotency::MAX_KEY_LENGTH} characters, that makes this POST safe to " \
                         'retry: a repeat with the same key and the same body is answered with the ' \
                         'stored response instead of creating a second resource. The record is kept for ' \
                         "#{Idempotency::TTL_SECONDS} seconds. Reusing a key with a different body is " \
                         'answered 422, and retrying while the original is still in flight is answered ' \
                         '409. ' \
                         'This follows draft-ietf-httpapi-idempotency-key-header-07, which EXPIRED on ' \
                         '2026-04-18. It is an expired Internet-Draft, not a ratified standard; it is ' \
                         'implemented because it is the only written convention for this header, and ' \
                         'the behaviour above is what this API guarantees regardless of what becomes ' \
                         'of the draft.',
        'schema' => { 'type' => 'string', 'maxLength' => Idempotency::MAX_KEY_LENGTH }
      }
    }
  end

  def header_components
    {
      'ETag' => {
        'description' => 'A strong entity tag for this representation. For a clinic or an org unit it is ' \
                         'the `version` member in quotes, so it changes on exactly the writes that change ' \
                         'the resource; for a collection or a static document it is a digest. Never weak: ' \
                         'If-Match requires strong comparison, and an API that served weak tags while ' \
                         'requiring If-Match would fail every write.',
        'schema' => { 'type' => 'string', 'example' => '"7"' }
      },
      'Location' => {
        'description' => 'Absolute URL of the created resource. Built from the configured base URL rather ' \
                         'than from request headers, so a spoofed Host cannot make the API advertise ' \
                         'someone else\'s URL.',
        'schema' => { 'type' => 'string', 'format' => 'uri' }
      },
      'Allow' => {
        'description' => 'The methods this resource does support, on a 405. RFC 9110 15.5.6 requires it: ' \
                         'a client that has to guess which methods exist is being made to probe.',
        'schema' => { 'type' => 'string', 'example' => 'GET, PUT, PATCH, DELETE' }
      },
      'Link' => {
        'description' => 'RFC 8288 links for this page: `self`, `first`, and `next` when a further page ' \
                         'exists. There is deliberately no `prev`. Pagination is keyset, which walks one ' \
                         'direction; offering `prev` would mean a second, differently ordered query ' \
                         'whose results do not line up with the forward pages. To go back, keep the ' \
                         'cursors you have already used.',
        'schema' => { 'type' => 'string' },
        'example' => '<https://example.test/v1/clinics>; rel="self", ' \
                     '<https://example.test/v1/clinics>; rel="first", ' \
                     '<https://example.test/v1/clinics?cursor=019203ff-0000-7000-8000-000000000001>; rel="next"'
      }
    }
  end

  def credentials_schema
    {
      'type' => 'object',
      'required' => %w[email password],
      'additionalProperties' => false,
      'description' => 'Sign-in credentials. Sent once, over TLS, and never stored by the client: the ' \
                       'session that results is a cookie the browser holds.',
      'properties' => {
        'email' => {
          'type' => 'string', 'maxLength' => Clinic::EMAIL_MAX,
          'description' => 'Case-insensitive. Normalised to lower case before lookup.'
        },
        'password' => {
          'type' => 'string', 'format' => 'password',
          'minLength' => Password::MIN_LENGTH, 'maxLength' => Password::MAX_LENGTH,
          'description' => 'The upper bound is a denial-of-service control rather than a policy: ' \
                           'hashing is deliberately expensive, so an unbounded submission would let a ' \
                           'client choose how much CPU each attempt costs.'
        }
      }
    }
  end

  # The capability members are generated from the reference table's own columns,
  # so a capability added to user_roles appears in this document without an edit
  # here -- the same discipline the clinic fields follow.
  def current_user_schema
    capabilities = Identity::ROLE_COLUMNS.select { |column| column.to_s.start_with?('can_') }

    {
      'type' => 'object',
      'description' => 'The signed-in account and what its role permits.',
      'required' => %w[id email full_name role capabilities],
      'properties' => {
        'id' => { 'type' => 'string', 'format' => 'uuid' },
        'email' => { 'type' => 'string' },
        'full_name' => { 'type' => 'string' },
        'role' => { 'type' => 'string', 'description' => 'A code from the user_roles reference table.' },
        'role_label' => { 'type' => %w[string null], 'description' => 'Human-readable name of the role.' },
        'must_change_password' => { 'type' => 'boolean' },
        'last_sign_in_at' => { 'type' => %w[string null], 'format' => 'date-time' },
        'capabilities' => {
          'type' => 'object',
          'description' => 'What this role permits. Use these to avoid offering an action that would be ' \
                           'refused. They are a courtesy and not a control: every request is authorized ' \
                           'on the server regardless, and ignoring them earns a 403.',
          'additionalProperties' => false,
          'properties' => capabilities.to_h { |name| [name.to_s, { 'type' => 'boolean' }] }
        }
      }
    }
  end

  def components(base_url, api_version)
    {
      'schemas' => {
        'Clinic' => clinic_schema,
        'ClinicInput' => clinic_input_schema,
        'ClinicMergePatch' => clinic_merge_patch_schema,
        'ClinicHours' => clinic_hours_schema,
        'ClinicStatus' => clinic_status_schema,
        'ClinicCollection' => collection_schema(
          '#/components/schemas/Clinic',
          'One page of clinics. The page links are in the Link header rather than in the body, so a ' \
          'client can follow them without parsing the entity.'
        ),
        'ClinicStatusCollection' => collection_schema(
          '#/components/schemas/ClinicStatus',
          'Every clinic status, in display_order.'
        ),
        'OrgUnit' => org_unit_schema,
        'OrgUnitInput' => org_unit_input_schema,
        'OrgUnitMergePatch' => org_unit_merge_patch_schema,
        'OrgUnitMove' => org_unit_move_schema,
        'ClinicMove' => clinic_move_schema,
        'OrgUnitType' => org_unit_type_schema,
        'OrgPlacement' => org_placement_schema,
        'OrgUnitCollection' => collection_schema(
          '#/components/schemas/OrgUnit',
          'Units in tree order -- each one directly after its parent and before its siblings\' subtrees, ' \
          'which is the order anything rendering a tree wants. Not a page: there are no pagination links ' \
          'and no cursor, because the whole tree is tens of rows and half a tree is not a useful page.'
        ),
        'OrgUnitTypeCollection' => collection_schema(
          '#/components/schemas/OrgUnitType',
          'Every org unit type, in display_order, which is also shallowest first.'
        ),
        'OrgPlacementCollection' => collection_schema(
          '#/components/schemas/OrgPlacement',
          'One unit\'s placement history, oldest first, ordered by effective_from and then by when each ' \
          'assertion was recorded.'
        ),
        'Credentials' => credentials_schema,
        'CurrentUser' => current_user_schema,
        'Health' => health_schema,
        'Problem' => problem_schema,
        'ValidationProblem' => validation_problem_schema
      },
      'parameters' => parameter_components(api_version),
      'headers' => header_components,
      'responses' => problem_response_components(base_url)
    }
  end

  # ---------------------------------------------------------------------------
  # Shared response fragments
  # ---------------------------------------------------------------------------

  def etag_header = { 'ETag' => { '$ref' => '#/components/headers/ETag' } }

  def not_modified_response
    {
      'description' => '304 -- the representation still matches the entity tag you sent. No body, and ' \
                       'the validators are repeated so the cached copy can be refreshed in place ' \
                       '(RFC 9110 15.4.5).',
      'headers' => etag_header
    }
  end

  def json_response(description, schema, headers: {})
    response = { 'description' => description }
    response['headers'] = headers unless headers.empty?
    response['content'] = { MEDIA_JSON => { 'schema' => schema } }
    response
  end

  # ---------------------------------------------------------------------------
  # Operations
  # ---------------------------------------------------------------------------

  def health_paths(base_url)
    {
      '/health/live' => {
        'summary' => 'Liveness.',
        'get' => {
          'operationId' => 'getHealthLive',
          'tags' => ['Health'],
          'summary' => 'Is this process able to serve?',
          'description' => 'Liveness answers one question, and touches no dependency to answer it. A ' \
                           'liveness probe that failed when Redis blinked would get the container ' \
                           'killed for someone else\'s outage.',
          'responses' => {
            '200' => json_response('200 -- the process is serving.', { '$ref' => '#/components/schemas/Health' })
          }.merge(problem_responses(base_url, [:internal_error]))
        }
      },
      '/health/ready' => {
        'summary' => 'Readiness.',
        'get' => {
          'operationId' => 'getHealthReady',
          'tags' => ['Health'],
          'summary' => 'Should traffic be routed here?',
          'description' => 'A different question from liveness, and this one does depend on every ' \
                           'backing service: DuckDB and Redis are both checked. The failure body is ' \
                           'plain JSON rather than problem+json, because it reports on the process ' \
                           'rather than on your request.',
          'responses' => {
            '200' => json_response('200 -- every dependency passed.', { '$ref' => '#/components/schemas/Health' }),
            '503' => json_response(
              '503 -- at least one dependency failed. `checks` names which.',
              { '$ref' => '#/components/schemas/Health' }
            )
          }.merge(problem_responses(base_url, [:internal_error]))
        }
      }
    }
  end

  def discovery_paths(base_url)
    conditional = [
      { '$ref' => '#/components/parameters/IfNoneMatch' },
      { '$ref' => '#/components/parameters/IfMatchOptional' }
    ]

    {
      '/.well-known/api-catalog' => {
        'summary' => 'The RFC 9727 API catalog.',
        'get' => {
          'operationId' => 'getApiCatalog',
          'tags' => ['Discovery'],
          'summary' => 'Discover this API\'s description, documentation and status.',
          'description' => 'RFC 9727 defines this well-known URI and requires the body to be an RFC ' \
                           '9264 linkset. The response is served as ' \
                           "#{MEDIA_LINKSET}; profile=\"https://www.rfc-editor.org/info/rfc9727\" -- the " \
                           'profile parameter is part of the contract and is omitted from the media ' \
                           'type key below only because parameters in a key confuse some tooling. Each ' \
                           'link context is anchored on the URI it describes, and every relation value ' \
                           'is an array even when it holds one target.',
          'parameters' => conditional,
          'responses' => {
            '200' => {
              'description' => '200 -- the catalog. Cacheable for a day: it changes only when the API\'s ' \
                               'shape does, which is a deploy.',
              'headers' => etag_header,
              'content' => {
                MEDIA_LINKSET => {
                  'schema' => {
                    'type' => 'object',
                    'description' => 'An RFC 9264 linkset. `linkset` is the sole member and holds an ' \
                                     'array of link context objects.',
                    'required' => %w[linkset],
                    'properties' => {
                      'linkset' => {
                        'type' => 'array',
                        'items' => {
                          'type' => 'object',
                          'description' => 'A link context. `anchor` is the URI the links are about; ' \
                                           'every other member is a link relation whose value is an ' \
                                           'array of link target objects, each with at least `href`.',
                          'required' => %w[anchor],
                          'properties' => { 'anchor' => { 'type' => 'string', 'format' => 'uri' } },
                          'additionalProperties' => {
                            'type' => 'array',
                            'items' => {
                              'type' => 'object',
                              'required' => %w[href],
                              'properties' => {
                                'href' => { 'type' => 'string', 'format' => 'uri' },
                                'type' => { 'type' => 'string' },
                                'title' => { 'type' => 'string' }
                              }
                            }
                          }
                        }
                      }
                    }
                  }
                }
              }
            },
            '304' => not_modified_response
          }.merge(problem_responses(base_url, %i[precondition_failed internal_error]))
        }
      },
      '/openapi.json' => {
        'summary' => 'This document.',
        'get' => {
          'operationId' => 'getOpenAPIDocument',
          'tags' => ['Discovery'],
          'summary' => 'Fetch the OpenAPI description of this API.',
          'description' => 'The document is generated from the running code -- field lists from the ' \
                           'storage layer, error types from the problem registry -- rather than ' \
                           'maintained by hand, so it cannot describe a version of the API that is not ' \
                           'deployed here.',
          'parameters' => conditional,
          'responses' => {
            '200' => json_response(
              '200 -- an OpenAPI 3.1.0 document. Cacheable for a day; revalidate with the ETag.',
              { 'type' => 'object', 'description' => 'An OpenAPI 3.1.0 document.' },
              headers: etag_header
            ),
            '304' => not_modified_response
          }.merge(problem_responses(base_url, %i[precondition_failed internal_error]))
        }
      }
    }
  end

  # The session and the current user.
  #
  # Everything else under /v1 requires a session, so these two are the entry
  # point. They are described here rather than folded into the reference paths
  # because "how do I authenticate" is the first question anyone reading this
  # document has.
  def auth_paths(base_url, api_version)
    {
      "/#{api_version}/auth/session" => {
        'summary' => 'The signed-in session.',
        'description' => 'The session is an opaque token in an httpOnly, Secure, SameSite=Lax cookie. ' \
                         'It is deliberately not a JWT: an opaque token can be revoked, so signing out, ' \
                         'a lockout and a deactivation all take effect on the very next request. There ' \
                         'is no token in the response body and nothing for a browser client to store.',
        'post' => {
          'operationId' => 'signIn',
          'tags' => ['Session'],
          'summary' => 'Start a session.',
          'description' => 'Requires Content-Type: application/json. That is not incidental -- an HTML ' \
                           'form can only produce urlencoded, multipart or text/plain, so requiring JSON ' \
                           'means a cross-site form submission never reaches this handler. Together with ' \
                           "SameSite=Lax that is the whole CSRF defence, and why there is no CSRF token.\n\n" \
                           'Every failure answers identically whatever the cause: an unknown address, a ' \
                           'wrong password, a deactivated account and a locked one are one response. ' \
                           'Distinguishing them would turn this endpoint into a directory of who works ' \
                           'here. Repeated failures lock the account for a period, and the lock clears ' \
                           'itself.',
          'requestBody' => {
            'required' => true,
            'content' => { MEDIA_JSON => { 'schema' => { '$ref' => '#/components/schemas/Credentials' } } }
          },
          'responses' => {
            '201' => json_response(
              '201 -- the session is open. The Set-Cookie header carries it.',
              { '$ref' => '#/components/schemas/CurrentUser' },
              headers: {
                'Set-Cookie' => {
                  'description' => 'The session cookie: httpOnly, Secure, SameSite=Lax, Path=/. ' \
                                   'Unreachable from JavaScript by design.',
                  'schema' => { 'type' => 'string' }
                }
              }
            )
          }.merge(problem_responses(base_url,
                                    %i[invalid_credentials malformed_json unsupported_media_type
                                       content_too_large too_many_requests internal_error]))
        },
        'delete' => {
          'operationId' => 'signOut',
          'tags' => ['Session'],
          'summary' => 'End the session.',
          'description' => 'Revokes the session server-side and clears the cookie. Idempotent: a client ' \
                           'whose session already lapsed still wants the cookie gone, and telling it the ' \
                           'session was already over helps nobody.',
          'responses' => {
            '204' => { 'description' => '204 -- the session is over, whether or not there was one.' }
          }.merge(problem_responses(base_url, %i[too_many_requests internal_error]))
        }
      },

      "/#{api_version}/me" => {
        'summary' => 'The signed-in user.',
        'get' => {
          'operationId' => 'getCurrentUser',
          'tags' => ['Session'],
          'summary' => 'Describe the signed-in user.',
          'description' => 'Returns the account and the capabilities its role carries. A client uses ' \
                           'the capabilities to avoid offering an action that would be refused; they are ' \
                           'a courtesy, not a control. Every request is authorized on the server ' \
                           'regardless, and a client that ignores them gets 403.',
          'responses' => {
            '200' => json_response('200 -- the current user.',
                                   { '$ref' => '#/components/schemas/CurrentUser' })
          }.merge(problem_responses(base_url, %i[unauthenticated too_many_requests internal_error]))
        }
      }
    }
  end

  def reference_paths(base_url, api_version)
    {
      "/#{api_version}/clinic-statuses" => {
        'summary' => 'Clinic status reference data.',
        'get' => {
          'operationId' => 'listClinicStatuses',
          'tags' => ['Reference'],
          'summary' => 'List the clinic statuses.',
          'description' => 'The valid set of statuses is data, not schema: a new one arrives as a row, ' \
                           'not as a deploy. Render your status picker from this collection so that a ' \
                           'status added next quarter needs no client release. Cacheable for five ' \
                           'minutes and revalidated -- shorter than the catalog, because this changes ' \
                           'by INSERT rather than by deploy.',
          'parameters' => [
            { '$ref' => '#/components/parameters/IncludeRetired' },
            { '$ref' => '#/components/parameters/IfNoneMatch' },
            { '$ref' => '#/components/parameters/IfMatchOptional' }
          ],
          'responses' => {
            '200' => json_response(
              '200 -- every status, in display_order.',
              { '$ref' => '#/components/schemas/ClinicStatusCollection' },
              headers: etag_header
            ),
            '304' => not_modified_response
          }.merge(problem_responses(base_url, ORG_READ_ERRORS + %i[precondition_failed]))
        }
      },

      "/#{api_version}/org-unit-types" => {
        'summary' => 'Organization level reference data.',
        'get' => {
          'operationId' => 'listOrgUnitTypes',
          'tags' => ['Organization'],
          'summary' => 'List the levels the organization tree can have.',
          'description' => 'The set of levels is data, not schema. An operator that grows a Region tier ' \
                           'between Area and Market adds a row here; it does not get a migration, a new ' \
                           'collection, or a client release. Read this before you hardcode "market" ' \
                           'anywhere -- can_contain_clinics is what actually answers "which level do ' \
                           'clinics hang off", and depth is what fixes where a unit of a type sits. ' \
                           'Cacheable for five minutes and revalidated, and `private` rather than ' \
                           '`public` because the endpoint requires a session: a shared cache holding one ' \
                           'user\'s answer to serve another is the whole shape of the bug.',
          'parameters' => [
            { '$ref' => '#/components/parameters/IncludeRetired' },
            { '$ref' => '#/components/parameters/IfNoneMatch' },
            { '$ref' => '#/components/parameters/IfMatchOptional' }
          ],
          'responses' => {
            '200' => json_response(
              '200 -- every type, in display_order.',
              { '$ref' => '#/components/schemas/OrgUnitTypeCollection' },
              headers: etag_header
            ),
            '304' => not_modified_response
          }.merge(problem_responses(base_url, ORG_READ_ERRORS + %i[precondition_failed]))
        }
      }
    }
  end

  # ---------------------------------------------------------------------------
  # The organization tree
  #
  # Flat with filters rather than nested resources: /v1/org-units?parent= reads
  # better than /v1/areas/{id}/markets and, more to the point, does not have to
  # change shape the day a level is added between two others.
  # ---------------------------------------------------------------------------

  # Every route under /v1 sits behind a session, a capability check and the rate
  # limiter, so these four are reachable from all of them and are stated once
  # rather than repeated eight times.
  ORG_READ_ERRORS = %i[unauthenticated forbidden too_many_requests internal_error].freeze

  # What a request body can be refused for before a handler looks at its
  # contents. content_too_large is in here because the bound is on the request,
  # not on the document -- a valid unit is a few hundred bytes, but nothing stops
  # a client sending more.
  ORG_BODY_ERRORS = %i[malformed_json unsupported_media_type content_too_large validation_error].freeze

  # A write to an existing unit: the body errors, the conditional-request errors,
  # and `conflict` for the race Store cannot serialise away. 404 comes first in
  # the handler, before any precondition is evaluated.
  # A move's body errors are the ordinary ones, plus the two the placement rules
  # raise: an unplaceable unit and a backdate that would erase a period are both
  # validation_error, reported at /org_unit_id and /effective_from.
  CLINIC_MOVE_ERRORS = (ORG_READ_ERRORS + ORG_BODY_ERRORS +
                        %i[not_found precondition_required precondition_failed conflict]).freeze

  ORG_MEMBER_WRITE_ERRORS = (ORG_READ_ERRORS + ORG_BODY_ERRORS +
                             %i[not_found precondition_failed precondition_required conflict]).freeze

  def org_paths(base_url, api_version)
    id_param = { '$ref' => '#/components/parameters/OrgUnitId' }
    if_match = { '$ref' => '#/components/parameters/IfMatchRequired' }

    org_collection_path(base_url, api_version)
      .merge(org_member_path(base_url, api_version, id_param, if_match))
      .merge(org_move_path(base_url, api_version, id_param, if_match))
      .merge(org_placements_path(base_url, api_version, id_param))
  end

  def org_collection_path(base_url, api_version)
    {
      "/#{api_version}/org-units" => {
        'summary' => 'The organization tree.',
        'description' => 'Any method other than GET and POST on this path is answered 405, with a problem ' \
                         'document and an Allow header naming the two that work.',
        'get' => {
          'operationId' => 'listOrgUnits',
          'tags' => ['Organization'],
          'summary' => 'Read the tree, or a part of it.',
          'description' => 'Returned whole, in tree order, and NOT paginated. That is a deliberate ' \
                           'departure from /v1/clinics: an organization is tens of rows rather than ' \
                           'thousands, a client rendering a tree needs all of it before it can draw any ' \
                           'of it, and half a tree is not a useful page -- a cursor would hand back a set ' \
                           'of units whose parents are on the previous page. There is therefore no Link ' \
                           'header here, no cursor and no limit.' \
                           "\n\n" \
                           'Tree order means each unit comes directly after its parent and before its ' \
                           'siblings\' subtrees, which is what a renderer wants and costs nothing to ' \
                           'produce -- it is an ordering by path, and a path is the ancestor chain.' \
                           "\n\n" \
                           '`subtree` is the filter that matters: it is the same prefix scan that scoped ' \
                           'authorization will apply to every list query, so a client built against it ' \
                           'keeps working when scoping lands.',
          'parameters' => [
            { '$ref' => '#/components/parameters/OrgParentFilter' },
            { '$ref' => '#/components/parameters/OrgSubtreeFilter' },
            { '$ref' => '#/components/parameters/OrgTypeFilter' },
            { '$ref' => '#/components/parameters/IncludeRetiredOrgUnits' },
            { '$ref' => '#/components/parameters/IfNoneMatch' },
            { '$ref' => '#/components/parameters/IfMatchOptional' }
          ],
          'responses' => {
            '200' => json_response(
              '200 -- the selected units, in tree order.',
              { '$ref' => '#/components/schemas/OrgUnitCollection' },
              headers: etag_header
            ),
            '304' => not_modified_response
          }.merge(problem_responses(base_url, ORG_READ_ERRORS + %i[invalid_parameter precondition_failed]))
        },
        'post' => {
          'operationId' => 'createOrgUnit',
          'tags' => ['Organization'],
          'summary' => 'Add a unit to the tree.',
          'description' => 'Creates the unit and its opening placement together, in one transaction. ' \
                           'There is no way to create one without the other: a unit with no placement ' \
                           'would be a cache entry with no source, and nothing could repair it later ' \
                           'because the truth was never recorded.' \
                           "\n\n" \
                           'The parent must sit exactly one level above the new unit\'s type. Depth comes ' \
                           'from the type rather than from where the unit is hung, so that is the only ' \
                           'structural mistake this route can make, and it is reported at /parent_id.' \
                           "\n\n" \
                           'Send an Idempotency-Key if the request may be retried: a timeout tells a ' \
                           'client nothing about whether the unit was created, and a duplicate unit is ' \
                           'more awkward to undo here than elsewhere, because retiring it leaves a ' \
                           'tombstone in the history.',
          'parameters' => [{ '$ref' => '#/components/parameters/IdempotencyKey' }],
          'requestBody' => {
            'required' => true,
            'description' => 'The unit to create.',
            'content' => { MEDIA_JSON => { 'schema' => { '$ref' => '#/components/schemas/OrgUnitInput' } } }
          },
          'responses' => {
            '201' => json_response(
              '201 -- created. Location carries the new unit\'s URL and ETag its first entity tag, so a ' \
              'subsequent conditional write needs no extra GET.',
              { '$ref' => '#/components/schemas/OrgUnit' },
              headers: {
                'Location' => { '$ref' => '#/components/headers/Location' },
                'ETag' => { '$ref' => '#/components/headers/ETag' }
              }
            )
          }.merge(problem_responses(base_url,
                                    ORG_READ_ERRORS + ORG_BODY_ERRORS +
                                    %i[conflict idempotency_key_invalid idempotency_key_conflict
                                       idempotency_key_reused]))
        }
      }
    }
  end

  def org_member_path(base_url, api_version, id_param, if_match)
    {
      "/#{api_version}/org-units/{id}" => {
        'summary' => 'A single org unit.',
        'description' => 'Any method other than GET, PATCH and DELETE on this path is answered 405, with ' \
                         'a problem document and an Allow header naming the three that work. There is no ' \
                         'PUT: a full replacement would have to carry parent_id, and parent_id has one ' \
                         'writer.',
        'parameters' => [id_param],
        'get' => {
          'operationId' => 'getOrgUnit',
          'tags' => ['Organization'],
          'summary' => 'Fetch a unit.',
          'description' => 'The ETag on the response is the unit\'s version in quotes. Keep it: every ' \
                           'write to this unit, including the move, requires it in If-Match.',
          'parameters' => [
            { '$ref' => '#/components/parameters/IfNoneMatch' },
            { '$ref' => '#/components/parameters/IfMatchOptional' }
          ],
          'responses' => {
            '200' => json_response('200 -- the unit.', { '$ref' => '#/components/schemas/OrgUnit' },
                                   headers: etag_header),
            '304' => not_modified_response
          }.merge(problem_responses(base_url, ORG_READ_ERRORS + %i[not_found precondition_failed]))
        },
        'patch' => {
          'operationId' => 'patchOrgUnit',
          'tags' => ['Organization'],
          'summary' => 'Rename a unit.',
          'description' => 'A rename, and nothing else. name and code are the only members this route ' \
                           'will change; unit_type and parent_id are refused with a 422 rather than ' \
                           'applied.' \
                           "\n\n" \
                           'Structure moves through POST /v1/org-units/{id}/move instead, which is what ' \
                           'keeps parent_id single-writer and therefore keeps the derived path cache ' \
                           'trustworthy. Renaming is also safe in a way moving is not: a path is built ' \
                           'from ids, so a rename invalidates nothing beneath the unit.' \
                           "\n\n" \
                           'If-Match is required.',
          'parameters' => [if_match],
          'requestBody' => {
            'required' => true,
            'description' => 'An RFC 7396 JSON Merge Patch. Media type is ' \
                             "#{MEDIA_MERGE_PATCH}; sending application/json is a 415. A member set to " \
                             'null DELETES that member, which then has to survive validation.',
            'content' => {
              MEDIA_MERGE_PATCH => { 'schema' => { '$ref' => '#/components/schemas/OrgUnitMergePatch' } }
            }
          },
          'responses' => {
            '200' => json_response(
              '200 -- the unit after the rename. ETag carries the new entity tag, so the next conditional ' \
              'write needs no re-read.',
              { '$ref' => '#/components/schemas/OrgUnit' },
              headers: etag_header
            )
          }.merge(problem_responses(base_url, ORG_MEMBER_WRITE_ERRORS))
        },
        'delete' => {
          'operationId' => 'retireOrgUnit',
          'tags' => ['Organization'],
          'summary' => 'Retire a unit.',
          'description' => 'Retires the unit; it does not delete it. A unit that has held clinics has to ' \
                           'stay resolvable or their history stops making sense -- an old placement names ' \
                           'a parent by id, and an id that resolves to nothing turns a historical answer ' \
                           'into a gap. The unit disappears from the collection and reappears under ' \
                           'include_retired=true, which is why the response is 204 rather than 200: there ' \
                           'is a row left, but nothing a client should treat as live.' \
                           "\n\n" \
                           'A unit with live children is refused with a 422. Retiring an interior node ' \
                           'would leave its children pointing at something retired, which the integrity ' \
                           'view reports and no client asked for; retire or move them first.' \
                           "\n\n" \
                           'If-Match is required, for the same reason the rename needs it: retiring a ' \
                           'unit somebody has just reorganised destroys work that was never seen.',
          'parameters' => [if_match],
          'responses' => {
            '204' => { 'description' => '204 -- retired. No body.' }
          }.merge(problem_responses(base_url,
                                    ORG_READ_ERRORS +
                                    %i[not_found precondition_failed precondition_required
                                       validation_error]))
        }
      }
    }
  end

  def org_move_path(base_url, api_version, id_param, if_match)
    {
      "/#{api_version}/org-units/{id}/move" => {
        'summary' => 'Re-parenting a unit.',
        'parameters' => [id_param],
        'post' => {
          'operationId' => 'moveOrgUnit',
          'tags' => ['Organization'],
          'summary' => 'Move a unit under a different parent, effective from a date.',
          'description' => 'The only route in this API that changes the shape of the tree, and the only ' \
                           'writer of parent_id. It exists as its own route rather than as a member of ' \
                           'the patch document for two reasons.' \
                           "\n\n" \
                           'The first is mechanical. parent_id, path and depth are a derived cache of ' \
                           'org_placements, and that cache is only defensible while it has exactly one ' \
                           'writer: this route closes the open placement, opens the next, rewrites the ' \
                           'unit\'s path and rewrites every descendant\'s path prefix, all inside one ' \
                           'transaction. A second way to set parent_id would be a second way for the ' \
                           'cache and its source to part company.' \
                           "\n\n" \
                           'The second is that a move is a different act from a rename. It is dated, it ' \
                           'is recorded as history, and it changes who can see what once scoping lands. ' \
                           'A rename is none of those.' \
                           "\n\n" \
                           'Depth never changes -- not the unit\'s, not any descendant\'s -- because ' \
                           'depth comes from the type. Only the leading segment of a path is rewritten. ' \
                           'The new parent must sit exactly one level above the unit\'s type, and a ' \
                           'parent inside the unit\'s own subtree is refused; both are reported at ' \
                           '/parent_id.' \
                           "\n\n" \
                           'The move is dated with effective_from, and the interval is half-open: the ' \
                           'previous placement closes at that date and the date itself belongs to the new ' \
                           'one, so no day is ever covered twice. Backdating is ordinary -- somebody ' \
                           'usually enters a reorganisation after it happened -- and the placement keeps ' \
                           'both dates, recorded_at as well as effective_from.' \
                           "\n\n" \
                           'A future date is refused at /effective_from. parent_id and path are a cache ' \
                           'of the placement open now, so accepting one would rewrite an entire ' \
                           'subtree\'s paths to describe a tree that does not exist yet, and nothing in ' \
                           'this system runs on a schedule to correct it when the day arrives. Clinics ' \
                           'follow the same rule.' \
                           "\n\n" \
                           'If-Match is required, and there is no Idempotency-Key: If-Match already makes ' \
                           'a retry safe, because the version the first attempt consumed no longer ' \
                           'matches.',
          'parameters' => [if_match],
          'requestBody' => {
            'required' => true,
            'description' => 'The new parent, and the date the move takes effect.',
            'content' => { MEDIA_JSON => { 'schema' => { '$ref' => '#/components/schemas/OrgUnitMove' } } }
          },
          'responses' => {
            '200' => json_response(
              '200 -- the unit after the move, with its new parent_id and path. Descendants moved with ' \
              'it; re-read the collection to see their paths.',
              { '$ref' => '#/components/schemas/OrgUnit' },
              headers: etag_header
            )
          }.merge(problem_responses(base_url, ORG_MEMBER_WRITE_ERRORS))
        }
      }
    }
  end

  def org_placements_path(base_url, api_version, id_param)
    {
      "/#{api_version}/org-units/{id}/placements" => {
        'summary' => 'Where a unit has sat, and when.',
        'parameters' => [id_param],
        'get' => {
          'operationId' => 'listOrgUnitPlacements',
          'tags' => ['Organization'],
          'summary' => 'Read a unit\'s placement history.',
          'description' => 'A unit\'s `path` answers where it sits now. This answers where it has sat, ' \
                           'and it is a separate route because the two are different kinds of fact: each ' \
                           'edge in an ancestor chain has its own validity interval, so the chain valid ' \
                           'on a past date is the composition of the edges valid on it, and no single ' \
                           'stored string can hold that. A client that wants an as-of ancestry walks ' \
                           'these intervals rather than reading an old path, because there is no old path ' \
                           'to read.' \
                           "\n\n" \
                           'One row per assertion, oldest first. Each carries a half-open interval ' \
                           '[effective_from, effective_to): the end is exclusive, so a move dated the 1st ' \
                           'closes the previous placement at the 1st and the 1st belongs to the new one. ' \
                           'An open placement has effective_to null, and there is at most one.' \
                           "\n\n" \
                           'Corrections are append-with-tombstone rather than edits. Correcting an ' \
                           'assertion stamps superseded_at on it, names the replacement in superseded_by ' \
                           'and records why in note, so the history keeps both what was believed and what ' \
                           'it was corrected to. Those rows are hidden by default; ' \
                           'include_superseded=true shows them, which is how a correction is audited.' \
                           "\n\n" \
                           'No ETag here. The response is not cacheable and carries no validators, ' \
                           'because a history that grows a row whenever a correction lands is not worth ' \
                           'revalidating.',
          'parameters' => [{ '$ref' => '#/components/parameters/IncludeSuperseded' }],
          'responses' => {
            '200' => json_response(
              '200 -- the placement history, oldest first.',
              { '$ref' => '#/components/schemas/OrgPlacementCollection' }
            )
          }.merge(problem_responses(base_url, ORG_READ_ERRORS + %i[not_found]))
        }
      }
    }
  end

  def collection_paths(base_url, api_version)
    {
      "/#{api_version}/clinics" => {
        'summary' => 'The clinics collection.',
        'description' => 'Any method other than GET and POST on this path is answered 405, with a ' \
                         'problem document and an Allow header naming the two that work.',
        'get' => {
          'operationId' => 'listClinics',
          'tags' => ['Clinics'],
          'summary' => 'List clinics, one page at a time.',
          'description' => 'Keyset pagination over a time-ordered UUIDv7 primary key, so pages stay ' \
                           'stable while rows are being inserted -- no OFFSET, no drift, no duplicate ' \
                           'row on page four. Follow the `next` link in the Link header until it is ' \
                           'absent; that, not the size of `data`, is how you know you have reached the ' \
                           'end.',
          'parameters' => [
            { '$ref' => '#/components/parameters/Limit' },
            { '$ref' => '#/components/parameters/Cursor' },
            { '$ref' => '#/components/parameters/StatusFilter' },
            { '$ref' => '#/components/parameters/OrgUnitFilter' },
            { '$ref' => '#/components/parameters/IfNoneMatch' },
            { '$ref' => '#/components/parameters/IfMatchOptional' }
          ],
          'responses' => {
            '200' => json_response(
              '200 -- one page of clinics.',
              { '$ref' => '#/components/schemas/ClinicCollection' },
              headers: etag_header.merge('Link' => { '$ref' => '#/components/headers/Link' })
            ),
            '304' => not_modified_response
          }.merge(problem_responses(base_url,
                                    ORG_READ_ERRORS + %i[invalid_parameter invalid_cursor precondition_failed]))
        },
        'post' => {
          'operationId' => 'createClinic',
          'tags' => ['Clinics'],
          'summary' => 'Create a clinic.',
          'description' => 'Send an Idempotency-Key if the request may be retried -- a timeout tells a ' \
                           'client nothing about whether the clinic was created, and the key is what ' \
                           'turns "retry" into "ask for the same answer again" rather than "create a ' \
                           'second clinic". The identifier is assigned by the server; sending `id` is ' \
                           'an error, not a hint.',
          'parameters' => [{ '$ref' => '#/components/parameters/IdempotencyKey' }],
          'requestBody' => {
            'required' => true,
            'description' => 'The clinic to create.',
            'content' => { MEDIA_JSON => { 'schema' => { '$ref' => '#/components/schemas/ClinicInput' } } }
          },
          'responses' => {
            '201' => json_response(
              '201 -- created. Location carries the new clinic\'s URL and ETag its first entity tag, so ' \
              'a subsequent conditional write needs no extra GET.',
              { '$ref' => '#/components/schemas/Clinic' },
              headers: {
                'Location' => { '$ref' => '#/components/headers/Location' },
                'ETag' => { '$ref' => '#/components/headers/ETag' }
              }
            )
          }.merge(problem_responses(base_url,
                                    ORG_READ_ERRORS +
                                    %i[malformed_json idempotency_key_invalid unsupported_media_type
                                       content_too_large idempotency_key_conflict validation_error
                                       idempotency_key_reused]))
        }
      }
    }
  end

  def clinic_move_path(base_url, api_version)
    {
      "/#{api_version}/clinics/{id}/move" => {
        'summary' => 'Assigning a clinic to a market.',
        'parameters' => [{ '$ref' => '#/components/parameters/ClinicId' }],
        'post' => {
          'operationId' => 'moveClinic',
          'tags' => ['Clinics'],
          'summary' => 'Place a clinic under a unit, or move it to another one.',
          'description' => 'The only writer of a clinic\'s org_unit_id. That column is a cache of the ' \
                           'open row in the placement record, and the cache is only defensible while ' \
                           'exactly one thing writes it: this route opens the placement and updates the ' \
                           'column in one transaction. PUT and PATCH therefore refuse org_unit_id ' \
                           'rather than ignoring it, the same way they refuse `version`.' \
                           "\n\n" \
                           'The same route places a clinic for the first time and moves an already ' \
                           'placed one, because they are the same act -- the first simply has no ' \
                           'previous placement to close. A clinic created through POST /clinics starts ' \
                           'unplaced; nothing guesses a market from its address.' \
                           "\n\n" \
                           'The unit must be one whose level can contain clinics. An area is refused ' \
                           'even though it is an ancestor of markets that can, and the message names ' \
                           'the level rather than the rule, because the rule lives in ' \
                           "/#{api_version}/org-unit-types as data and a new level is a row there." \
                           "\n\n" \
                           'effective_from dates the move and defaults to today. The interval is ' \
                           'half-open, so the previous placement closes on that date and the date ' \
                           'itself belongs to the new one. A move dated on or before the current ' \
                           'placement\'s start is refused at /effective_from: it would erase that ' \
                           'period rather than end it, and erasing a period is a correction, which is a ' \
                           'different act with a different audit trail. Placing a clinic in the unit it ' \
                           'is already in changes nothing and records nothing.' \
                           "\n\n" \
                           'A date in the future is refused too, also at /effective_from. Backdating is ' \
                           'the ordinary case and is fully supported -- a reorganisation is usually ' \
                           'entered after it took effect -- but scheduling one ahead of time is not, ' \
                           'because org_unit_id caches the placement that is open NOW and would start ' \
                           'reporting the new market the moment the request was accepted. The clinic ' \
                           'would then answer with a market it has not moved to yet while its own ' \
                           'placement history correctly said otherwise. Record the move on the day it ' \
                           'takes effect.' \
                           "\n\n" \
                           'A move bumps the clinic\'s version, because org_unit_id is part of the ' \
                           'representation and the version is the entity tag. So a client that read the ' \
                           'clinic before the move holds a stale tag and is refused 412 on its next ' \
                           'write -- which is correct, since it is editing a clinic that has since ' \
                           'changed hands.' \
                           "\n\n" \
                           'If-Match is required and there is no Idempotency-Key: If-Match already ' \
                           'makes a retry safe, because the version the first attempt consumed no ' \
                           'longer matches.',
          'parameters' => [{ '$ref' => '#/components/parameters/IfMatchRequired' }],
          'requestBody' => {
            'required' => true,
            'description' => 'The unit to place the clinic under, and the date it takes effect.',
            'content' => { MEDIA_JSON => { 'schema' => { '$ref' => '#/components/schemas/ClinicMove' } } }
          },
          'responses' => {
            '200' => json_response(
              '200 -- the clinic after the move, carrying its new org_unit_id. ETag carries the bumped ' \
              'entity tag.',
              { '$ref' => '#/components/schemas/Clinic' },
              headers: etag_header
            )
          }.merge(problem_responses(base_url, CLINIC_MOVE_ERRORS))
        }
      }
    }
  end

  def clinic_placements_path(base_url, api_version)
    {
      "/#{api_version}/clinics/{id}/placements" => {
        'summary' => 'Which market a clinic has been in, and when.',
        'parameters' => [{ '$ref' => '#/components/parameters/ClinicId' }],
        'get' => {
          'operationId' => 'listClinicPlacements',
          'tags' => ['Clinics'],
          'summary' => 'Read a clinic\'s placement history.',
          'description' => 'org_unit_id answers where a clinic sits now. This answers where it has sat.' \
                           "\n\n" \
                           'It exists instead of an as-of parameter on the collection, and that was a ' \
                           'deliberate trade. "Which area was this clinic in last March" is a question ' \
                           'about one clinic, and answering it here costs nothing. Answering it as ' \
                           "GET /#{api_version}/clinics?as_of= would make every page, every cache " \
                           'validator and every access rule temporal, to serve a question nobody asks ' \
                           'of a whole collection.' \
                           "\n\n" \
                           'One row per assertion, oldest first, each with a half-open interval ' \
                           '[effective_from, effective_to). The open one has effective_to null and ' \
                           'there is at most one; its parent_id is the clinic\'s org_unit_id, and that ' \
                           'agreement is what the integrity view checks.' \
                           "\n\n" \
                           'Note that this is the history of the clinic\'s own edge -- which market it ' \
                           'was in. If that market itself moved between areas, that is a separate edge ' \
                           "with its own history, at /#{api_version}/org-units/{id}/placements. A full " \
                           'as-of ancestry is the composition of both, which is why no stored path ' \
                           'answers it.' \
                           "\n\n" \
                           'Corrections are append-with-tombstone: superseded rows are hidden unless ' \
                           'include_superseded=true. No ETag, for the same reason as the org-unit ' \
                           'history -- a list that grows a row whenever a correction lands is not worth ' \
                           'revalidating.',
          'parameters' => [{ '$ref' => '#/components/parameters/IncludeSuperseded' }],
          'responses' => {
            '200' => json_response(
              '200 -- the placement history, oldest first. Empty for a clinic that has never been placed.',
              { '$ref' => '#/components/schemas/OrgPlacementCollection' }
            )
          }.merge(problem_responses(base_url, ORG_READ_ERRORS + %i[not_found]))
        }
      }
    }
  end

  def member_paths(base_url, api_version)
    id_param = { '$ref' => '#/components/parameters/ClinicId' }
    if_match = { '$ref' => '#/components/parameters/IfMatchRequired' }

    write_response = lambda do |verb|
      json_response(
        "200 -- the clinic after the #{verb}. ETag carries the new entity tag, so the next conditional " \
        'write needs no re-read.',
        { '$ref' => '#/components/schemas/Clinic' },
        headers: etag_header
      )
    end

    # ORG_READ_ERRORS is not org-specific despite the name: it is the set every
    # authenticated /v1 route can emit, and these routes became authenticated
    # and rate limited after this list was first written.
    write_errors = ORG_READ_ERRORS +
                   %i[malformed_json unsupported_media_type content_too_large not_found
                      precondition_failed precondition_required validation_error]

    # The delete carries 409 on top of those. It is the one clinic write that is
    # a transaction -- it removes the placement history alongside the row -- so
    # it is the one that can lose a write-write race rather than a version check.
    delete_errors = (write_errors + %i[conflict]).freeze

    {
      "/#{api_version}/clinics/{id}" => {
        'summary' => 'A single clinic.',
        'description' => 'Any method other than GET, PUT, PATCH and DELETE on this path is answered 405, ' \
                         'with a problem document and an Allow header naming the four that work.',
        'parameters' => [id_param],
        'get' => {
          'operationId' => 'getClinic',
          'tags' => ['Clinics'],
          'summary' => 'Fetch a clinic.',
          'description' => 'The ETag on the response is the clinic\'s version in quotes. Keep it: every ' \
                           'write to this resource requires it in If-Match.',
          'parameters' => [
            { '$ref' => '#/components/parameters/IfNoneMatch' },
            { '$ref' => '#/components/parameters/IfMatchOptional' }
          ],
          'responses' => {
            '200' => json_response('200 -- the clinic.', { '$ref' => '#/components/schemas/Clinic' },
                                   headers: etag_header),
            '304' => not_modified_response
          }.merge(problem_responses(base_url, ORG_READ_ERRORS + %i[not_found precondition_failed]))
        },
        'put' => {
          'operationId' => 'replaceClinic',
          'tags' => ['Clinics'],
          'summary' => 'Replace a clinic.',
          'description' => 'A full replacement: every member you omit is unset, not left alone. ' \
                           'If-Match is required. `created_at` is kept from the stored row rather than ' \
                           'taken from the request, because a replace that rewrote it would make the ' \
                           'resource look newly created.',
          'parameters' => [if_match],
          'requestBody' => {
            'required' => true,
            'description' => 'The complete replacement document.',
            'content' => { MEDIA_JSON => { 'schema' => { '$ref' => '#/components/schemas/ClinicInput' } } }
          },
          'responses' => { '200' => write_response.call('replace') }
                         .merge(problem_responses(base_url, write_errors))
        },
        'patch' => {
          'operationId' => 'patchClinic',
          'tags' => ['Clinics'],
          'summary' => 'Partially update a clinic.',
          'description' => 'The patch is applied to the current representation, and the result is ' \
                           'validated as a whole document -- so a patch can fail on a field it never ' \
                           'mentioned. If-Match is required here for a stronger reason than on PUT: ' \
                           'merge patch replaces arrays wholesale, so an unconditional patch touching ' \
                           'hours silently discards a concurrent edit to it.',
          'parameters' => [if_match],
          'requestBody' => {
            'required' => true,
            'description' => 'An RFC 7396 JSON Merge Patch. Media type is ' \
                             "#{MEDIA_MERGE_PATCH}; sending application/json is a 415. A member set to " \
                             'null DELETES that member rather than setting it to null, and arrays are ' \
                             'REPLACED wholesale rather than merged -- notably `hours`, where patching ' \
                             'one day means sending the whole week.',
            'content' => { MEDIA_MERGE_PATCH => { 'schema' => { '$ref' => '#/components/schemas/ClinicMergePatch' } } }
          },
          'responses' => { '200' => write_response.call('patch') }
                         .merge(problem_responses(base_url, write_errors))
        },
        'delete' => {
          'operationId' => 'deleteClinic',
          'tags' => ['Clinics'],
          'summary' => 'Delete a clinic.',
          'description' => 'Requires If-Match, for the same reason the other writes do: deleting a row ' \
                           'someone else has just edited destroys work that was never seen. There is no ' \
                           'body on the response, and no Content-Type either -- a content type on an ' \
                           'empty body misleads clients that branch on it.' \
                           "\n\n" \
                           'The clinic\'s placement history goes with it. Those rows are keyed by clinic ' \
                           'id and nothing else can reach them once the clinic is gone, so leaving them ' \
                           'would strand a row per placement where no integrity view could see it -- ' \
                           'both of the others start from the subject table, and the subject is what was ' \
                           'just removed. The two happen in one transaction, which is also why this is ' \
                           'the only clinic write that can answer 409.' \
                           "\n\n" \
                           'This is a hard delete. Retiring a clinic that has history is what the status ' \
                           'codes are for; an org unit retires rather than deletes for exactly that ' \
                           'reason, because placements name it by id and an id resolving to nothing ' \
                           'turns a historical answer into a gap.',
          'parameters' => [if_match],
          'responses' => {
            '204' => { 'description' => '204 -- deleted, with its placement history. No body.' }
          }.merge(problem_responses(base_url, delete_errors))
        }
      }
    }
  end

  # ---------------------------------------------------------------------------
  # The document
  # ---------------------------------------------------------------------------

  def description
    <<~TEXT.strip
      Clinic and organization operations for Crescendo.

      This document is generated from the running application rather than maintained
      by hand, so it describes the API you are talking to and not a version of it
      that someone remembered to update.

      Two resources. Clinics are paginated, because there will eventually be
      thousands of them. The organization tree above them is not, because it is tens
      of rows and half a tree is not a useful page. Its shape is data rather than
      schema: the levels come from /v1/org-unit-types, so a tier added between two
      existing ones is a row rather than a client release, and a client that
      hardcodes "market" is a client that breaks that day.

      Three conventions run through every endpoint.

      Conditional requests. Every representation carries a strong ETag. Reads accept
      If-None-Match and answer 304; writes to a clinic REQUIRE If-Match and answer
      428 without it, because an unconditional write on a resource two coordinators
      edit is a lost update by construction. The tags are strong because RFC 9110
      13.1.1 defines If-Match using strong comparison, under which a weak validator
      can never match.

      Idempotency. POST accepts an Idempotency-Key so that a retry after a timeout
      asks for the same answer instead of creating a second clinic.

      Errors. Every non-2xx is an RFC 9457 problem document served as
      application/problem+json. Branch on `type`, which is stable; `title` and
      `detail` are prose. Validation failures add an `errors` array of
      {detail, pointer} -- an extension this API mints, since IANA registers no
      validation problem type.
    TEXT
  end

  def tags
    [
      { 'name' => 'Health', 'description' => 'Liveness and readiness. The status code is the contract.' },
      { 'name' => 'Discovery', 'description' => 'The API catalog and this description.' },
      { 'name' => 'Reference', 'description' => 'Reference data that clients render rather than hardcode.' },
      { 'name' => 'Clinics', 'description' => 'The clinics resource.' },
      { 'name' => 'Organization',
        'description' => 'The tree above clinics, its levels, and the record of where each unit has sat.' }
    ]
  end

  def document(base_url, api_version)
    {
      'openapi' => SPEC_VERSION,
      'info' => {
        'title' => 'Crescendo API',
        'version' => api_version,
        'description' => description
      },
      'servers' => [{ 'url' => base_url, 'description' => 'This deployment.' }],
      'tags' => tags,
      'paths' => health_paths(base_url)
                 .merge(discovery_paths(base_url))
                 .merge(auth_paths(base_url, api_version))
                 .merge(reference_paths(base_url, api_version))
                 .merge(collection_paths(base_url, api_version))
                 .merge(member_paths(base_url, api_version))
                 .merge(clinic_move_path(base_url, api_version))
                 .merge(clinic_placements_path(base_url, api_version))
                 .merge(org_paths(base_url, api_version)),
      'components' => components(base_url, api_version)
    }
  end

  # ---------------------------------------------------------------------------
  # The catalog
  # ---------------------------------------------------------------------------

  # RFC 9727 requires the api-catalog document to be an RFC 9264 linkset, and
  # RFC 9264 is strict about two things that are easy to get wrong: `linkset` is
  # the sole top-level member and holds an ARRAY of link context objects, and
  # every link relation's value is an ARRAY of link target objects -- both even
  # when there is exactly one. A client that unwraps a single object breaks the
  # day a second target appears, so we never give it the chance.
  #
  # The anchor is the API's own URI, not the catalog's. Hanging `service-desc`
  # off the catalog would assert that the OpenAPI document describes the
  # catalog, which is not what it describes.
  #
  # There is no `service-doc` link. RFC 9727 wants one, but nothing here serves
  # human documentation, and a catalog is a set of promises about where things
  # are -- advertising a URL that 404s is worse than admitting the docs are not
  # published yet. Set API_DOCS_URL and it appears.
  def catalog(base_url, api_version)
    api_uri = "#{base_url}/#{api_version}"

    docs_url = ENV['API_DOCS_URL']

    context = {
      'anchor' => api_uri,
      'service-desc' => [
        {
          'href' => "#{base_url}/openapi.json",
          'type' => MEDIA_JSON,
          'title' => 'OpenAPI 3.1 description of the Crescendo API'
        }
      ],
      # RFC 9727 Appendix A.1 uses `status` for exactly this: where to ask
      # whether the API is currently able to serve.
      'status' => [
        {
          'href' => "#{base_url}/health/ready",
          'type' => MEDIA_JSON,
          'title' => 'Readiness of this deployment'
        }
      ]
    }

    if docs_url
      context['service-doc'] = [
        { 'href' => docs_url, 'type' => 'text/html', 'title' => 'Human documentation for the Crescendo API' }
      ]
    end

    { 'linkset' => [context] }
  end
end
