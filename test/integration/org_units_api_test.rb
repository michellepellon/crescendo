# ABOUTME: Drives the /v1/org-units routes over rack-test against real DuckDB and Redis.
# ABOUTME: Mirrors api_test.rb's per-verb classes, with the move route as its own subject.

# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../lib/org'

module OrgFixtures
  def reset_tree!
    Store.with do |con|
      con.query('DELETE FROM org_placements')
      con.query('DELETE FROM org_units')
    end
  end

  # Built through the library rather than through POST, so a test whose subject
  # is reading does not fail because writing is broken.
  # Backdated, which is both the realistic case -- a tree is recorded after it
  # exists -- and what leaves room for a move dated today. A move must take
  # effect after the current placement began, and it may not be dated in the
  # future, so a fixture placed today can never be moved at all.
  ESTABLISHED = (Date.today - 30)

  def build_tree!
    @org = Org.create!(unit_type: 'organization', name: 'Crescendo', parent_id: nil,
                       effective_from: ESTABLISHED)
    @texas = Org.create!(unit_type: 'area', name: 'Texas', parent_id: @org[:id],
                         effective_from: ESTABLISHED)
    @arizona = Org.create!(unit_type: 'area', name: 'Arizona', parent_id: @org[:id],
                           effective_from: ESTABLISHED)
    @austin = Org.create!(unit_type: 'market', name: 'Austin', parent_id: @texas[:id],
                          effective_from: ESTABLISHED)
  end

  def etag_for(id)
    get "/v1/org-units/#{id}"
    last_response.headers['etag']
  end

  def violations
    Store.with { |con| con.query('SELECT count(*) FROM v_org_integrity').to_a.first.first }
  end
end

class OrgUnitTypesTest < APITest
  include OrgFixtures

  def test_lists_the_levels_in_order
    get '/v1/org-unit-types'

    assert_equal 200, last_response.status
    assert_equal %w[organization area market], json_body['data'].map { |t| t['code'] }
  end

  # A client that hardcodes 'market' breaks the day a Region tier is added. The
  # flags are how it discovers where clinics hang instead.
  def test_exposes_the_structural_rules_as_data
    get '/v1/org-unit-types'
    market = json_body['data'].find { |t| t['code'] == 'market' }

    assert_equal true, market['can_contain_clinics']
    assert_equal false, market['can_contain_units']
    assert_equal 2, market['depth']
  end

  def test_supports_conditional_get
    get '/v1/org-unit-types'
    header 'If-None-Match', last_response.headers['etag']
    get '/v1/org-unit-types'

    assert_equal 304, last_response.status
  end

  # Requires a session, so a shared cache must not hold one user's answer for
  # another. Same reasoning as clinic-statuses.
  def test_is_cacheable_but_only_by_the_browser
    get '/v1/org-unit-types'

    assert_includes last_response.headers['cache-control'], 'private'
    refute_includes last_response.headers['cache-control'], 'public'
  end
end

class ListOrgUnitsTest < APITest
  include OrgFixtures

  def setup
    super
    reset_tree!
    build_tree!
  end

  # The tree arrives already ordered by path, so each unit follows its parent
  # and a client can render it without building a nested structure.
  def test_returns_the_whole_tree_in_tree_order
    get '/v1/org-units'

    names = json_body['data'].map { |u| u['name'] }
    assert_equal 'Crescendo', names.first
    assert_equal 1, names.index('Austin') - names.index('Texas'), 'a market follows its own area'
  end

  # Tens of rows, and half a tree is not a useful page.
  def test_is_not_paginated
    get '/v1/org-units'

    assert_equal 4, json_body['data'].length
    assert_nil last_response.headers['link']
  end

  def test_filters_to_direct_children
    get "/v1/org-units?parent=#{@org[:id]}"

    assert_equal %w[Arizona Texas], json_body['data'].map { |u| u['name'] }.sort
  end

  # The same prefix scan scoped authorization will use, which is why it is built
  # and proven before anything depends on it.
  def test_filters_to_a_subtree_including_its_own_root
    get "/v1/org-units?subtree=#{@texas[:id]}"

    assert_equal %w[Austin Texas], json_body['data'].map { |u| u['name'] }.sort
    refute_includes json_body['data'].map { |u| u['name'] }, 'Arizona'
  end

  def test_filters_by_type
    get '/v1/org-units?type=area'

    assert_equal %w[Arizona Texas], json_body['data'].map { |u| u['name'] }.sort
  end

  def test_rejects_an_unknown_type
    get '/v1/org-units?type=region'

    assert_equal 400, last_response.status
  end

  def test_retired_units_are_hidden_unless_asked_for
    Org.retire!(@arizona[:id])

    get '/v1/org-units'
    refute_includes json_body['data'].map { |u| u['name'] }, 'Arizona'

    get '/v1/org-units?include_retired=true'
    assert_includes json_body['data'].map { |u| u['name'] }, 'Arizona'
  end

  def test_the_path_is_ids_not_names
    get "/v1/org-units/#{@austin[:id]}"

    assert_equal "/#{@org[:id]}/#{@texas[:id]}/#{@austin[:id]}/", json_body['path']
    refute_includes json_body['path'], 'Austin', 'a rename must not invalidate every descendant path'
  end

  def test_rejects_unsupported_methods_with_allow
    put '/v1/org-units', '{}', 'CONTENT_TYPE' => 'application/json'

    assert_equal 405, last_response.status
    assert_equal 'GET, POST', last_response.headers['allow']
  end
end

class CreateOrgUnitTest < APITest
  include OrgFixtures

  def setup
    super
    reset_tree!
  end

  def test_creates_a_root_with_location_and_etag
    post_json '/v1/org-units', { 'unit_type' => 'organization', 'name' => 'Crescendo', 'parent_id' => nil }

    assert_equal 201, last_response.status
    assert_equal true, json_body['is_root']
    assert_equal 0, json_body['depth']
    assert_equal "https://api.crescendoaba.com/v1/org-units/#{json_body['id']}", last_response.headers['location']
    assert_equal '"1"', last_response.headers['etag']
  end

  def test_depth_comes_from_the_type_not_the_request
    build_tree!
    post_json '/v1/org-units', { 'unit_type' => 'market', 'name' => 'Round Rock', 'parent_id' => @texas[:id] }

    assert_equal 201, last_response.status
    assert_equal 2, json_body['depth']
  end

  # The structural rule the database cannot express, surfaced as a field error
  # rather than a 500.
  def test_a_parent_at_the_wrong_level_is_a_field_error
    build_tree!
    post_json '/v1/org-units', { 'unit_type' => 'market', 'name' => 'Misplaced', 'parent_id' => @org[:id] }

    assert_equal 422, last_response.status
    assert_includes json_body['errors'].map { |e| e['pointer'] }, '/parent_id'
  end

  def test_a_duplicate_sibling_name_is_refused
    build_tree!
    post_json '/v1/org-units', { 'unit_type' => 'area', 'name' => 'Texas', 'parent_id' => @org[:id] }

    refute_equal 201, last_response.status
    assert_equal 'application/problem+json', last_response.headers['content-type']
  end

  def test_unknown_fields_are_rejected
    build_tree!
    post_json '/v1/org-units', { 'unit_type' => 'area', 'name' => 'X', 'parent_id' => @org[:id], 'depth' => 9 }

    assert_equal 422, last_response.status
    assert_includes json_body['errors'].map { |e| e['pointer'] }, '/depth'
  end

  def test_a_malformed_effective_from_is_a_field_error
    build_tree!
    post_json '/v1/org-units',
              { 'unit_type' => 'area', 'name' => 'X', 'parent_id' => @org[:id], 'effective_from' => 'June' }

    assert_equal 422, last_response.status
    assert_includes json_body['errors'].map { |e| e['pointer'] }, '/effective_from'
  end

  def test_creating_leaves_the_tree_consistent
    post_json '/v1/org-units', { 'unit_type' => 'organization', 'name' => 'Crescendo', 'parent_id' => nil }

    assert_equal 0, violations
  end

  def test_a_repeated_idempotency_key_replays
    require_redis!
    body = { 'unit_type' => 'organization', 'name' => 'Crescendo', 'parent_id' => nil }

    post_json '/v1/org-units', body, 'HTTP_IDEMPOTENCY_KEY' => 'org-1'
    first = json_body['id']
    post_json '/v1/org-units', body, 'HTTP_IDEMPOTENCY_KEY' => 'org-1'

    assert_equal first, json_body['id']
    assert_equal 1, Store.with { |con| con.query('SELECT count(*) FROM org_units').to_a.first.first }
  end
end

class MoveOrgUnitTest < APITest
  include OrgFixtures

  def setup
    super
    reset_tree!
    build_tree!
  end

  # A move must take effect AFTER the current placement began -- otherwise it
  # would erase that period rather than end it, which is a correction, not a
  # move -- and it may not be dated in the future, because the derived path
  # cache would then describe a tree that does not exist yet. Today is the only
  # date that satisfies both, given fixtures established a month ago.
  TODAY = Date.today.iso8601

  def move(id, parent, headers = {}, effective_from: TODAY)
    post "/v1/org-units/#{id}/move",
         JSON.generate({ 'parent_id' => parent, 'effective_from' => effective_from }),
         { 'CONTENT_TYPE' => 'application/json' }.merge(headers)
  end

  # The distinction the placement table exists to preserve: a move ends a
  # period, a correction says the period was recorded wrongly. Conflating them
  # would silently rewrite history.
  def test_a_move_effective_before_the_current_placement_is_refused
    header 'If-Match', etag_for(@austin[:id])
    move(@austin[:id], @arizona[:id], effective_from: ESTABLISHED.iso8601)

    assert_equal 422, last_response.status
    assert_includes json_body['errors'].map { |e| e['pointer'] }, '/effective_from'
    assert_match(/correct the placement/i, json_body['errors'].first['detail'])
    assert_equal @texas[:id], Org.find(@austin[:id])[:parent_id]
  end

  def test_moving_reparents_and_rewrites_the_path
    header 'If-Match', etag_for(@austin[:id])
    move(@austin[:id], @arizona[:id])

    assert_equal 200, last_response.status
    assert_equal @arizona[:id], json_body['parent_id']
    assert_equal "/#{@org[:id]}/#{@arizona[:id]}/#{@austin[:id]}/", json_body['path']
    assert_equal 0, violations
  end

  # The move is the only writer of parent_id, so it carries the version bump
  # that makes a held ETag stale for anyone editing concurrently.
  def test_a_move_bumps_the_version
    before = etag_for(@austin[:id])
    header 'If-Match', before
    move(@austin[:id], @arizona[:id])

    refute_equal before, last_response.headers['etag']
    assert_equal 2, json_body['version']
  end

  def test_a_move_requires_if_match
    move(@austin[:id], @arizona[:id])

    assert_equal 428, last_response.status
  end

  def test_a_stale_if_match_is_refused
    move(@austin[:id], @arizona[:id], { 'HTTP_IF_MATCH' => '"99"' })

    assert_equal 412, last_response.status
  end

  def test_moving_to_the_wrong_level_is_a_field_error
    header 'If-Match', etag_for(@texas[:id])
    move(@texas[:id], @arizona[:id])

    assert_equal 422, last_response.status
    assert_includes json_body['errors'].map { |e| e['pointer'] }, '/parent_id'
  end

  def test_a_refused_move_changes_nothing
    before = Org.find(@texas[:id])[:path]
    header 'If-Match', etag_for(@texas[:id])
    move(@texas[:id], @arizona[:id])

    assert_equal before, Org.find(@texas[:id])[:path]
    assert_equal 0, violations
  end

  # Structure moves through this route and nowhere else, which is what keeps the
  # derived path cache single-writer.
  def test_parent_id_cannot_be_changed_through_patch
    header 'If-Match', etag_for(@austin[:id])
    patch_merge "/v1/org-units/#{@austin[:id]}", { 'parent_id' => @arizona[:id] }

    assert_equal 422, last_response.status
    assert_equal @texas[:id], Org.find(@austin[:id])[:parent_id]
  end
end

class OrgUnitMemberTest < APITest
  include OrgFixtures

  def setup
    super
    reset_tree!
    build_tree!
  end

  def test_reads_a_unit_with_an_etag
    get "/v1/org-units/#{@austin[:id]}"

    assert_equal 200, last_response.status
    assert_equal 'Austin', json_body['name']
    assert_equal '"1"', last_response.headers['etag']
  end

  def test_304_on_a_matching_if_none_match
    tag = etag_for(@austin[:id])
    header 'If-None-Match', tag
    get "/v1/org-units/#{@austin[:id]}"

    assert_equal 304, last_response.status
  end

  def test_404_for_an_unknown_id
    get '/v1/org-units/01a00000-0000-7000-8000-00000000dead'

    assert_equal 404, last_response.status
  end

  def test_renaming_bumps_the_version
    header 'If-Match', etag_for(@austin[:id])
    patch_merge "/v1/org-units/#{@austin[:id]}", { 'name' => 'Austin Metro' }

    assert_equal 200, last_response.status
    assert_equal 'Austin Metro', json_body['name']
    assert_equal 2, json_body['version']
  end

  def test_a_rename_does_not_change_the_path
    before = Org.find(@austin[:id])[:path]
    header 'If-Match', etag_for(@austin[:id])
    patch_merge "/v1/org-units/#{@austin[:id]}", { 'name' => 'Austin Metro' }

    assert_equal before, Org.find(@austin[:id])[:path], 'paths are ids, so a rename is local'
  end

  def test_a_blank_name_is_refused
    header 'If-Match', etag_for(@austin[:id])
    patch_merge "/v1/org-units/#{@austin[:id]}", { 'name' => '  ' }

    assert_equal 422, last_response.status
  end

  # Retirement, not deletion: a unit that has held clinics must stay resolvable
  # or their history stops making sense.
  def test_delete_retires_rather_than_removes
    header 'If-Match', etag_for(@austin[:id])
    delete "/v1/org-units/#{@austin[:id]}"

    assert_equal 204, last_response.status
    refute_nil Org.find(@austin[:id]), 'the row survives'
    refute_nil Org.find(@austin[:id])[:retired_at]
  end

  def test_a_unit_with_children_cannot_be_retired
    header 'If-Match', etag_for(@texas[:id])
    delete "/v1/org-units/#{@texas[:id]}"

    assert_equal 422, last_response.status
    assert_nil Org.find(@texas[:id])[:retired_at]
  end

  def test_rejects_unsupported_methods_with_allow
    put "/v1/org-units/#{@austin[:id]}", '{}', 'CONTENT_TYPE' => 'application/json'

    assert_equal 405, last_response.status
    assert_equal 'GET, PATCH, DELETE', last_response.headers['allow']
  end
end

class OrgPlacementsTest < APITest
  include OrgFixtures

  def setup
    super
    reset_tree!
    build_tree!
  end

  def test_a_new_unit_has_one_open_placement
    get "/v1/org-units/#{@austin[:id]}/placements"

    assert_equal 200, last_response.status
    assert_equal 1, json_body['data'].length
    assert_nil json_body['data'].first['effective_to']
  end

  # parent_id and path are a cache of the placement open NOW. Accepting a
  # future date would rewrite a whole subtree's paths to describe a tree that
  # does not exist yet, and nothing here runs on a schedule to put it right on
  # the day. The same rule applies to clinics.
  def test_a_move_dated_in_the_future_is_refused
    header 'If-Match', etag_for(@austin[:id])
    post "/v1/org-units/#{@austin[:id]}/move",
         JSON.generate({ 'parent_id' => @arizona[:id], 'effective_from' => (Date.today + 1).iso8601 }),
         'CONTENT_TYPE' => 'application/json'

    assert_equal 422, last_response.status
    assert_includes json_body['errors'].map { |e| e['pointer'] }, '/effective_from'
    assert_equal @texas[:id], Org.find(@austin[:id])[:parent_id]
  end

  # The question the whole temporal design exists to answer, over HTTP.
  def test_a_move_leaves_a_closed_interval_and_an_open_one
    today = Date.today.iso8601
    header 'If-Match', etag_for(@austin[:id])
    post "/v1/org-units/#{@austin[:id]}/move",
         JSON.generate({ 'parent_id' => @arizona[:id], 'effective_from' => today }),
         'CONTENT_TYPE' => 'application/json'
    assert_equal 200, last_response.status

    get "/v1/org-units/#{@austin[:id]}/placements"
    history = json_body['data']

    assert_equal 2, history.length
    assert_equal today, history.first['effective_to'], 'the first interval ends where the second begins'
    assert_nil history.last['effective_to']
    assert_equal @arizona[:id], history.last['parent_id']
  end

  # Corrections are append-with-tombstone, so a superseded assertion is hidden
  # by default and available on request.
  def test_superseded_placements_are_hidden_unless_asked_for
    wrong = Org.current_placement(@austin[:id])
    Org.correct_placement!(wrong[:id], parent_id: @arizona[:id], note: 'recorded against the wrong area')

    get "/v1/org-units/#{@austin[:id]}/placements"
    assert_equal 1, json_body['data'].length

    get "/v1/org-units/#{@austin[:id]}/placements?include_superseded=true"
    assert_equal 2, json_body['data'].length
    tombstoned = json_body['data'].find { |p| p['superseded_at'] }
    assert_equal 'recorded against the wrong area', tombstoned['note']
  end

  def test_404_for_an_unknown_unit
    get '/v1/org-units/01a00000-0000-7000-8000-00000000dead/placements'

    assert_equal 404, last_response.status
  end
end

class OrgUnitAuthorizationTest < APITest
  include OrgFixtures

  def authenticate_by_default? = false

  def setup
    super
    reset_tree!
    build_tree!
    Session.with_redis(&:flushdb) if TestSupport.redis_available?
  end

  def sign_in_as!(role)
    Identity.create(email: "#{role}@crescendoaba.example", full_name: "Test #{role}",
                    role: role, password: 'a decent test password')
    post_json '/v1/auth/session', { 'email' => "#{role}@crescendoaba.example",
                                    'password' => 'a decent test password' }
    raise "sign-in failed: #{last_response.status}" unless last_response.status == 201
  end

  def test_anonymous_callers_are_refused
    get '/v1/org-units'
    assert_equal 401, last_response.status

    get '/v1/org-unit-types'
    assert_equal 401, last_response.status
  end

  # Reading the tree went to everyone who can read a clinic, because a clinic
  # list cannot render where its rows belong otherwise.
  def test_a_viewer_can_read_the_tree
    require_redis!
    sign_in_as!('viewer')

    get '/v1/org-units'
    assert_equal 200, last_response.status
  end

  def test_a_viewer_cannot_restructure_it
    require_redis!
    sign_in_as!('viewer')

    post_json '/v1/org-units', { 'unit_type' => 'area', 'name' => 'New', 'parent_id' => @org[:id] }
    assert_equal 403, last_response.status
  end

  # Restructuring is an administrator's act, not something everyone who can edit
  # a clinic inherits.
  def test_a_coordinator_cannot_restructure_it
    require_redis!
    sign_in_as!('coordinator')

    post_json '/v1/org-units', { 'unit_type' => 'area', 'name' => 'New', 'parent_id' => @org[:id] }
    assert_equal 403, last_response.status
  end

  def test_an_administrator_can
    require_redis!
    sign_in_as!('administrator')

    post_json '/v1/org-units', { 'unit_type' => 'area', 'name' => 'New', 'parent_id' => @org[:id] }
    assert_equal 201, last_response.status
  end

  def test_authorization_precedes_validation
    require_redis!
    sign_in_as!('viewer')

    post_json '/v1/org-units', { 'name' => '' }
    assert_equal 403, last_response.status, 'a viewer must not receive schema feedback'
  end
end
