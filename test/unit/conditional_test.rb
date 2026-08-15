# ABOUTME: Tests for ETag generation and RFC 9110 precondition evaluation.
# ABOUTME: The strong/weak comparison rules are the point -- getting them wrong breaks every write.

# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../../lib/conditional'

# No database and no HTTP here on purpose: preconditions are pure logic, and
# testing them through the app would hide which rule actually failed.
class ConditionalTest < Minitest::Test
  # ---------------------------------------------------------------------------
  # Entity tags
  # ---------------------------------------------------------------------------

  def test_clinic_etag_is_strong
    etag = Conditional.clinic_etag(3)
    assert_equal '"3"', etag
    refute etag.start_with?('W/'), 'If-Match uses strong comparison; a weak tag can never satisfy it'
  end

  def test_clinic_etag_changes_with_version
    refute_equal Conditional.clinic_etag(1), Conditional.clinic_etag(2)
  end

  def test_collection_etag_reflects_member_versions
    rows = [{ id: 'a', version: 1 }, { id: 'b', version: 1 }]
    bumped = [{ id: 'a', version: 1 }, { id: 'b', version: 2 }]

    assert_equal Conditional.collection_etag(rows), Conditional.collection_etag(rows)
    refute_equal Conditional.collection_etag(rows), Conditional.collection_etag(bumped)
  end

  def test_collection_etag_reflects_membership
    refute_equal Conditional.collection_etag([{ id: 'a', version: 1 }]),
                 Conditional.collection_etag([{ id: 'a', version: 1 }, { id: 'b', version: 1 }])
  end

  def test_collection_etag_is_strong
    refute Conditional.collection_etag([{ id: 'a', version: 1 }]).start_with?('W/')
  end

  # ---------------------------------------------------------------------------
  # Comparison functions -- RFC 9110 8.8.3.2, including its own truth table
  # ---------------------------------------------------------------------------

  def test_strong_comparison_table
    assert Conditional.strong_match?('"1"', '"1"')
    refute Conditional.strong_match?('W/"1"', 'W/"1"'), 'a weak tag does not strongly match even itself'
    refute Conditional.strong_match?('W/"1"', '"1"')
    refute Conditional.strong_match?('W/"1"', 'W/"2"')
    refute Conditional.strong_match?('"1"', '"2"')
  end

  def test_weak_comparison_table
    assert Conditional.weak_match?('W/"1"', 'W/"1"')
    assert Conditional.weak_match?('W/"1"', '"1"')
    assert Conditional.weak_match?('"1"', '"1"')
    refute Conditional.weak_match?('W/"1"', 'W/"2"')
  end

  # ---------------------------------------------------------------------------
  # Field parsing
  # ---------------------------------------------------------------------------

  def test_parse_tags_handles_absence_and_lists
    assert_nil Conditional.parse_tags(nil)
    assert_nil Conditional.parse_tags('   ')
    assert_equal ['*'], Conditional.parse_tags('*')
    assert_equal ['"1"'], Conditional.parse_tags('"1"')
    assert_equal ['"1"', '"2"', 'W/"3"'], Conditional.parse_tags('"1", "2", W/"3"')
  end

  # ---------------------------------------------------------------------------
  # Evaluation -- RFC 9110 13.2.2
  # ---------------------------------------------------------------------------

  def evaluate(**overrides)
    Conditional.evaluate(**{
      if_match: nil, if_none_match: nil, current_etag: '"1"', safe_method: false, require_if_match: false
    }.merge(overrides))
  end

  def test_no_preconditions_proceeds
    assert_equal :proceed, evaluate
  end

  def test_missing_if_match_when_required
    assert_equal :precondition_required, evaluate(require_if_match: true)
    assert_equal :proceed, evaluate(require_if_match: true, if_match: '"1"')
  end

  def test_if_match_matching_proceeds
    assert_equal :proceed, evaluate(if_match: '"1"')
  end

  def test_if_match_mismatch_fails
    assert_equal :precondition_failed, evaluate(if_match: '"2"')
  end

  def test_if_match_accepts_any_when_resource_exists
    assert_equal :proceed, evaluate(if_match: '*')
    assert_equal :precondition_failed, evaluate(if_match: '*', current_etag: nil)
  end

  def test_if_match_with_weak_tag_always_fails
    # This is the trap RFC 9110 13.1.1 sets: a client sending back a weak tag
    # can never satisfy If-Match, no matter how current it is.
    assert_equal :precondition_failed, evaluate(if_match: 'W/"1"')
  end

  def test_if_match_list_succeeds_when_any_member_matches
    assert_equal :proceed, evaluate(if_match: '"9", "1"')
  end

  def test_if_none_match_on_safe_method_yields_304
    assert_equal :not_modified, evaluate(if_none_match: '"1"', safe_method: true)
  end

  def test_if_none_match_uses_weak_comparison
    # Weak comparison for If-None-Match, so a weak tag DOES match here -- the
    # opposite of the If-Match rule above.
    assert_equal :not_modified, evaluate(if_none_match: 'W/"1"', safe_method: true)
  end

  def test_if_none_match_on_unsafe_method_yields_412
    assert_equal :precondition_failed, evaluate(if_none_match: '"1"', safe_method: false)
  end

  def test_if_none_match_star_against_existing_resource
    assert_equal :not_modified, evaluate(if_none_match: '*', safe_method: true)
    assert_equal :precondition_failed, evaluate(if_none_match: '*', safe_method: false)
  end

  def test_if_none_match_star_against_missing_resource_proceeds
    # This is the create-if-absent primitive.
    assert_equal :proceed, evaluate(if_none_match: '*', current_etag: nil, safe_method: false)
  end

  def test_if_none_match_not_matching_proceeds
    assert_equal :proceed, evaluate(if_none_match: '"2"', safe_method: true)
  end

  # RFC 9110 13.2.2 fixes the evaluation order, and the order is observable:
  # when If-Match fails, If-None-Match must never be reached.
  def test_if_match_is_evaluated_before_if_none_match
    result = evaluate(if_match: '"2"', if_none_match: '"1"', safe_method: true)
    assert_equal :precondition_failed, result,
                 'a failed If-Match must short-circuit before If-None-Match could produce 304'
  end

  def test_if_none_match_still_evaluated_when_if_match_passes
    assert_equal :not_modified, evaluate(if_match: '"1"', if_none_match: '"1"', safe_method: true)
  end
end
