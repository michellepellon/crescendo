# ABOUTME: Drives the real Roda app over rack-test against real DuckDB and Redis.
# ABOUTME: Covers every endpoint's status codes, headers and conditional-request behavior.

# frozen_string_literal: true

require_relative '../test_helper'

# ---------------------------------------------------------------------------
# Health
# ---------------------------------------------------------------------------
class HealthTest < APITest
  # Liveness must not touch a dependency. A liveness probe wired to Redis gets
  # the container killed during someone else's outage.
  def test_live_is_200_and_independent_of_dependencies
    get '/health/live'
    assert_equal 200, last_response.status
    assert_equal 'pass', json_body['status']
  end

  def test_live_is_not_cached
    get '/health/live'
    assert_equal 'no-store', last_response.headers['cache-control']
  end

  def test_ready_reports_each_dependency
    get '/health/ready'
    assert_includes [200, 503], last_response.status
    assert json_body['checks'].key?('duckdb')
    assert json_body['checks'].key?('redis')
  end

  def test_ready_passes_when_dependencies_are_up
    require_redis!
    get '/health/ready'
    assert_equal 200, last_response.status, "expected ready, got #{last_response.body}"
    assert_equal 'pass', json_body['status']
  end

  # The draft that defined application/health+json expired in 2022 and the media
  # type was never registered with IANA, so claiming it would be advertising a
  # type that does not exist.
  def test_health_does_not_claim_an_unregistered_media_type
    get '/health/live'
    assert_equal 'application/json', last_response.headers['content-type']
  end
end

# ---------------------------------------------------------------------------
# Discovery -- RFC 9727 api-catalog as an RFC 9264 linkset
# ---------------------------------------------------------------------------
class DiscoveryTest < APITest
  def test_catalog_media_type_and_profile
    get '/.well-known/api-catalog'
    assert_equal 200, last_response.status

    content_type = last_response.headers['content-type']
    assert_includes content_type, 'application/linkset+json'
    assert_includes content_type, 'profile="https://www.rfc-editor.org/info/rfc9727"'
  end

  # RFC 9264 4.2.1: the object MUST contain "linkset" as its sole member, and
  # even a single link context object MUST be wrapped in an array.
  def test_catalog_is_a_conforming_linkset
    get '/.well-known/api-catalog'
    body = json_body

    assert_equal ['linkset'], body.keys
    assert_kind_of Array, body['linkset']
    refute_empty body['linkset']
  end

  # 4.2.2/4.2.3: every relation value is an array of targets, each with href.
  def test_every_relation_is_an_array_of_targets_with_href
    get '/.well-known/api-catalog'

    json_body['linkset'].each do |context|
      context.each do |relation, value|
        next if relation == 'anchor'

        assert_kind_of Array, value, "#{relation} must be an array even with one target"
        value.each { |target| assert target.key?('href'), "#{relation} target is missing href" }
      end
    end
  end

  def test_catalog_points_at_the_openapi_document_with_service_desc
    get '/.well-known/api-catalog'

    descs = json_body['linkset'].flat_map { |c| c['service-desc'] || [] }
    refute_empty descs, 'the catalog must point at a machine-readable description'
    assert descs.any? { |d| d['href'].end_with?('/openapi.json') }
  end

  def test_catalog_is_cacheable_for_a_day
    get '/.well-known/api-catalog'
    assert_includes last_response.headers['cache-control'], 'max-age=86400'
  end

  def test_catalog_supports_conditional_get
    get '/.well-known/api-catalog'
    etag = last_response.headers['etag']
    refute_nil etag

    header 'If-None-Match', etag
    get '/.well-known/api-catalog'
    assert_equal 304, last_response.status
    assert_empty last_response.body
  end

  def test_openapi_document_is_served
    get '/openapi.json'
    assert_equal 200, last_response.status
    assert_equal '3.1.0', json_body['openapi']
  end
end

# ---------------------------------------------------------------------------
# Reference data
# ---------------------------------------------------------------------------
class ClinicStatusesTest < APITest
  def test_lists_the_seeded_statuses
    get '/v1/clinic-statuses'
    assert_equal 200, last_response.status

    codes = json_body['data'].map { |s| s['code'] }
    assert_equal %w[planned open temporarily_closed closed], codes, 'ordered by display_order, not alphabetically'
  end

  # The cross-field rules that moved out of CHECK constraints live here. A
  # client cannot apply them without being told what they are.
  def test_exposes_the_rules_that_moved_out_of_the_schema
    get '/v1/clinic-statuses'
    open_status = json_body['data'].find { |s| s['code'] == 'open' }

    assert_equal true, open_status['requires_open_date']
    assert_equal false, open_status['requires_close_date']
    assert_equal true, open_status['is_operational']
  end

  def test_supports_conditional_get
    get '/v1/clinic-statuses'
    header 'If-None-Match', last_response.headers['etag']
    get '/v1/clinic-statuses'
    assert_equal 304, last_response.status
  end

  # `private`, not `public`. The response is identical for every user, but it
  # requires a session, and a shared cache holding one user's answer to serve
  # another is the shape of the bug regardless of whether the bodies match.
  def test_is_cacheable_but_only_by_the_browser
    get '/v1/clinic-statuses'
    cache_control = last_response.headers['cache-control']

    assert_includes cache_control, 'private'
    assert_includes cache_control, 'max-age=300'
    refute_includes cache_control, 'public'
  end
end

# ---------------------------------------------------------------------------
# POST /v1/clinics
# ---------------------------------------------------------------------------
class CreateClinicTest < APITest
  def test_creates_with_201_location_and_etag
    post_json '/v1/clinics', valid_clinic
    assert_equal 201, last_response.status

    id = json_body['id']
    assert_equal "https://api.crescendoaba.com/v1/clinics/#{id}", last_response.headers['location']
    assert_equal '"1"', last_response.headers['etag'], 'a new resource starts at version 1'
  end

  def test_assigns_a_uuid_v7_id
    post_json '/v1/clinics', valid_clinic
    id = json_body['id']

    assert_match(/\A[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/, id,
                 'ids must be UUIDv7 -- the pagination cursor depends on their time ordering')
  end

  def test_echoes_the_created_resource
    post_json '/v1/clinics', valid_clinic(name: 'Round Rock ABA')
    assert_equal 'Round Rock ABA', json_body['name']
    assert_equal 1, json_body['version']
    assert_equal 'US', json_body['addr_country'], 'the country default is applied server-side'
  end

  def test_rejects_invalid_body_with_a_field_by_field_problem
    post_json '/v1/clinics', valid_clinic(capacity: -1, phone: '512-555-0142')
    assert_equal 422, last_response.status
    assert_equal 'application/problem+json', last_response.headers['content-type']

    pointers = json_body['errors'].map { |e| e['pointer'] }
    assert_includes pointers, '/capacity'
    assert_includes pointers, '/phone'
  end

  # A client fixing one field per round trip is a bad API. All errors, always.
  def test_reports_every_invalid_field_at_once
    post_json '/v1/clinics', valid_clinic(capacity: -1, phone: 'x', addr_postal_code: 'nope', time_zone: 'CST')
    assert_operator json_body['errors'].length, :>=, 4
  end

  def test_rejects_server_controlled_fields
    post_json '/v1/clinics', valid_clinic(id: 'abc', version: 9)
    assert_equal 422, last_response.status
    pointers = json_body['errors'].map { |e| e['pointer'] }
    assert_includes pointers, '/id'
    assert_includes pointers, '/version'
  end

  def test_rejects_unknown_fields
    post_json '/v1/clinics', valid_clinic(colour: 'blue')
    assert_equal 422, last_response.status
    assert_includes json_body['errors'].map { |e| e['pointer'] }, '/colour'
  end

  def test_rejects_wrong_content_type
    post '/v1/clinics', JSON.generate(valid_clinic), 'CONTENT_TYPE' => 'text/plain'
    assert_equal 415, last_response.status
  end

  def test_rejects_malformed_json
    post '/v1/clinics', '{not json', 'CONTENT_TYPE' => 'application/json'
    assert_equal 400, last_response.status
    assert_equal 'application/problem+json', last_response.headers['content-type']
  end

  # SEC-7. JSON::ParserError#message embeds a fragment of the offending input,
  # so passing it through put an uncontrolled string into a response -- and a
  # parser fingerprint with it. The fragment is the caller's own body, so this
  # is a hygiene failure rather than a leak, but a response member the caller
  # can dictate the contents of is one nobody can reason about.
  def test_a_malformed_body_is_described_without_being_quoted_back
    post '/v1/clinics', '{"name": "Cedar Park ABA Center", "note": nope}',
         'CONTENT_TYPE' => 'application/json'

    assert_equal 400, last_response.status
    refute_includes last_response.body, 'nope'
    refute_includes last_response.body, 'Cedar Park'
  end

  # The position is what a client actually needs: it already has the body, so
  # a coordinate into it locates the fault without the response repeating it.
  def test_a_malformed_body_is_located_by_position
    post '/v1/clinics', '{"name": ', 'CONTENT_TYPE' => 'application/json'

    assert_equal 400, last_response.status
    assert_equal 'The request body is not valid JSON at line 1, column 10.', json_body['detail']
  end

  # Not every parse failure has a position -- the nesting limit reports none --
  # and one without a position still gets our message rather than the parser's.
  def test_a_parse_failure_with_no_position_still_gets_a_fixed_message
    post '/v1/clinics', ('[' * 200) + (']' * 200), 'CONTENT_TYPE' => 'application/json'

    assert_equal 400, last_response.status
    assert_equal 'The request body is not valid JSON.', json_body['detail']
  end

  def test_rejects_a_json_array_body
    post '/v1/clinics', '[]', 'CONTENT_TYPE' => 'application/json'
    assert_equal 422, last_response.status
  end

  def test_problem_bodies_carry_the_instance_and_matching_status
    post_json '/v1/clinics', valid_clinic(capacity: -1)
    assert_equal '/v1/clinics', json_body['instance']
    assert_equal last_response.status, json_body['status'], 'RFC 9457 3.1.2'
  end
end

# ---------------------------------------------------------------------------
# Idempotency-Key on POST
# ---------------------------------------------------------------------------
class CreateIdempotencyTest < APITest
  def test_replays_the_original_response_for_a_repeated_key
    require_redis!
    body = valid_clinic

    post_json '/v1/clinics', body, 'HTTP_IDEMPOTENCY_KEY' => 'k-1'
    assert_equal 201, last_response.status
    first_id = json_body['id']
    first_location = last_response.headers['location']

    post_json '/v1/clinics', body, 'HTTP_IDEMPOTENCY_KEY' => 'k-1'
    assert_equal 201, last_response.status
    assert_equal first_id, json_body['id'], 'a replay must return the original resource, not a new one'
    assert_equal first_location, last_response.headers['location']

    assert_equal 1, Store.count_clinics, 'the replay must not have created a second clinic'
  end

  # draft-ietf-httpapi-idempotency-key-header-07 section 2.7. The draft expired
  # on 2026-04-18; it is followed as the only written convention.
  def test_same_key_different_payload_is_422
    require_redis!
    post_json '/v1/clinics', valid_clinic(name: 'A'), 'HTTP_IDEMPOTENCY_KEY' => 'k-2'
    assert_equal 201, last_response.status

    post_json '/v1/clinics', valid_clinic(name: 'B'), 'HTTP_IDEMPOTENCY_KEY' => 'k-2'
    assert_equal 422, last_response.status
    assert_includes json_body['type'], 'idempotency-key-reused'
  end

  def test_without_a_key_repeated_posts_create_separate_clinics
    post_json '/v1/clinics', valid_clinic
    post_json '/v1/clinics', valid_clinic
    assert_equal 2, Store.count_clinics, 'the header is optional; without it POST is not idempotent'
  end

  # A rejected request stored no response, so the key must be free for a real
  # retry rather than pinned to a failure for a day.
  def test_a_failed_request_does_not_burn_the_key
    require_redis!
    post_json '/v1/clinics', valid_clinic(capacity: -1), 'HTTP_IDEMPOTENCY_KEY' => 'k-3'
    assert_equal 422, last_response.status

    post_json '/v1/clinics', valid_clinic, 'HTTP_IDEMPOTENCY_KEY' => 'k-3'
    assert_equal 201, last_response.status
  end
end

# ---------------------------------------------------------------------------
# GET /v1/clinics -- collection
# ---------------------------------------------------------------------------
class ListClinicsTest < APITest
  def test_empty_collection
    get '/v1/clinics'
    assert_equal 200, last_response.status
    assert_empty json_body['data']
  end

  def test_returns_created_clinics
    create_clinic!(name: 'One')
    create_clinic!(name: 'Two')

    get '/v1/clinics'
    assert_equal 2, json_body['data'].length
  end

  def test_orders_by_id_which_is_creation_order
    3.times { |i| create_clinic!(name: "Clinic #{i}") }

    get '/v1/clinics'
    ids = json_body['data'].map { |c| c['id'] }
    assert_equal ids.sort, ids, 'UUIDv7 ids sort chronologically, which is what makes them a cursor'
  end

  def test_paginates_with_a_next_link
    3.times { |i| create_clinic!(name: "Clinic #{i}") }

    get '/v1/clinics?limit=2'
    assert_equal 2, json_body['data'].length

    links = parse_links(last_response.headers['link'])
    refute_nil links['next'], 'a truncated page must advertise the next one'

    get links['next'].sub('https://api.crescendoaba.com', '')
    assert_equal 1, json_body['data'].length
    assert_nil parse_links(last_response.headers['link'])['next'], 'the last page has no next link'
  end

  def test_pages_do_not_overlap_or_skip
    ids = 5.times.map { |i| create_clinic!(name: "Clinic #{i}").first }

    collected = []
    path = '/v1/clinics?limit=2'
    loop do
      get path
      collected.concat(json_body['data'].map { |c| c['id'] })
      nxt = parse_links(last_response.headers['link'])['next']
      break unless nxt

      path = nxt.sub('https://api.crescendoaba.com', '')
    end

    assert_equal ids.sort, collected.sort
    assert_equal collected.uniq, collected, 'keyset pagination must not repeat a row'
  end

  def test_advertises_self_and_first
    create_clinic!
    get '/v1/clinics'
    links = parse_links(last_response.headers['link'])

    refute_nil links['self']
    refute_nil links['first']
  end

  # A keyset cursor walks one direction; a prev link would need a differently
  # ordered query whose pages do not line up with the forward ones.
  def test_does_not_advertise_prev
    create_clinic!
    get '/v1/clinics'
    assert_nil parse_links(last_response.headers['link'])['prev']
  end

  def test_filters_by_status
    create_clinic!(status: 'open')
    create_clinic!(status: 'planned', opened_on: nil)

    get '/v1/clinics?status=planned'
    assert_equal 1, json_body['data'].length
    assert_equal 'planned', json_body['data'].first['status']
  end

  def test_rejects_an_unknown_status_filter
    get '/v1/clinics?status=imaginary'
    assert_equal 400, last_response.status
  end

  def test_rejects_a_bad_limit
    get '/v1/clinics?limit=0'
    assert_equal 400, last_response.status

    get '/v1/clinics?limit=nonsense'
    assert_equal 400, last_response.status

    get '/v1/clinics?limit=100000'
    assert_equal 400, last_response.status
  end

  # A malformed cursor returning an empty page looks like "no more data" and
  # hides the client bug.
  def test_rejects_a_malformed_cursor
    get '/v1/clinics?cursor=not-a-uuid'
    assert_equal 400, last_response.status
    assert_includes json_body['type'], 'invalid-cursor'
  end

  def test_collection_etag_changes_when_a_member_changes
    id, etag = create_clinic!
    get '/v1/clinics'
    before = last_response.headers['etag']

    header 'If-Match', etag
    patch_merge "/v1/clinics/#{id}", { 'capacity' => 99 }
    assert_equal 200, last_response.status

    get '/v1/clinics'
    refute_equal before, last_response.headers['etag']
  end

  def test_supports_conditional_get
    create_clinic!
    get '/v1/clinics'
    header 'If-None-Match', last_response.headers['etag']
    get '/v1/clinics'
    assert_equal 304, last_response.status
  end

  def test_rejects_unsupported_methods_with_allow
    put '/v1/clinics', '{}', 'CONTENT_TYPE' => 'application/json'
    assert_equal 405, last_response.status
    assert_equal 'GET, POST', last_response.headers['allow'], 'RFC 9110 15.5.6 requires Allow on a 405'
  end

  private

  def parse_links(header)
    return {} if header.nil?

    header.split(', <').map { |part| part.sub(/\A</, '') }.to_h do |part|
      href, rel = part.split('>; rel=')
      [rel.to_s.delete('"'), href]
    end
  end
end

# ---------------------------------------------------------------------------
# GET /v1/clinics/{id}
# ---------------------------------------------------------------------------
class ReadClinicTest < APITest
  def test_reads_a_member_with_an_etag
    id, = create_clinic!(name: 'Cedar Park ABA Center')

    get "/v1/clinics/#{id}"
    assert_equal 200, last_response.status
    assert_equal 'Cedar Park ABA Center', json_body['name']
    assert_equal '"1"', last_response.headers['etag']
  end

  # If-Match compares strongly, and a weak tag can never satisfy a strong
  # comparison -- so serving one would silently break every conditional write.
  def test_etag_is_strong
    id, = create_clinic!
    get "/v1/clinics/#{id}"
    refute last_response.headers['etag'].start_with?('W/')
  end

  def test_304_on_matching_if_none_match
    id, etag = create_clinic!

    header 'If-None-Match', etag
    get "/v1/clinics/#{id}"
    assert_equal 304, last_response.status
    assert_empty last_response.body
    assert_equal etag, last_response.headers['etag'], 'a 304 carries the validator'
  end

  def test_200_when_if_none_match_is_stale
    id, = create_clinic!
    header 'If-None-Match', '"99"'
    get "/v1/clinics/#{id}"
    assert_equal 200, last_response.status
  end

  def test_404_for_an_unknown_id
    get '/v1/clinics/01a00000-0000-7000-8000-00000000dead'
    assert_equal 404, last_response.status
    assert_equal 'application/problem+json', last_response.headers['content-type']
  end
end

# ---------------------------------------------------------------------------
# PUT /v1/clinics/{id}
# ---------------------------------------------------------------------------
class ReplaceClinicTest < APITest
  def test_requires_if_match
    id, = create_clinic!

    put_json "/v1/clinics/#{id}", valid_clinic(name: 'Renamed')
    assert_equal 428, last_response.status, 'RFC 6585 section 3 -- an unconditional replace is a lost update'
    assert_includes json_body['type'], 'precondition-required'
  end

  def test_412_on_a_stale_if_match
    id, = create_clinic!

    header 'If-Match', '"99"'
    put_json "/v1/clinics/#{id}", valid_clinic(name: 'Renamed')
    assert_equal 412, last_response.status
  end

  def test_replaces_and_bumps_the_version
    id, etag = create_clinic!

    header 'If-Match', etag
    put_json "/v1/clinics/#{id}", valid_clinic(name: 'Renamed', capacity: 12)
    assert_equal 200, last_response.status
    assert_equal 'Renamed', json_body['name']
    assert_equal 12, json_body['capacity']
    assert_equal 2, json_body['version']
    assert_equal '"2"', last_response.headers['etag']
  end

  # A replace is a replace: a field omitted from the body must be cleared, not
  # quietly carried over from the previous state.
  def test_omitted_optional_fields_are_cleared
    id, etag = create_clinic!(npi: '1234567893', email: 'clinic@example.com')

    header 'If-Match', etag
    put_json "/v1/clinics/#{id}", valid_clinic
    assert_equal 200, last_response.status
    assert_nil json_body['npi']
    assert_nil json_body['email']
  end

  def test_created_at_survives_a_replace
    id, etag = create_clinic!
    get "/v1/clinics/#{id}"
    original_created_at = json_body['created_at']

    header 'If-Match', etag
    put_json "/v1/clinics/#{id}", valid_clinic(name: 'Renamed')
    assert_equal original_created_at, json_body['created_at'],
                 'a replace must not make the resource look newly created'
  end

  def test_a_second_write_with_the_old_etag_is_rejected
    id, etag = create_clinic!

    header 'If-Match', etag
    put_json "/v1/clinics/#{id}", valid_clinic(name: 'First')
    assert_equal 200, last_response.status

    header 'If-Match', etag
    put_json "/v1/clinics/#{id}", valid_clinic(name: 'Second')
    assert_equal 412, last_response.status, 'the lost-update case this whole mechanism exists for'
  end

  def test_validates_the_replacement
    id, etag = create_clinic!
    header 'If-Match', etag
    put_json "/v1/clinics/#{id}", valid_clinic(capacity: 99_999)
    assert_equal 422, last_response.status
  end

  def test_404_for_an_unknown_id
    header 'If-Match', '"1"'
    put_json '/v1/clinics/01a00000-0000-7000-8000-00000000dead', valid_clinic
    assert_equal 404, last_response.status
  end
end

# ---------------------------------------------------------------------------
# PATCH /v1/clinics/{id} -- RFC 7396
# ---------------------------------------------------------------------------
class PatchClinicTest < APITest
  def test_requires_the_merge_patch_media_type
    id, etag = create_clinic!

    header 'If-Match', etag
    patch "/v1/clinics/#{id}", JSON.generate({ 'capacity' => 10 }), 'CONTENT_TYPE' => 'application/json'
    assert_equal 415, last_response.status
  end

  def test_requires_if_match
    id, = create_clinic!
    patch_merge "/v1/clinics/#{id}", { 'capacity' => 10 }
    assert_equal 428, last_response.status
  end

  def test_updates_only_the_supplied_members
    id, etag = create_clinic!(name: 'Original', capacity: 20)

    header 'If-Match', etag
    patch_merge "/v1/clinics/#{id}", { 'capacity' => 30 }
    assert_equal 200, last_response.status
    assert_equal 30, json_body['capacity']
    assert_equal 'Original', json_body['name'], 'an unmentioned member is untouched'
    assert_equal 2, json_body['version']
  end

  # RFC 7396 section 2: a null value removes the member. This is also why a
  # merge patch can never SET a member to null.
  def test_null_clears_an_optional_member
    id, etag = create_clinic!(npi: '1234567893')

    header 'If-Match', etag
    patch_merge "/v1/clinics/#{id}", { 'npi' => nil }
    assert_equal 200, last_response.status
    assert_nil json_body['npi']
  end

  # The status-driven date rules moved out of the schema and into
  # clinic_statuses, so the API is the only thing enforcing them.
  def test_cannot_null_a_date_the_status_requires
    id, etag = create_clinic!(status: 'open', opened_on: '2023-04-17')

    header 'If-Match', etag
    patch_merge "/v1/clinics/#{id}", { 'opened_on' => nil }
    assert_equal 422, last_response.status
    assert_includes json_body['errors'].map { |e| e['pointer'] }, '/opened_on'
  end

  # Arrays are values under RFC 7396, never merged. Worth pinning, because a
  # client expecting element-wise merging would silently lose days.
  def test_hours_are_replaced_wholesale
    id, etag = create_clinic!(hours: [
                                { 'day' => 'monday', 'opens' => '08:00', 'closes' => '17:00' },
                                { 'day' => 'tuesday', 'opens' => '08:00', 'closes' => '17:00' }
                              ])

    header 'If-Match', etag
    patch_merge "/v1/clinics/#{id}", { 'hours' => [{ 'day' => 'friday', 'opens' => '09:00', 'closes' => '15:00' }] }
    assert_equal 200, last_response.status
    assert_equal 1, json_body['hours'].length
    assert_equal 'friday', json_body['hours'].first['day']
  end

  def test_412_on_a_stale_if_match
    id, = create_clinic!
    header 'If-Match', '"99"'
    patch_merge "/v1/clinics/#{id}", { 'capacity' => 10 }
    assert_equal 412, last_response.status
  end

  def test_validates_the_merged_document
    id, etag = create_clinic!
    header 'If-Match', etag
    patch_merge "/v1/clinics/#{id}", { 'capacity' => -3 }
    assert_equal 422, last_response.status
  end

  def test_404_for_an_unknown_id
    header 'If-Match', '"1"'
    patch_merge '/v1/clinics/01a00000-0000-7000-8000-00000000dead', { 'capacity' => 3 }
    assert_equal 404, last_response.status
  end
end

# ---------------------------------------------------------------------------
# DELETE /v1/clinics/{id}
# ---------------------------------------------------------------------------
class DeleteClinicTest < APITest
  def test_requires_if_match
    id, = create_clinic!
    delete "/v1/clinics/#{id}"
    assert_equal 428, last_response.status
    assert_equal 1, Store.count_clinics
  end

  def test_412_on_a_stale_if_match
    id, = create_clinic!
    header 'If-Match', '"99"'
    delete "/v1/clinics/#{id}"
    assert_equal 412, last_response.status
    assert_equal 1, Store.count_clinics
  end

  def test_deletes_with_204_and_no_body
    id, etag = create_clinic!

    header 'If-Match', etag
    delete "/v1/clinics/#{id}"
    assert_equal 204, last_response.status
    assert_empty last_response.body
    assert_nil last_response.headers['content-type'], 'a 204 has no content to type'
  end

  def test_the_resource_is_gone_afterwards
    id, etag = create_clinic!
    header 'If-Match', etag
    delete "/v1/clinics/#{id}"

    get "/v1/clinics/#{id}"
    assert_equal 404, last_response.status
    assert_equal 0, Store.count_clinics
  end

  def test_404_for_an_unknown_id
    header 'If-Match', '"1"'
    delete '/v1/clinics/01a00000-0000-7000-8000-00000000dead'
    assert_equal 404, last_response.status
  end

  def test_rejects_unsupported_methods_with_allow
    id, = create_clinic!
    post "/v1/clinics/#{id}", '{}', 'CONTENT_TYPE' => 'application/json'
    assert_equal 405, last_response.status
    assert_equal 'GET, PUT, PATCH, DELETE', last_response.headers['allow']
  end
end

# ---------------------------------------------------------------------------
# Cross-cutting
# ---------------------------------------------------------------------------
class ResponseHeaderTest < APITest
  def test_security_headers_are_present_everywhere
    get '/health/live'
    assert_equal 'nosniff', last_response.headers['x-content-type-options']
    assert_equal "default-src 'none'; frame-ancestors 'none'", last_response.headers['content-security-policy']
    assert_equal 'no-referrer', last_response.headers['referrer-policy']
  end

  def test_mutable_resources_are_not_cached_by_default
    create_clinic!
    get '/v1/clinics'
    assert_equal 'no-store', last_response.headers['cache-control']
  end

  def test_unknown_paths_are_404_problems
    get '/v1/nope'
    assert_equal 404, last_response.status
    assert_equal 'application/problem+json', last_response.headers['content-type']

    get '/nope'
    assert_equal 404, last_response.status
  end

  # BUG-1. `r.on String` takes one segment as the id, and if segments remain
  # after it no verb matcher can match -- so the request used to fall into the
  # method-not-allowed branch and be told GET was not allowed, in a response
  # whose Allow header listed GET.
  #
  # RFC 9110 15.5.5 against 15.5.6: 405 asserts the target resource exists and
  # does not support the method. Nothing exists below a clinic, so the honest
  # answer is that the resource is not there, whatever the method was.
  def test_a_path_with_segments_below_a_clinic_is_a_404_not_a_405
    id, = create_clinic!

    %w[/x/y/z /hours /x].each do |suffix|
      get "/v1/clinics/#{id}#{suffix}"

      assert_equal 404, last_response.status, "GET below a clinic (#{suffix}) must not claim a method problem"
      assert_nil last_response.headers['allow'], 'a 404 has no method set to advertise'
      assert_equal 'application/problem+json', last_response.headers['content-type']
    end
  end

  def test_the_same_holds_below_the_collection
    get '/v1/clinics/'

    assert_equal 404, last_response.status
    assert_nil last_response.headers['allow']
  end

  # The fix must not blunt the real 405: a method that is genuinely wrong on a
  # resource that genuinely exists still gets one, with its method set.
  def test_a_wrong_method_on_a_path_that_exists_is_still_a_405
    id, = create_clinic!

    post "/v1/clinics/#{id}", '{}', 'CONTENT_TYPE' => 'application/json'
    assert_equal 405, last_response.status
    assert_equal 'GET, PUT, PATCH, DELETE', last_response.headers['allow']

    put '/v1/clinics', '{}', 'CONTENT_TYPE' => 'application/json'
    assert_equal 405, last_response.status
    assert_equal 'GET, POST', last_response.headers['allow']
  end
end
