# ABOUTME: Tests for the generated OpenAPI description and the RFC 9264 api-catalog linkset.
# ABOUTME: The centrepiece is the anti-drift suite -- the document must match the routes Roda serves.

# frozen_string_literal: true

require_relative '../test_helper'

require 'date'
require 'json'

require File.join(TestSupport::ROOT, 'api.rb')

# Everything the assertions below share lives here rather than at the top level,
# so that running this file alongside the rest of the suite cannot collide with
# another file's constants. Constants of an included module resolve unqualified
# in the including class, so the test bodies stay readable.
module DocumentHelpers
  # One document for every assertion below. Building it once is not an
  # optimisation -- it is the point. A document that is cheap to rebuild but
  # different each time would let a test pass against a document no client will
  # ever be served.
  DOCUMENT = OpenAPI.document(API::BASE_URL, API::API_VERSION).freeze
  CATALOG  = OpenAPI.catalog(API::BASE_URL, API::API_VERSION).freeze

  # The methods a client can reach a resource with. HEAD and OPTIONS are
  # excluded deliberately: Rack answers HEAD from the GET handler, and neither
  # is described per-operation in OpenAPI, so probing them proves nothing.
  HTTP_METHODS = %w[get post put patch delete].freeze

  # Every documented operation as [method, path], e.g. ['get', '/v1/clinics'].
  def operations
    DOCUMENT['paths'].flat_map do |path, item|
      item.keys.select { |k| HTTP_METHODS.include?(k) }.map { |method| [method, path] }
    end
  end

  def operation(method, path)
    DOCUMENT.dig('paths', path, method) or raise "no documented #{method.upcase} #{path}"
  end

  # Walks the whole document and yields every value that is a Hash, so a test
  # can look for $ref, or for a shape, wherever it happens to be nested.
  def each_node(node = DOCUMENT, &block)
    case node
    when Hash
      block.call(node)
      node.each_value { |v| each_node(v, &block) }
    when Array
      node.each { |v| each_node(v, &block) }
    end
  end

  def refs
    found = []
    each_node { |node| found << node['$ref'] if node['$ref'].is_a?(String) }
    found
  end

  def resolve_ref(ref)
    ref.delete_prefix('#/').split('/').reduce(DOCUMENT) do |node, segment|
      return nil unless node.is_a?(Hash)

      node[segment]
    end
  end
end

# =============================================================================
# Structural validity
# =============================================================================

class OpenAPIDocumentTest < Minitest::Test
  include DocumentHelpers

  def test_document_serialises_to_json_and_round_trips
    round_tripped = JSON.parse(JSON.generate(DOCUMENT))

    assert_equal DOCUMENT, round_tripped
  end

  def test_declares_openapi_3_1_0
    assert_equal '3.1.0', DOCUMENT['openapi']
  end

  def test_info_carries_a_title_a_real_description_and_a_version
    info = DOCUMENT['info']

    assert_equal 'Crescendo API', info['title']
    assert_equal API::API_VERSION, info['version']
    assert_operator info['description'].length, :>, 200, 'info.description is a stub, not a description'
  end

  def test_servers_advertise_the_configured_base_url
    assert_equal [{ 'url' => API::BASE_URL }], DOCUMENT['servers'].map { |s| s.slice('url') }
  end

  def test_every_ref_resolves_to_something_that_exists
    refs.uniq.each do |ref|
      assert_match(%r{\A#/components/}, ref, "#{ref} is not a local component reference")
      refute_nil resolve_ref(ref), "#{ref} does not resolve"
    end
  end

  def test_the_document_actually_uses_refs_rather_than_inlining_everything
    refute_empty refs
  end

  def test_every_operation_has_an_id_a_summary_and_a_description
    seen = []
    operations.each do |method, path|
      op = operation(method, path)

      refute_nil op['operationId'], "#{method.upcase} #{path} has no operationId"
      refute_nil op['summary'], "#{method.upcase} #{path} has no summary"
      assert_operator op['description'].to_s.length, :>, 40, "#{method.upcase} #{path} has a stub description"
      seen << op['operationId']
    end

    assert_equal seen.uniq, seen, 'operationId values must be unique'
  end

  # A 500 can come out of any handler, because the error handler in api.rb is
  # global. An operation that does not say so is lying by omission.
  def test_every_operation_documents_the_internal_error_it_can_always_produce
    operations.each do |method, path|
      assert operation(method, path)['responses'].key?('500'), "#{method.upcase} #{path} omits 500"
    end
  end
end

# =============================================================================
# Derivation -- the schemas are generated from Store, not retyped
# =============================================================================

class OpenAPISchemaDerivationTest < Minitest::Test
  include DocumentHelpers

  def schema(name) = DOCUMENT.dig('components', 'schemas', name)

  def test_clinic_properties_are_exactly_the_stored_columns
    assert_equal Store::CLINIC_COLUMNS.map(&:to_s), schema('Clinic')['properties'].keys
  end

  # Clinic.render keeps nulls rather than dropping them, so every column is
  # always present in a representation -- which is what `required` means.
  def test_clinic_requires_every_column
    assert_equal Store::CLINIC_COLUMNS.map(&:to_s).sort, schema('Clinic')['required'].sort
  end

  def test_clinic_input_is_the_stored_columns_minus_the_server_owned_ones
    expected = (Store::CLINIC_COLUMNS - OpenAPI::SERVER_OWNED).map(&:to_s)

    assert_equal expected, schema('ClinicInput')['properties'].keys
  end

  def test_clinic_status_properties_are_exactly_the_stored_status_columns
    assert_equal Store::STATUS_COLUMNS.map(&:to_s), schema('ClinicStatus')['properties'].keys
  end

  # The merge patch document is the input document with every member nullable,
  # because RFC 7396 gives null the meaning "delete this member".
  def test_merge_patch_schema_covers_the_same_members_and_requires_none
    assert_equal schema('ClinicInput')['properties'].keys, schema('ClinicMergePatch')['properties'].keys
    assert_nil schema('ClinicMergePatch')['required']
  end

  def test_input_and_patch_documents_reject_unknown_members
    %w[ClinicInput ClinicMergePatch].each do |name|
      assert_equal false, schema(name)['additionalProperties'], "#{name} accepts unknown members"
    end
  end

  # The CHECK constraints in the migration are the authoritative bounds. These
  # spot-check that they were mirrored rather than approximated.
  def test_constraints_mirror_the_database_check_constraints
    props = schema('Clinic')['properties']

    assert_equal 200, props['name']['maxLength']
    assert_equal 0, props['capacity']['minimum']
    assert_equal 10_000, props['capacity']['maximum']
    assert_equal 1, props['version']['minimum']
    assert_equal(-90, props['latitude']['minimum'])
    assert_equal 90, props['latitude']['maximum']
    assert_equal(-180, props['longitude']['minimum'])
    assert_equal 180, props['longitude']['maximum']
    assert_equal '^[A-Z]{2}$', props['addr_country']['pattern']
    assert_equal '^\\+[1-9][0-9]{1,14}$', props['phone']['pattern']
    assert_equal '^[0-9]{10}$', props['npi']['pattern']
  end

  # Nullability is not decoration: a client generating types from this document
  # gets it wrong in exactly the places the database allows NULL.
  def test_nullable_columns_are_typed_nullable_and_non_null_columns_are_not
    props = schema('Clinic')['properties']

    %w[npi cost_center addr_line2 latitude longitude fax email opened_on closed_on].each do |column|
      assert_includes Array(props[column]['type']), 'null', "#{column} should admit null"
    end

    %w[id name status capacity time_zone addr_line1 addr_postal_code phone created_at updated_at version].each do |column|
      refute_includes Array(props[column]['type']), 'null', "#{column} should not admit null"
    end
  end

  def test_an_undescribed_column_is_a_loud_failure_rather_than_a_silent_omission
    error = assert_raises(ArgumentError) do
      OpenAPI.property_schema(:service_lines, OpenAPI::CLINIC_FIELDS)
    end

    assert_match(/service_lines/, error.message)
  end

  # ---------------------------------------------------------------------------
  # The organization tree, derived from Org the way the clinic schemas are
  # derived from Store
  # ---------------------------------------------------------------------------

  def test_org_schemas_carry_exactly_the_columns_org_stores
    {
      'OrgUnit' => Org::UNIT_COLUMNS,
      'OrgUnitType' => Org::TYPE_COLUMNS,
      'OrgPlacement' => Org::PLACEMENT_COLUMNS
    }.each do |name, columns|
      assert_equal columns.map(&:to_s), schema(name)['properties'].keys, "#{name} does not match its columns"
      assert_equal columns.map(&:to_s).sort, schema(name)['required'].sort,
                   "#{name} renders every column, so every column is required"
    end
  end

  # effective_from is the one member of the create body that is not a column of
  # org_units: it dates the placement the unit is created with, and the two are
  # written in one transaction.
  def test_the_org_unit_input_is_the_stored_columns_minus_the_server_owned_ones_plus_the_placement_date
    expected = (Org::UNIT_COLUMNS - OpenAPI::ORG_UNIT_SERVER_OWNED).map(&:to_s) + ['effective_from']

    assert_equal expected, schema('OrgUnitInput')['properties'].keys
  end

  # The narrowness is the point: parent_id has exactly one writer, and it is not
  # this route.
  def test_the_org_unit_patch_can_change_nothing_structural
    patchable = schema('OrgUnitMergePatch')['properties'].keys

    assert_equal %w[name code], patchable
    OpenAPI::ORG_UNIT_STRUCTURAL.each do |member|
      refute_includes patchable, member.to_s, "#{member} must not be patchable"
    end
    assert_nil schema('OrgUnitMergePatch')['required']
  end

  def test_the_move_body_takes_a_parent_and_a_date_and_nothing_else
    move = schema('OrgUnitMove')

    assert_equal %w[parent_id effective_from], move['properties'].keys
    assert_equal %w[parent_id], move['required']
    assert_equal false, move['additionalProperties']
  end

  def test_the_org_input_and_patch_documents_reject_unknown_members
    %w[OrgUnitInput OrgUnitMergePatch].each do |name|
      assert_equal false, schema(name)['additionalProperties'], "#{name} accepts unknown members"
    end
  end

  def test_org_nullable_columns_are_typed_nullable_and_non_null_columns_are_not
    props = schema('OrgUnit')['properties']

    %w[code parent_id retired_at].each do |column|
      assert_includes Array(props[column]['type']), 'null', "#{column} should admit null"
    end

    %w[id unit_type name path depth is_root created_at updated_at version].each do |column|
      refute_includes Array(props[column]['type']), 'null', "#{column} should not admit null"
    end
  end

  def test_an_undescribed_org_column_is_a_loud_failure_too
    [OpenAPI::ORG_UNIT_FIELDS, OpenAPI::ORG_TYPE_FIELDS, OpenAPI::ORG_PLACEMENT_FIELDS].each do |registry|
      error = assert_raises(ArgumentError) { OpenAPI.property_schema(:leader_user_id, registry) }

      assert_match(/leader_user_id/, error.message)
    end
  end

  # The prose is the half of this document that has no machine-readable source,
  # so the reasoning that would otherwise live only in a commit message is
  # pinned here. Each of these is a question a client would otherwise have to
  # ask a human.
  def test_the_document_explains_the_decisions_a_client_cannot_infer
    unit = schema('OrgUnit')
    collection = DOCUMENT.dig('paths', "/#{API::API_VERSION}/org-units", 'get', 'description')
    move = DOCUMENT.dig('paths', "/#{API::API_VERSION}/org-units/{id}/move", 'post', 'description')
    history = DOCUMENT.dig('paths', "/#{API::API_VERSION}/org-units/{id}/placements", 'get', 'description')
    retire = DOCUMENT.dig('paths', "/#{API::API_VERSION}/org-units/{id}", 'delete', 'description')

    assert_match(/not paginated/i, collection)
    assert_match(/half a tree/i, collection)
    assert_match(/only writer of parent_id/i, move)
    assert_match(/ids/, unit.dig('properties', 'path', 'description'))
    assert_match(/placements/, unit.dig('properties', 'path', 'description'))
    assert_match(/half-open/i, history)
    assert_match(/superseded_by/, history)
    assert_match(/not delete/i, retire)
  end
end

# =============================================================================
# Derivation -- the error responses are generated from Problem::TYPES
# =============================================================================

class OpenAPIProblemDerivationTest < Minitest::Test
  include DocumentHelpers

  def responses = DOCUMENT.dig('components', 'responses')

  def test_every_problem_type_has_a_reusable_response
    Problem::TYPES.each_key do |slug|
      name = OpenAPI.response_name(slug)

      refute_nil responses[name], "Problem::TYPES[:#{slug}] has no response component"
    end
  end

  # The type URI is the member clients branch on. Comparing against a body the
  # real builder produced is the only way to know the document is telling the
  # truth about it.
  # readOnly in a request body means "the client must omit this". A required
  # member that also says readOnly instructs a generator to drop the only field
  # the request needs, and the flag arrives by inheritance from the response
  # representation rather than by anyone writing it -- so it is worth pinning
  # for every request schema, not just the one where it happened.
  def test_no_required_request_member_is_marked_read_only
    %w[ClinicInput ClinicMove OrgUnitInput OrgUnitMove Credentials].each do |name|
      schema = DOCUMENT.dig('components', 'schemas', name)
      next if schema.nil?

      schema.fetch('required', []).each do |member|
        refute schema.dig('properties', member, 'readOnly'),
               "#{name}.#{member} is required but marked readOnly, so a generator would omit it"
      end
    end
  end

  def test_documented_type_uris_are_the_ones_problem_actually_emits
    Problem::TYPES.each_key do |slug|
      _status, body = Problem.build(slug, instance: '/v1/clinics')
      emitted = JSON.parse(body)
      example = responses[OpenAPI.response_name(slug)]
                .dig('content', Problem::MEDIA_TYPE, 'example')

      assert_equal emitted['type'], example['type'], "type URI for :#{slug} does not match Problem"
      assert_equal emitted['title'], example['title'], "title for :#{slug} does not match Problem"
      assert_equal emitted['status'], example['status'], "status for :#{slug} does not match Problem"
    end
  end

  # RFC 9110 15.5.6. The drift suite asserts the app really sends it, and that
  # what it sends is the documented method set, so the two cannot part company.
  def test_the_method_not_allowed_response_documents_its_allow_header
    response = responses[OpenAPI.response_name(:method_not_allowed)]

    assert_includes response.fetch('headers', {}).keys, 'Allow'
  end

  def test_every_error_response_uses_the_problem_media_type
    responses.each do |name, response|
      assert response.dig('content', Problem::MEDIA_TYPE), "#{name} does not serve #{Problem::MEDIA_TYPE}"
    end
  end

  # RFC 9457 3.1: type, title, status, detail, instance.
  def test_the_problem_schema_matches_rfc_9457
    props = DOCUMENT.dig('components', 'schemas', 'Problem', 'properties')

    assert_equal %w[type title status detail instance], props.keys
    assert_equal 'uri-reference', props['type']['format']
  end

  # The errors array is ours, not IANA's, and the document has to say so.
  def test_the_validation_problem_documents_the_errors_extension_as_an_extension
    validation = DOCUMENT.dig('components', 'schemas', 'ValidationProblem')
    member = validation.dig('properties', 'errors', 'items')

    assert_includes validation['allOf'].to_s, 'Problem'
    assert_equal %w[detail pointer], member['properties'].keys
    assert_match(/extension/i, validation['description'])
    assert_match(/IANA/, validation['description'])
  end

  # :conflict was added to the registry after this generator was written and had
  # to appear without one being edited. It also lands on 409, which
  # idempotency_key_conflict already occupied, so the shared-status branch is
  # what actually renders it -- and a client is told to branch on `type`.
  def test_a_status_shared_by_two_problem_types_names_both_and_exemplifies_each
    response = DOCUMENT.dig('paths', "/#{API::API_VERSION}/org-units", 'post', 'responses', '409')
    examples = response.dig('content', Problem::MEDIA_TYPE, 'examples')

    assert_equal %w[conflict idempotency_key_conflict].sort, examples.keys.sort
    assert_match(/branch on the `type` member/i, response['description'])
    examples.each_value { |example| assert_equal 409, example['value']['status'] }
  end

  def test_validation_responses_carry_the_validation_problem_schema
    schema = DOCUMENT.dig('components', 'responses', OpenAPI.response_name(:validation_error),
                          'content', Problem::MEDIA_TYPE, 'schema')

    assert_equal '#/components/schemas/ValidationProblem', schema['$ref']
  end
end

# =============================================================================
# Headers and media types -- the parts a client cannot guess
# =============================================================================

class OpenAPIHeaderDocumentationTest < Minitest::Test
  include DocumentHelpers

  def member_path = "/#{API::API_VERSION}/clinics/{id}"
  def collection_path = "/#{API::API_VERSION}/clinics"

  def header_names(method, path)
    (operation(method, path)['responses'].values.flat_map { |r| (r['headers'] || {}).keys } +
      resolved_response_headers(method, path)).uniq
  end

  def resolved_response_headers(method, path)
    operation(method, path)['responses'].values.filter_map do |response|
      resolve_ref(response['$ref'])&.fetch('headers', nil)&.keys if response['$ref']
    end.flatten
  end

  def request_header_names(method, path)
    (operation(method, path)['parameters'] || []).filter_map do |param|
      param = resolve_ref(param['$ref']) if param['$ref']
      param['name'] if param['in'] == 'header'
    end
  end

  def test_etag_is_documented_on_the_responses_that_emit_it
    [['get', member_path], ['put', member_path], ['patch', member_path],
     ['get', collection_path], ['post', collection_path],
     ['get', "/#{API::API_VERSION}/clinic-statuses"],
     ['get', '/openapi.json'], ['get', '/.well-known/api-catalog']].each do |method, path|
      assert_includes header_names(method, path), 'ETag', "#{method.upcase} #{path} does not document ETag"
    end
  end

  def test_location_is_documented_on_the_created_response
    assert_includes operation('post', collection_path)['responses']['201']['headers'].keys, 'Location'
  end

  def test_link_is_documented_on_the_collection_and_explains_the_missing_prev
    header = operation('get', collection_path)['responses']['200']['headers']['Link']
    link = header['$ref'] ? resolve_ref(header['$ref']) : header

    assert_match(/8288/, link['description'])
    assert_match(/prev/, link['description'])
    assert_match(/keyset/i, link['description'])
  end

  def test_if_match_is_required_on_every_unsafe_member_method_and_says_it_is_strong
    %w[put patch delete].each do |method|
      names = request_header_names(method, member_path)

      assert_includes names, 'If-Match', "#{method.upcase} does not document If-Match"

      param = (operation(method, member_path)['parameters'] || [])
              .map { |p| p['$ref'] ? resolve_ref(p['$ref']) : p }
              .find { |p| p['name'] == 'If-Match' }

      assert_equal true, param['required'], 'If-Match must be documented as required'
      assert_match(/strong/i, param['description'])
      assert_match(/9110/, param['description'])
    end
  end

  def test_if_none_match_is_documented_on_the_safe_reads
    assert_includes request_header_names('get', member_path), 'If-None-Match'
    assert_includes request_header_names('get', collection_path), 'If-None-Match'
  end

  # The draft expired. Saying so in the description is the difference between a
  # convention a client can weigh and a standard it cannot check.
  def test_idempotency_key_is_documented_as_an_expired_draft
    param = (operation('post', collection_path)['parameters'] || [])
            .map { |p| p['$ref'] ? resolve_ref(p['$ref']) : p }
            .find { |p| p['name'] == 'Idempotency-Key' }

    refute_nil param, 'POST does not document Idempotency-Key'
    assert_equal false, param['required']
    assert_match(/draft-ietf-httpapi-idempotency-key-header-07/, param['description'])
    assert_match(/expired/i, param['description'])
    assert_match(/2026-04-18/, param['description'])
    refute_match(/\bRFC\s*\d/, param['description'], 'the draft must not be dressed up as an RFC')
  end

  def test_patch_uses_the_merge_patch_media_type_and_explains_its_semantics
    body = operation('patch', member_path)['requestBody']

    assert_equal ['application/merge-patch+json'], body['content'].keys
    assert_match(/7396/, body['description'])
    assert_match(/null/, body['description'])
    assert_match(/hours/, body['description'])
  end

  def test_put_and_post_take_plain_json
    assert_equal ['application/json'], operation('put', member_path)['requestBody']['content'].keys
    assert_equal ['application/json'], operation('post', collection_path)['requestBody']['content'].keys
  end
end

# =============================================================================
# The input schema against the validator that actually runs
# =============================================================================

class OpenAPIInputSchemaMatchesValidatorTest < APITest
  include DocumentHelpers

  def status_index
    Store.list_clinic_statuses(include_retired: true).to_h { |s| [s[:code], s] }
  end

  def symbolize(hash) = hash.to_h { |k, v| [k.to_sym, v] }

  def input_schema = DOCUMENT.dig('components', 'schemas', 'ClinicInput')

  def test_the_documented_required_members_are_the_ones_the_validator_demands
    input_schema['required'].each do |member|
      body = symbolize(valid_clinic).reject { |k, _| k.to_s == member }
      errors = Clinic.validate(body, status_index: status_index)

      assert_includes errors.map { |e| e[:pointer] }, "/#{member}",
                      "the document requires #{member} but the validator does not"
    end
  end

  # The members the document leaves out of the input body are the ones the
  # validator refuses to accept from a client. Any other omission would be a
  # field a client can send and cannot discover.
  def test_the_members_left_out_of_the_input_body_are_rejected_by_the_validator
    omitted = Store::CLINIC_COLUMNS.map(&:to_s) - input_schema['properties'].keys

    refute_empty omitted
    omitted.each do |member|
      errors = Clinic.validate(symbolize(valid_clinic).merge(member.to_sym => 'x'), status_index: status_index)

      assert_includes errors.map { |e| e[:pointer] }, "/#{member}",
                      "#{member} is undocumented but the validator accepts it"
    end
  end

  def test_a_body_carrying_only_the_documented_required_members_validates
    body = symbolize(valid_clinic).select { |k, _| input_schema['required'].include?(k.to_s) }
    body[:opened_on] = valid_clinic['opened_on'] # 'open' requires an open date; that rule is data.

    assert_empty Clinic.validate(body, status_index: status_index)
  end
end

# =============================================================================
# Anti-drift: the document against the routes Roda actually serves
#
# Roda compiles its routing into a block and exposes no route table, so there is
# nothing to introspect. Three checks together close the gap:
#
#   1. Every documented operation is driven against the real app and must not
#      answer 404 or 405 -- the two statuses that mean "there is no such route".
#      That catches a documented operation that does not exist.
#   2. Every method NOT documented for a documented path is driven too, and must
#      answer 404 or 405. That catches a handler added to an existing path --
#      `r.post true` under the member branch -- without a description.
#   3. The route literals in api.rb's source are extracted and must all appear
#      as segments of a documented path. That catches a whole new path.
#
# A member route needs its subject to exist, or its 404 is indistinguishable
# from "unrouted". The fixtures are inserted through Store and Org rather than
# through POST on purpose: a drift probe must not depend on the write path it is
# probing.
#
# One fixture is not enough once there is more than one resource. Substituting a
# clinic's id into /v1/org-units/{id} produces a live route answering 404, which
# this suite would read as "documented but unrouted" -- the failure would be
# real, loud, and about nothing. So the substitution is a per-path map, and a
# templated path with no entry in it raises rather than borrowing whichever id
# came to hand.
# =============================================================================

class OpenAPIRouteDriftTest < APITest
  include DocumentHelpers

  CLINIC_FIXTURE_ID = '019203ff-0000-7000-8000-0000000dr1f7'

  # Its own account rather than the suite's. The probe has to be able to reopen
  # its session mid-test (see drive), and sign_in_default! cannot be called
  # twice -- the second Identity.create collides on the email.
  PROBE_EMAIL = 'route-probe@crescendoaba.example'

  # Bodies are irrelevant to routing: every unsafe member method rejects the
  # request on its precondition before it ever looks at one, so probing cannot
  # mutate the fixtures.
  ROUTED_STATUSES_EXCLUDED = [404, 405].freeze

  def setup
    super
    # Every route under /v1 is behind a session, and a session is a Redis
    # record. Without one, every probe below answers 401 and every assertion in
    # this class passes without touching the routing it exists to check.
    require_redis!

    Store.insert_clinic(clinic_fixture)
    @org_unit_id = plant_org_tree!
    Identity.create(email: PROBE_EMAIL, full_name: 'Route Probe', role: 'administrator',
                    password: SUITE_PASSWORD)
    open_probe_session!
  end

  def open_probe_session!
    post_json "/#{API::API_VERSION}/auth/session", { 'email' => PROBE_EMAIL, 'password' => SUITE_PASSWORD }
    return if last_response.status == 201

    raise "the probe could not open a session: #{last_response.status} #{last_response.body}"
  end

  def clinic_fixture
    now = Time.now.utc
    {
      id: CLINIC_FIXTURE_ID, name: 'Route Probe Clinic', status: 'open', npi: nil,
      cost_center: nil, capacity: 10, time_zone: 'America/Chicago',
      addr_line1: '1 Probe Way', addr_line2: nil, addr_locality: 'Austin',
      addr_region: 'TX', addr_postal_code: '78701', addr_country: 'US',
      latitude: nil, longitude: nil, phone: '+15125550100', fax: nil,
      email: nil, hours: '[]', opened_on: Date.new(2026, 1, 1), closed_on: nil,
      org_unit_id: nil, created_at: now, updated_at: now, version: 1
    }
  end

  # The org tables are not truncated between tests the way clinics and users
  # are, and only one root may exist, so the tree is cleared before the probe
  # plants its own. The unit is a root: it is the one type that needs no parent,
  # which keeps the fixture a single row.
  def plant_org_tree!
    Store.with do |con|
      con.query('DELETE FROM org_placements')
      con.query('DELETE FROM org_units')
    end
    Org.create!(unit_type: 'organization', name: 'Route Probe Org', parent_id: nil)[:id]
  end

  # An id of the right kind for each templated path. Keyed by the documented
  # path rather than guessed from its segments: a guess would quietly pick
  # something for a path it had never seen, and quietly picking is the failure
  # mode this whole file exists to prevent.
  def fixture_ids
    {
      "/#{API::API_VERSION}/clinics/{id}" => CLINIC_FIXTURE_ID,
      "/#{API::API_VERSION}/clinics/{id}/move" => CLINIC_FIXTURE_ID,
      "/#{API::API_VERSION}/clinics/{id}/placements" => CLINIC_FIXTURE_ID,
      "/#{API::API_VERSION}/org-units/{id}" => @org_unit_id,
      "/#{API::API_VERSION}/org-units/{id}/move" => @org_unit_id,
      "/#{API::API_VERSION}/org-units/{id}/placements" => @org_unit_id
    }
  end

  def concrete(path)
    return path unless path.include?('{id}')

    id = fixture_ids.fetch(path) do
      raise "#{path} is templated but has no fixture id -- add one to fixture_ids, or every probe of " \
            'this path asks about a resource of the wrong kind and reads its 404 as an unrouted path'
    end
    path.sub('{id}', id)
  end

  # Driving every documented operation means driving DELETE /v1/auth/session,
  # which ends the probe's own session -- and an ended session turns every
  # subsequent probe into a 401. A 401 is neither 404 nor 405, so the checks
  # below would keep passing while proving nothing at all about the routes after
  # it. So 401 is read as "the session is gone" rather than as an answer: the
  # session is reopened and the probe repeated. Nothing else under /v1 can
  # produce a 401 here, because the probe is an administrator.
  def drive(method, path)
    send(method, concrete(path))
    if last_response.status == 401
      open_probe_session!
      send(method, concrete(path))
    end
    last_response.status
  end

  def test_every_documented_operation_is_served_by_the_app
    operations.each do |method, path|
      status = drive(method, path)

      refute_includes ROUTED_STATUSES_EXCLUDED, status,
                      "#{method.upcase} #{path} is documented but the app answered #{status}"
    end
  end

  def test_no_undocumented_method_is_served_on_a_documented_path
    DOCUMENT['paths'].each_key do |path|
      documented = DOCUMENT['paths'][path].keys & HTTP_METHODS

      (HTTP_METHODS - documented).each do |method|
        status = drive(method, path)

        assert_includes ROUTED_STATUSES_EXCLUDED, status,
                        "#{method.upcase} #{path} answered #{status} but is not documented"
        next unless status == 405

        # A 405 states the supported method set in Allow. If that set and the
        # documented set disagree, one of them is wrong.
        assert_equal documented.map(&:upcase).sort,
                     last_response.headers['allow'].to_s.split(',').map(&:strip).sort,
                     "the Allow header on #{method.upcase} #{path} does not match the documented methods"
      end
    end
  end

  # Matches the string literals Roda's routing DSL matches on: r.on 'clinics',
  # r.get 'live', and so on. API_VERSION is a constant rather than a literal, so
  # it is contributed separately.
  ROUTE_LITERAL = /\br\.(?:on|is|get|post|put|patch|delete)\s+'([^']+)'/

  # Check 3 matches segments, not paths, so it is blind to a new sub-route whose
  # final segment is already in use elsewhere -- /clinics/{id}/move was invisible
  # to it because /org-units/{id}/move had already contributed 'move'. Nothing
  # extracted from Roda can fix that, since Roda exposes no route table. The
  # expected-set check below is what actually catches it, which is why that list
  # is written out by hand rather than derived from the document.
  def test_every_route_literal_in_the_source_appears_in_a_documented_path
    source = File.read(File.join(TestSupport::ROOT, 'api.rb'))
    literals = source.scan(ROUTE_LITERAL).flatten.uniq
    documented = DOCUMENT['paths'].keys.flat_map { |p| p.split('/') }.reject(&:empty?).uniq

    refute_empty literals, 'the route literal scan found nothing -- it has stopped testing anything'
    assert_empty literals - documented,
                 'api.rb routes on segments that no documented path contains'
  end

  # The forward direction of the same guarantee: a path removed from the
  # document, or renamed, must not pass silently.
  def test_the_documented_path_set_is_the_expected_one
    expected = [
      'get /health/live',
      'get /health/ready',
      'get /.well-known/api-catalog',
      'get /openapi.json',
      "post /#{API::API_VERSION}/auth/session",
      "delete /#{API::API_VERSION}/auth/session",
      "get /#{API::API_VERSION}/me",
      "get /#{API::API_VERSION}/clinic-statuses",
      "get /#{API::API_VERSION}/clinics",
      "post /#{API::API_VERSION}/clinics",
      "get /#{API::API_VERSION}/clinics/{id}",
      "put /#{API::API_VERSION}/clinics/{id}",
      "patch /#{API::API_VERSION}/clinics/{id}",
      "delete /#{API::API_VERSION}/clinics/{id}",
      "post /#{API::API_VERSION}/clinics/{id}/move",
      "get /#{API::API_VERSION}/clinics/{id}/placements",
      "get /#{API::API_VERSION}/org-unit-types",
      "get /#{API::API_VERSION}/org-units",
      "post /#{API::API_VERSION}/org-units",
      "get /#{API::API_VERSION}/org-units/{id}",
      "patch /#{API::API_VERSION}/org-units/{id}",
      "delete /#{API::API_VERSION}/org-units/{id}",
      "post /#{API::API_VERSION}/org-units/{id}/move",
      "get /#{API::API_VERSION}/org-units/{id}/placements"
    ].sort

    assert_equal expected, operations.map { |method, path| "#{method} #{path}" }.sort
  end

  # The description is served by the app it describes, so this is also an
  # end-to-end check that OpenAPI.document survives JSON.generate.
  def test_the_served_document_is_the_generated_one
    get '/openapi.json'

    assert_equal 200, last_response.status
    assert_equal DOCUMENT, JSON.parse(last_response.body)
  end
end

# =============================================================================
# RFC 9264 linkset conformance for /.well-known/api-catalog
# =============================================================================

class OpenAPICatalogTest < Minitest::Test
  include DocumentHelpers

  # service-doc is deliberately absent unless API_DOCS_URL names a real page --
  # see the catalog tests below.
  RELATION_KEYS = %w[service-desc status].freeze

  def contexts = CATALOG['linkset']

  def test_linkset_is_the_sole_member
    assert_equal ['linkset'], CATALOG.keys
  end

  def test_linkset_is_an_array_of_link_contexts
    assert_kind_of Array, contexts
    refute_empty contexts
    contexts.each { |context| assert_kind_of Hash, context }
  end

  # RFC 9264 4.2.1: every relation value is an array of link target objects,
  # even when there is exactly one target. A client that unwraps a single object
  # is a client that breaks the day a second target appears.
  def test_every_relation_value_is_an_array_of_objects_with_an_href
    contexts.each do |context|
      context.except('anchor').each do |relation, targets|
        assert_kind_of Array, targets, "#{relation} is not an array"
        refute_empty targets
        targets.each do |target|
          assert_kind_of Hash, target
          assert target.key?('href'), "a #{relation} target has no href"
          assert_match(%r{\Ahttps?://}, target['href'], "#{relation} href is not absolute")
        end
      end
    end
  end

  def test_anchors_are_absolute_uris
    contexts.each do |context|
      assert_match(%r{\Ahttps?://}, context['anchor'].to_s, 'anchor is not an absolute URI')
    end
  end

  # Per-API metadata hangs off the API's own URI. Anchoring service-desc on the
  # catalog would say "this document describes the catalog", which is false.
  def test_the_api_metadata_is_anchored_on_the_api_not_on_the_catalog
    context = contexts.find { |c| c.key?('service-desc') }

    refute_nil context
    refute_equal "#{API::BASE_URL}/.well-known/api-catalog", context['anchor']
    assert_equal "#{API::BASE_URL}/#{API::API_VERSION}", context['anchor']
  end

  def test_service_desc_points_at_the_openapi_document
    target = contexts.find { |c| c.key?('service-desc') }['service-desc'].first

    assert_equal "#{API::BASE_URL}/openapi.json", target['href']
    assert_equal 'application/json', target['type']
  end

  # RFC 9727 Appendix A.1 uses `status` for the API's health endpoint.
  def test_status_points_at_the_readiness_endpoint
    target = contexts.find { |c| c.key?('status') }['status'].first

    assert_equal "#{API::BASE_URL}/health/ready", target['href']
  end

  def test_every_documented_relation_is_present
    present = contexts.flat_map(&:keys).uniq

    RELATION_KEYS.each { |relation| assert_includes present, relation }
  end

  # A catalog is a set of promises about where things are. Nothing in this
  # repo serves human documentation, so advertising a URL that 404s would make
  # the catalog actively wrong -- worse than incomplete.
  def test_service_doc_is_absent_when_no_docs_url_is_configured
    original = ENV['API_DOCS_URL']
    ENV.delete('API_DOCS_URL')

    catalog = OpenAPI.catalog(API::BASE_URL, API::API_VERSION)
    refute catalog['linkset'].any? { |c| c.key?('service-doc') },
           'the catalog must not advertise documentation that is not published'
  ensure
    ENV['API_DOCS_URL'] = original if original
  end

  def test_service_doc_appears_once_a_docs_url_is_configured
    original = ENV['API_DOCS_URL']
    ENV['API_DOCS_URL'] = 'https://docs.crescendoaba.com/'

    catalog = OpenAPI.catalog(API::BASE_URL, API::API_VERSION)
    target = catalog['linkset'].find { |c| c.key?('service-doc') }['service-doc'].first

    assert_equal 'https://docs.crescendoaba.com/', target['href']
    assert_equal 'text/html', target['type']
  ensure
    original ? ENV['API_DOCS_URL'] = original : ENV.delete('API_DOCS_URL')
  end

  def test_catalog_serialises_to_json_and_round_trips
    assert_equal CATALOG, JSON.parse(JSON.generate(CATALOG))
  end
end

class OpenAPICatalogEndpointTest < APITest
  include DocumentHelpers

  def test_the_served_catalog_is_the_generated_one
    get '/.well-known/api-catalog'

    assert_equal 200, last_response.status
    assert_equal CATALOG, JSON.parse(last_response.body)
    assert_match(%r{\Aapplication/linkset\+json}, last_response.headers['content-type'])
    assert_match(/rfc9727/, last_response.headers['content-type'])
  end
end
