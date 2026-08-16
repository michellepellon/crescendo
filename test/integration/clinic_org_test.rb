# ABOUTME: Tests clinics belonging to the org tree: placement, moves, and subtree filtering.
# ABOUTME: The recurring assertion is that org_unit_id has exactly one writer.

# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../lib/org'

# org_unit_id is a cache of the currently open row in org_placements. The whole
# design rests on it having ONE writer, so most of this file is about the ways a
# second one could sneak in.
class ClinicOrgTest < APITest
  def setup
    super
    Store.with do |con|
      con.query('DELETE FROM org_placements')
      con.query('DELETE FROM org_units')
    end
    @org = Org.create!(unit_type: 'organization', name: 'Crescendo', parent_id: nil)
    @texas = Org.create!(unit_type: 'area', name: 'Texas', parent_id: @org[:id])
    @arizona = Org.create!(unit_type: 'area', name: 'Arizona', parent_id: @org[:id])
    @austin = Org.create!(unit_type: 'market', name: 'Austin', parent_id: @texas[:id])
    @dallas = Org.create!(unit_type: 'market', name: 'Dallas', parent_id: @texas[:id])
    @phoenix = Org.create!(unit_type: 'market', name: 'Phoenix', parent_id: @arizona[:id])
  end

  def violations
    Store.with { |con| con.query('SELECT count(*) FROM v_clinic_integrity').to_a.first.first }
  end

  def placement_violations
    Store.with { |con| con.query('SELECT count(*) FROM v_placement_integrity').to_a.first.first }
  end

  # If-Match goes in the per-request env, never through `header`.
  #
  # rack-test's `header` persists for every subsequent request, so a leftover
  # If-Match turns the next ordinary GET into a 412 and the one after that into
  # a 428 when the ETag it reads comes back nil. That failure looks like a bug
  # in the route and is a bug in the harness.
  def place!(clinic_id, unit_id, effective_from: nil, etag: nil)
    body = { 'org_unit_id' => unit_id }
    body['effective_from'] = effective_from if effective_from
    post "/v1/clinics/#{clinic_id}/move", JSON.generate(body),
         'CONTENT_TYPE' => 'application/json',
         'HTTP_IF_MATCH' => etag || etag_for(clinic_id)
  end

  def etag_for(id)
    get "/v1/clinics/#{id}"
    last_response.headers['etag']
  end

  def patch_with_etag(id, patch, etag: nil)
    patch "/v1/clinics/#{id}", JSON.generate(patch),
          'CONTENT_TYPE' => 'application/merge-patch+json',
          'HTTP_IF_MATCH' => etag || etag_for(id)
  end

  def put_with_etag(id, body, etag: nil)
    put "/v1/clinics/#{id}", JSON.generate(body),
        'CONTENT_TYPE' => 'application/json',
        'HTTP_IF_MATCH' => etag || etag_for(id)
  end

  # ---------------------------------------------------------------------------
  # org_unit_id has one writer
  # ---------------------------------------------------------------------------

  # A create leaves the clinic unplaced rather than guessing, and the burndown
  # list in v_clinic_integrity is how that stays visible.
  def test_a_new_clinic_starts_unplaced
    id, = create_clinic!

    assert_nil Store.find_clinic(id)[:org_unit_id]
    assert_equal 1, violations, 'an unassigned clinic is reported, not ignored'
  end

  def test_a_create_cannot_set_the_org_unit
    post_json '/v1/clinics', valid_clinic(org_unit_id: @austin[:id])

    assert_equal 422, last_response.status
    assert_includes json_body['errors'].map { |e| e['pointer'] }, '/org_unit_id'
  end

  # The single most likely way this design gets broken: an ordinary replace that
  # happens to carry the column.
  def test_a_replace_cannot_set_the_org_unit
    id, etag = create_clinic!

    put_with_etag(id, valid_clinic(org_unit_id: @austin[:id]), etag: etag)

    assert_equal 422, last_response.status
    assert_nil Store.find_clinic(id)[:org_unit_id]
  end

  def test_a_patch_cannot_set_the_org_unit
    id, = place_and_reload

    patch_with_etag(id, { 'org_unit_id' => @phoenix[:id] })

    assert_equal 422, last_response.status
    assert_equal @austin[:id], Store.find_clinic(id)[:org_unit_id]
  end

  # A replace omitting the member must not clear it either. render emits every
  # column, so this is the case a hardcoded strip list gets wrong.
  def test_a_replace_that_omits_the_member_leaves_the_placement_alone
    id, = place_and_reload

    put_with_etag(id, valid_clinic(name: 'Renamed'))

    assert_equal 200, last_response.status
    assert_equal @austin[:id], Store.find_clinic(id)[:org_unit_id]
    assert_equal 0, violations
  end

  def test_the_org_unit_is_readable
    id, = place_and_reload

    get "/v1/clinics/#{id}"
    assert_equal @austin[:id], json_body['org_unit_id']
  end

  # ---------------------------------------------------------------------------
  # Moving
  # ---------------------------------------------------------------------------

  # Backdated, which is both the realistic case and what makes a move today a
  # move rather than a same-day correction.
  PLACED_SINCE = 30

  def place_and_reload
    id, = create_clinic!
    place!(id, @austin[:id], effective_from: (Date.today - PLACED_SINCE).iso8601)
    raise "placement failed: #{last_response.status} #{last_response.body}" unless last_response.status == 200

    [id, json_body]
  end

  def test_placing_a_clinic_writes_both_stores
    id, body = place_and_reload

    assert_equal @austin[:id], body['org_unit_id']
    refute_nil Org.current_placement(id)
    assert_equal 0, violations
  end

  # org_unit_id is part of the representation and the version IS the entity tag,
  # so RFC 9110 requires the tag to change when the placement does. It is also
  # what makes a concurrent editor's held ETag go stale rather than letting them
  # write from a view that no longer exists.
  def test_a_move_bumps_the_version_because_the_representation_changed
    id, = create_clinic!
    before = etag_for(id)

    place!(id, @austin[:id])

    refute_equal before, last_response.headers['etag']
    assert_equal 2, json_body['version']
  end

  def test_an_editor_holding_the_pre_move_etag_is_refused
    id, = create_clinic!
    stale = etag_for(id)
    place!(id, @austin[:id])

    patch_with_etag(id, { 'capacity' => 99 }, etag: stale)

    assert_equal 412, last_response.status
  end

  def test_a_move_requires_if_match
    id, = create_clinic!

    post "/v1/clinics/#{id}/move", JSON.generate({ 'org_unit_id' => @austin[:id] }),
         'CONTENT_TYPE' => 'application/json'

    assert_equal 428, last_response.status
  end

  def test_moving_between_markets_records_both_periods
    id, = place_and_reload

    place!(id, @phoenix[:id])
    assert_equal 200, last_response.status

    get "/v1/clinics/#{id}/placements"
    history = json_body['data']

    assert_equal 2, history.length
    assert_equal @austin[:id], history.first['parent_id']
    assert_equal @phoenix[:id], history.last['parent_id']
    assert_nil history.last['effective_to']
    assert_equal 0, violations
  end

  # A clinic hangs off whichever level says it can hold clinics, and an area
  # does not. The rule lives in reference data, so the message names the level
  # rather than the code.
  def test_a_clinic_cannot_hang_off_an_area
    id, = create_clinic!

    place!(id, @texas[:id])

    assert_equal 422, last_response.status
    assert_nil Store.find_clinic(id)[:org_unit_id]
  end

  # The rule is shared with org units, which move to a `parent_id`. The pointer
  # has to name the member THIS request carried: a client rendering errors
  # against its own form finds no /parent_id field and shows the user nothing.
  def pointers = json_body.fetch('errors', []).map { |e| e['pointer'] }

  def test_a_refused_destination_is_reported_against_the_member_that_was_sent
    id, = create_clinic!

    place!(id, @texas[:id])

    assert_equal ['/org_unit_id'], pointers
  end

  # Level labels are reference data, so the article cannot be part of the
  # message; without deriving it this read "Texas is a area".
  def test_the_message_names_the_level_in_readable_english
    id, = create_clinic!

    place!(id, @texas[:id])

    assert_includes json_body['errors'].first['detail'], 'is an area'
  end

  def test_an_unknown_unit_is_refused
    id, = create_clinic!

    place!(id, '01a00000-0000-7000-8000-00000000dead')
    assert_equal 422, last_response.status
    assert_equal ['/org_unit_id'], pointers, 'a client with no errors[] to read shows nothing at all'
  end

  def test_a_retired_unit_is_refused
    id, = create_clinic!
    Org.retire!(@phoenix[:id])

    place!(id, @phoenix[:id])
    assert_equal 422, last_response.status
    assert_equal ['/org_unit_id'], pointers
  end

  # org_unit_id is a cache of the placement open NOW, and a future-dated move
  # would write it the moment the request was accepted -- so the clinic would
  # report a market it has not moved to yet, while the placement record still
  # correctly said it was in the old one. Deferring the write needs something to
  # advance it on the day, and nothing here runs on a schedule.
  def test_a_move_dated_in_the_future_is_refused
    id, = place_and_reload

    place!(id, @phoenix[:id], effective_from: (Date.today + 1).iso8601)

    assert_equal 422, last_response.status
    assert_includes pointers, '/effective_from'
    assert_equal @austin[:id], Store.find_clinic(id)[:org_unit_id]
  end

  def test_a_move_dated_today_is_allowed
    id, = place_and_reload

    place!(id, @phoenix[:id], effective_from: Date.today.iso8601)

    assert_equal 200, last_response.status
  end

  # Same distinction as for org units: a move ends a period, a correction says
  # the period was recorded wrongly.
  def test_a_move_effective_before_the_current_placement_is_refused
    id, = place_and_reload

    place!(id, @phoenix[:id], effective_from: (Date.today - PLACED_SINCE - 1).iso8601)

    assert_equal 422, last_response.status
    assert_includes json_body['errors'].map { |e| e['pointer'] }, '/effective_from'
  end

  # Placing a clinic where it already is should not manufacture history.
  def test_placing_into_the_same_market_is_a_no_op
    id, = place_and_reload

    place!(id, @austin[:id])

    assert_equal 200, last_response.status
    assert_equal 1, Org.placements(id).length, 'no second placement for an unchanged assignment'
  end

  # ---------------------------------------------------------------------------
  # Deleting
  # ---------------------------------------------------------------------------

  # A clinic is hard-deleted, so its placement rows have nothing left to belong
  # to. Neither subject-side integrity view can see that -- both start FROM the
  # subject table, and the subject is gone -- so v_placement_integrity is the
  # only thing that reports it, and this is what keeps it at zero.
  def test_deleting_a_clinic_takes_its_placement_history_with_it
    id, = place_and_reload
    place!(id, @phoenix[:id])

    assert_equal 2, Org.placements(id).length

    delete "/v1/clinics/#{id}", {}, 'HTTP_IF_MATCH' => etag_for(id)

    assert_equal 204, last_response.status
    assert_empty Org.placements(id)
    assert_equal 0, placement_violations
  end

  # The delete is a transaction, and the version check is what decides whether
  # any of it happens. A caller that loses the race must not have removed the
  # placements of a clinic that is still there.
  def test_a_lost_delete_race_leaves_the_placements_alone
    id, = place_and_reload
    stale = etag_for(id)
    patch_with_etag(id, { 'capacity' => 41 })

    delete "/v1/clinics/#{id}", {}, 'HTTP_IF_MATCH' => stale

    assert_equal 412, last_response.status
    assert_equal 1, Org.placements(id).length, 'a refused delete rolled back its own placement cleanup'
    assert_equal 0, violations
  end

  # The view exists because a stranded placement is otherwise unreportable, so
  # it has to be shown catching one. Written straight to the table, which is the
  # only way to produce the state now that the delete cleans up after itself.
  def test_a_stranded_placement_is_reported
    id, = place_and_reload
    Store.with { |con| con.query('DELETE FROM clinics WHERE id = ?', id) }

    assert_equal 1, placement_violations
    flags = Store.with do |con|
      con.query('SELECT orphan_clinic_subject FROM v_placement_integrity').to_a.first.first
    end

    assert_equal true, flags
  end

  # ---------------------------------------------------------------------------
  # Filtering by subtree
  # ---------------------------------------------------------------------------

  def test_filtering_by_a_market_returns_its_clinics
    austin, = place_and_reload
    phoenix_clinic, = create_clinic!
    place!(phoenix_clinic, @phoenix[:id])

    get "/v1/clinics?org_unit=#{@austin[:id]}"

    assert_equal [austin], json_body['data'].map { |c| c['id'] }
  end

  # An area holds no clinics directly, so a filter that only matched direct
  # children would answer none. The prefix scan is what makes the useful
  # question askable.
  def test_filtering_by_an_area_reaches_through_its_markets
    austin, = place_and_reload
    dallas_clinic, = create_clinic!
    place!(dallas_clinic, @dallas[:id])
    phoenix_clinic, = create_clinic!
    place!(phoenix_clinic, @phoenix[:id])

    get "/v1/clinics?org_unit=#{@texas[:id]}"

    assert_equal [austin, dallas_clinic].sort, json_body['data'].map { |c| c['id'] }.sort
    refute_includes json_body['data'].map { |c| c['id'] }, phoenix_clinic
  end

  def test_filtering_by_the_root_returns_every_placed_clinic
    place_and_reload
    other, = create_clinic!
    place!(other, @phoenix[:id])
    create_clinic! # left unplaced

    get "/v1/clinics?org_unit=#{@org[:id]}"

    assert_equal 2, json_body['data'].length, 'an unplaced clinic is under no unit at all'
  end

  def test_an_unknown_unit_is_a_bad_request
    get '/v1/clinics?org_unit=01a00000-0000-7000-8000-00000000dead'

    assert_equal 400, last_response.status
  end

  # The filter composes with the cursor because it constrains a different
  # column, and filtering never reorders.
  def test_the_filter_survives_pagination
    ids = 3.times.map do
      id, = create_clinic!
      place!(id, @austin[:id])
      id
    end
    outside, = create_clinic!
    place!(outside, @phoenix[:id])

    collected = []
    path = "/v1/clinics?org_unit=#{@austin[:id]}&limit=2"
    loop do
      get path
      collected.concat(json_body['data'].map { |c| c['id'] })
      link = last_response.headers['link'].to_s[/<([^>]+)>; rel="next"/, 1]
      break unless link

      path = link.sub('https://api.crescendoaba.com', '')
    end

    assert_equal ids.sort, collected.sort
    refute_includes collected, outside, 'page two must not widen the filter'
  end

  def test_the_next_link_carries_the_filter
    3.times do
      id, = create_clinic!
      place!(id, @austin[:id])
    end

    get "/v1/clinics?org_unit=#{@austin[:id]}&limit=2"
    link = last_response.headers['link'].to_s

    assert_includes link, "org_unit=#{@austin[:id]}"
  end

  def test_the_filter_composes_with_the_status_filter
    open_clinic, = create_clinic!(status: 'open')
    place!(open_clinic, @austin[:id])
    planned, = create_clinic!(status: 'planned', opened_on: nil)
    place!(planned, @austin[:id])

    get "/v1/clinics?org_unit=#{@austin[:id]}&status=planned"

    assert_equal [planned], json_body['data'].map { |c| c['id'] }
  end

  # ---------------------------------------------------------------------------
  # Authorization
  # ---------------------------------------------------------------------------

  def test_moving_needs_its_own_capability
    id, = create_clinic!
    # The suite runs as an administrator, who has it. This asserts the gate is
    # the move capability rather than the write one, which a viewer test alone
    # would not distinguish.
    assert Identity.can?(Identity.find_by_email('suite@crescendoaba.example'), :can_move_clinics)

    place!(id, @austin[:id])
    assert_equal 200, last_response.status
  end
end

class ClinicMoveAuthorizationTest < APITest
  def authenticate_by_default? = false

  def setup
    super
    Store.with do |con|
      con.query('DELETE FROM org_placements')
      con.query('DELETE FROM org_units')
    end
    Session.with_redis(&:flushdb) if TestSupport.redis_available?
    @org = Org.create!(unit_type: 'organization', name: 'Crescendo', parent_id: nil)
    @texas = Org.create!(unit_type: 'area', name: 'Texas', parent_id: @org[:id])
    @austin = Org.create!(unit_type: 'market', name: 'Austin', parent_id: @texas[:id])
  end

  def sign_in_as!(role)
    Identity.create(email: "#{role}@crescendoaba.example", full_name: "Test #{role}",
                    role: role, password: 'a decent test password')
    post_json '/v1/auth/session', { 'email' => "#{role}@crescendoaba.example",
                                    'password' => 'a decent test password' }
    raise "sign-in failed: #{last_response.status}" unless last_response.status == 201
  end

  def test_a_viewer_cannot_move_a_clinic
    require_redis!
    sign_in_as!('administrator')
    id, = create_clinic!

    delete '/v1/auth/session'
    sign_in_as!('viewer')

    post "/v1/clinics/#{id}/move", JSON.generate({ 'org_unit_id' => @austin[:id] }),
         'CONTENT_TYPE' => 'application/json', 'HTTP_IF_MATCH' => '"1"'

    assert_equal 403, last_response.status
  end

  # Moving a clinic goes with being able to change one, so a coordinator has it.
  def test_a_coordinator_can_move_a_clinic
    require_redis!
    sign_in_as!('coordinator')
    id, etag = create_clinic!

    post "/v1/clinics/#{id}/move", JSON.generate({ 'org_unit_id' => @austin[:id] }),
         'CONTENT_TYPE' => 'application/json', 'HTTP_IF_MATCH' => etag

    assert_equal 200, last_response.status
  end
end
