# ABOUTME: Tests the org tree operations against real DuckDB: placement, moves, corrections.
# ABOUTME: The recurring assertion is that the cache and its source never disagree.

# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../lib/org'

# Every test here ends up asking the same question in some form: does the
# derived cache still agree with the placements it is derived from? That is the
# whole risk of this design, so it is checked after every mutation rather than
# in one test at the end.
class OrgTest < StorageTest
  JAN = Date.new(2026, 1, 1)
  JUN = Date.new(2026, 6, 1)

  def setup
    super
    Store.with do |con|
      con.query('DELETE FROM org_placements')
      con.query('DELETE FROM org_units')
    end
    @org = Org.create!(unit_type: 'organization', name: 'Crescendo', parent_id: nil, effective_from: JAN)
    @texas = Org.create!(unit_type: 'area', name: 'Texas', parent_id: @org[:id], effective_from: JAN)
    @arizona = Org.create!(unit_type: 'area', name: 'Arizona', parent_id: @org[:id], effective_from: JAN)
    @austin = Org.create!(unit_type: 'market', name: 'Austin', parent_id: @texas[:id], effective_from: JAN)
  end

  def violations
    Store.with { |con| con.query('SELECT id FROM v_org_integrity').to_a.flatten }
  end

  def assert_consistent
    assert_empty violations, 'the cache and the placements disagree'
  end

  # ---------------------------------------------------------------------------
  # Creating
  # ---------------------------------------------------------------------------

  def test_creating_a_unit_writes_both_the_cache_and_its_source
    assert_consistent
    refute_nil Org.current_placement(@austin[:id]), 'a unit with no placement is a cache entry with no truth'
  end

  def test_the_path_is_the_ancestor_chain_of_ids
    assert_equal "/#{@org[:id]}/", @org[:path]
    assert_equal "/#{@org[:id]}/#{@texas[:id]}/", @texas[:path]
    assert_equal "/#{@org[:id]}/#{@texas[:id]}/#{@austin[:id]}/", @austin[:path]
  end

  def test_depth_comes_from_the_type_not_from_the_caller
    assert_equal 0, @org[:depth]
    assert_equal 1, @texas[:depth]
    assert_equal 2, @austin[:depth]
  end

  def test_only_the_root_carries_the_root_marker
    assert_equal true, @org[:is_root]
    assert_nil @texas[:is_root]
  end

  def test_a_non_root_requires_a_parent
    error = assert_raises(Org::Error) do
      Org.create!(unit_type: 'area', name: 'Nowhere', parent_id: nil, effective_from: JAN)
    end
    assert_match(/requires a parent/, error.message)
  end

  def test_the_root_refuses_one
    assert_raises(Org::Error) do
      Org.create!(unit_type: 'organization', name: 'Second', parent_id: @org[:id], effective_from: JAN)
    end
  end

  # Depth is fixed by type, so this is the only structural mistake a caller can
  # make, and it is worth a message that says what went wrong.
  def test_a_parent_at_the_wrong_level_is_refused
    error = assert_raises(Org::WrongDepth) do
      Org.create!(unit_type: 'market', name: 'Misplaced', parent_id: @org[:id], effective_from: JAN)
    end
    assert_match(/must be at 1/, error.message)
  end

  def test_an_unknown_parent_is_refused
    assert_raises(Org::Error) do
      Org.create!(unit_type: 'market', name: 'Orphan', parent_id: 'nobody', effective_from: JAN)
    end
  end

  def test_an_unknown_type_is_refused
    assert_raises(Org::Error) do
      Org.create!(unit_type: 'region', name: 'Region', parent_id: @org[:id], effective_from: JAN)
    end
  end

  # ---------------------------------------------------------------------------
  # Reading
  # ---------------------------------------------------------------------------

  def test_the_root_is_findable_without_knowing_its_id
    assert_equal @org[:id], Org.root[:id]
  end

  def test_children_are_direct_only
    ids = Org.children(@org[:id]).map { |u| u[:id] }
    assert_equal [@arizona[:id], @texas[:id]].sort, ids.sort
    refute_includes ids, @austin[:id], 'a grandchild is not a child'
  end

  # The prefix includes the unit itself, which is what scope wants: somebody
  # scoped to a market can see the market.
  def test_a_subtree_includes_its_own_root
    ids = Org.subtree(@texas[:id]).map { |u| u[:id] }

    assert_equal [@texas[:id], @austin[:id]], ids
  end

  def test_a_subtree_excludes_a_sibling
    refute_includes Org.subtree(@texas[:id]).map { |u| u[:id] }, @arizona[:id]
  end

  def test_ancestors_run_root_first
    assert_equal [@org[:id], @texas[:id], @austin[:id]], Org.ancestors(@austin[:id]).map { |u| u[:id] }
  end

  def test_the_whole_tree_comes_back_in_tree_order
    ordered = Org.all.map { |u| u[:name] }

    assert_equal 'Crescendo', ordered.first
    # Austin sits directly after Texas, not after every other area.
    assert_equal 1, ordered.index('Austin') - ordered.index('Texas')
  end

  def test_which_level_holds_clinics_is_a_query_not_a_constant
    assert_equal ['market'], Org.clinic_bearing_types.map { |t| t[:code] }
  end

  # ---------------------------------------------------------------------------
  # Moving
  # ---------------------------------------------------------------------------

  def test_moving_reparents_the_unit_and_rewrites_its_path
    moved = Org.move!(@austin[:id], @arizona[:id], effective_from: JUN)

    assert_equal @arizona[:id], moved[:parent_id]
    assert_equal "/#{@org[:id]}/#{@arizona[:id]}/#{@austin[:id]}/", moved[:path]
    assert_consistent
  end

  def test_a_move_rewrites_every_descendant_path
    # Give Texas a second level below it so there is something to carry along.
    round_rock = Org.create!(unit_type: 'market', name: 'Round Rock', parent_id: @texas[:id], effective_from: JAN)

    Org.move!(round_rock[:id], @arizona[:id], effective_from: JUN)

    reread = Org.find(round_rock[:id])
    assert_equal "/#{@org[:id]}/#{@arizona[:id]}/#{round_rock[:id]}/", reread[:path]
    assert_consistent
  end

  def test_a_move_closes_the_old_placement_and_opens_a_new_one
    Org.move!(@austin[:id], @arizona[:id], effective_from: JUN)

    history = Org.placements(@austin[:id])
    assert_equal 2, history.length
    assert_equal JUN, history.first[:effective_to], 'the first interval ends where the second begins'
    assert_nil history.last[:effective_to]
    assert_equal @arizona[:id], history.last[:parent_id]
  end

  def test_a_move_never_changes_depth
    before = Org.find(@austin[:id])[:depth]
    Org.move!(@austin[:id], @arizona[:id], effective_from: JUN)

    assert_equal before, Org.find(@austin[:id])[:depth]
  end

  def test_a_unit_cannot_move_under_a_sibling_at_its_own_level
    assert_raises(Org::WrongDepth) { Org.move!(@texas[:id], @arizona[:id], effective_from: JUN) }
  end

  # Moving a unit beneath itself is refused. Which guard fires is worth stating
  # precisely, because it is not the one you would expect: depth is fixed by
  # type, so a descendant is always at a GREATER depth than its ancestor and can
  # never be the "exactly one level up" parent the depth rule demands. The depth
  # check therefore rejects every cycle before the cycle check is reached.
  #
  # The cycle guard in Org#move! is consequently unreachable today. It is kept
  # deliberately: it stops being unreachable the moment two types share a depth,
  # and an unguarded subtree move is not a mistake worth discovering in
  # production. This test asserts the refusal, not which exception carries it.
  def test_a_unit_cannot_move_beneath_itself
    assert_raises(Org::Error) { Org.move!(@texas[:id], @austin[:id], effective_from: JUN) }
    assert_equal "/#{@org[:id]}/#{@texas[:id]}/", Org.find(@texas[:id])[:path]
  end

  # The reason the guard above cannot fire, stated as a property rather than
  # left implicit in a comment.
  def test_every_type_sits_at_a_distinct_depth_which_is_what_makes_cycles_impossible
    depths = Org.types(include_retired: true).map { |t| t[:depth] }

    assert_equal depths.uniq, depths, 'two types at one depth would make a cycle reachable'
  end

  def test_a_failed_move_changes_nothing
    before = Org.find(@texas[:id])
    placements_before = Org.placements(@texas[:id]).length

    assert_raises(Org::Error) { Org.move!(@texas[:id], @austin[:id], effective_from: JUN) }

    assert_equal before[:path], Org.find(@texas[:id])[:path]
    assert_equal placements_before, Org.placements(@texas[:id]).length
    assert_consistent
  end

  # ---------------------------------------------------------------------------
  # History
  # ---------------------------------------------------------------------------

  def test_the_parent_on_a_past_date_is_the_one_that_was_current_then
    Org.move!(@austin[:id], @arizona[:id], effective_from: JUN)

    assert_equal @texas[:id], Org.parent_as_of(@austin[:id], Date.new(2026, 3, 15))
    assert_equal @arizona[:id], Org.parent_as_of(@austin[:id], Date.new(2026, 7, 1))
  end

  # Half-open intervals: the boundary date belongs to the new placement, so no
  # date is ever covered twice.
  def test_the_boundary_date_belongs_to_the_new_placement
    Org.move!(@austin[:id], @arizona[:id], effective_from: JUN)

    assert_equal @arizona[:id], Org.parent_as_of(@austin[:id], JUN)
    assert_equal @texas[:id], Org.parent_as_of(@austin[:id], JUN - 1)
  end

  def test_a_date_before_the_first_placement_has_no_parent
    assert_nil Org.parent_as_of(@austin[:id], Date.new(2025, 1, 1))
  end

  # The question the whole temporal design exists for.
  def test_the_ancestor_chain_can_be_reconstructed_for_a_past_date
    Org.move!(@austin[:id], @arizona[:id], effective_from: JUN)

    march = Org.ancestors_as_of(@austin[:id], Date.new(2026, 3, 15)).map { |u| u[:name] }
    july = Org.ancestors_as_of(@austin[:id], Date.new(2026, 7, 1)).map { |u| u[:name] }

    assert_equal %w[Crescendo Texas], march
    assert_equal %w[Crescendo Arizona], july
  end

  # ---------------------------------------------------------------------------
  # Corrections
  # ---------------------------------------------------------------------------

  def test_a_correction_tombstones_the_wrong_row_rather_than_editing_it
    wrong = Org.current_placement(@austin[:id])
    Org.correct_placement!(wrong[:id], parent_id: @arizona[:id], note: 'recorded against the wrong area')

    all = Org.placements(@austin[:id], include_superseded: true)
    tombstoned = all.find { |p| p[:id] == wrong[:id] }

    refute_nil tombstoned[:superseded_at]
    assert_equal 'recorded against the wrong area', tombstoned[:note]
    refute_nil tombstoned[:superseded_by]
  end

  def test_a_correction_rebuilds_the_cache_so_the_tree_reflects_the_truth
    wrong = Org.current_placement(@austin[:id])
    Org.correct_placement!(wrong[:id], parent_id: @arizona[:id], note: 'wrong area')

    assert_equal @arizona[:id], Org.find(@austin[:id])[:parent_id]
    assert_equal "/#{@org[:id]}/#{@arizona[:id]}/#{@austin[:id]}/", Org.find(@austin[:id])[:path]
    assert_consistent
  end

  def test_a_superseded_placement_is_not_the_current_one
    wrong = Org.current_placement(@austin[:id])
    Org.correct_placement!(wrong[:id], parent_id: @arizona[:id], note: 'wrong area')

    refute_equal wrong[:id], Org.current_placement(@austin[:id])[:id]
    assert_equal 1, Org.placements(@austin[:id]).length, 'the tombstoned row is excluded by default'
  end

  def test_a_correction_must_say_why
    wrong = Org.current_placement(@austin[:id])

    assert_raises(Org::Error) { Org.correct_placement!(wrong[:id], parent_id: @arizona[:id], note: '  ') }
  end

  def test_a_placement_cannot_be_corrected_twice
    wrong = Org.current_placement(@austin[:id])
    Org.correct_placement!(wrong[:id], parent_id: @arizona[:id], note: 'first')

    assert_raises(Org::Error) { Org.correct_placement!(wrong[:id], parent_id: @texas[:id], note: 'second') }
  end

  # A correction rewrites what was true then, so history changes too. That is
  # the point of a correction, as distinct from a move.
  def test_a_correction_changes_history_where_a_move_would_have_added_to_it
    wrong = Org.current_placement(@austin[:id])
    Org.correct_placement!(wrong[:id], parent_id: @arizona[:id], note: 'wrong area')

    assert_equal @arizona[:id], Org.parent_as_of(@austin[:id], Date.new(2026, 2, 1)),
                 'the corrected assertion covers the original interval'
  end

  # ---------------------------------------------------------------------------
  # The cache
  # ---------------------------------------------------------------------------

  def test_rebuilding_repairs_a_corrupted_cache
    # Shaped like a valid path -- delimited at both ends and containing its own
    # id, which the CHECKs require -- but pointing at the wrong ancestor. The
    # schema cannot object; only the view can.
    Store.with do |con|
      con.query('UPDATE org_units SET path = ? WHERE id = ?', "/#{@austin[:id]}/", @austin[:id])
    end
    refute_empty violations, 'the corruption must be visible first, or this test proves nothing'

    Org.rebuild_cache!

    assert_consistent
    assert_equal "/#{@org[:id]}/#{@texas[:id]}/#{@austin[:id]}/", Org.find(@austin[:id])[:path]
  end

  def test_rebuilding_a_healthy_tree_changes_nothing
    before = Org.all.map { |u| [u[:id], u[:path], u[:version]] }
    Org.rebuild_cache!

    assert_equal before, Org.all.map { |u| [u[:id], u[:path], u[:version]] },
                 'an idempotent rebuild must not churn versions'
  end

  def test_retiring_a_unit_leaves_it_findable
    Org.retire!(@arizona[:id])

    refute_nil Org.find(@arizona[:id])[:retired_at]
    refute_includes Org.all.map { |u| u[:id] }, @arizona[:id]
    assert_includes Org.all(include_retired: true).map { |u| u[:id] }, @arizona[:id]
  end
end
