# ABOUTME: Generates the OpenAPI 3.1 description and the RFC 9264 linkset served at /.well-known/api-catalog.
# ABOUTME: Fields come from Store and Clinic, errors from Problem, so the description cannot drift from the code.

# frozen_string_literal: true

require 'json'

require_relative 'clinic'
require_relative 'idempotency'
require_relative 'identity'
require_relative 'password'
require_relative 'problem'
require_relative 'store'

# The API description is generated, not written.
#
# A hand-maintained YAML file is a second statement of the same facts, and the
# two diverge the first week someone is in a hurry. Everything here that *can*
# be read off the code is read off the code: the field list comes from
# Store::CLINIC_COLUMNS, the writable subset and every pattern and bound come
# from Clinic, and the error catalogue comes from Problem::TYPES. What remains
# hand-written is prose -- summaries, descriptions, the reasons behind a header
# -- which is the part that has no machine-readable source.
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

  CLINIC_FIELDS = clinic_fields.freeze
  STATUS_FIELDS = status_fields.freeze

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
      'IfMatchRequired' => {
        'name' => 'If-Match', 'in' => 'header', 'required' => true,
        'description' => 'The ETag from a GET of this clinic. Required, not optional: an unconditional ' \
                         'write on a resource two coordinators edit is a lost update by construction, ' \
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
                         'stored response instead of creating a second clinic. The record is kept for ' \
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
        'description' => 'A strong entity tag for this representation. For a clinic it is the `version` ' \
                         'member in quotes, so it changes on exactly the writes that change the ' \
                         'resource; for a collection or a static document it is a digest. Never weak: ' \
                         'If-Match requires strong comparison, and an API that served weak tags while ' \
                         'requiring If-Match would fail every write.',
        'schema' => { 'type' => 'string', 'example' => '"7"' }
      },
      'Location' => {
        'description' => 'Absolute URL of the created clinic. Built from the configured base URL rather ' \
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
          }.merge(problem_responses(base_url, %i[precondition_failed internal_error]))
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
                                    %i[invalid_parameter invalid_cursor precondition_failed internal_error]))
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
                                    %i[malformed_json idempotency_key_invalid unsupported_media_type
                                       idempotency_key_conflict validation_error idempotency_key_reused
                                       internal_error]))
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

    write_errors = %i[malformed_json unsupported_media_type not_found precondition_failed
                      precondition_required validation_error internal_error]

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
          }.merge(problem_responses(base_url, %i[not_found precondition_failed internal_error]))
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
                           'empty body misleads clients that branch on it.',
          'parameters' => [if_match],
          'responses' => {
            '204' => { 'description' => '204 -- deleted. No body.' }
          }.merge(problem_responses(base_url,
                                    %i[not_found precondition_failed precondition_required internal_error]))
        }
      }
    }
  end

  # ---------------------------------------------------------------------------
  # The document
  # ---------------------------------------------------------------------------

  def description
    <<~TEXT.strip
      Clinic operations for Crescendo.

      This document is generated from the running application rather than maintained
      by hand, so it describes the API you are talking to and not a version of it
      that someone remembered to update.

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
      { 'name' => 'Clinics', 'description' => 'The clinics resource.' }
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
                 .merge(member_paths(base_url, api_version)),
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
