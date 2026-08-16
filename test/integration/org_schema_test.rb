# ABOUTME: Tests the org hierarchy schema against a real migrated DuckDB.
# ABOUTME: The subject is which rules the database actually enforces, and which it cannot.

# frozen_string_literal: true

require_relative '../test_helper'

# The org tree gives up more to the database than clinics does, on purpose, and
# this file is where that trade is pinned down.
#
# Nothing points AT org_units -- no inbound foreign key, and parent_id carries
# no self-reference -- because an inbound FK would freeze the newest table in
# the system and a self-FK would make an interior node un-re-parentable. What is
# left in the schema is every rule expressible within a single row, plus two
# unique expression indexes. Everything else lives in v_org_integrity.
#
# So there are two kinds of test here: rules the database refuses outright, and
# rules only the view can see. Both matter, and confusing them is how a rule
# ends up enforced nowhere.
class OrgSchemaTest < StorageTest
  COLUMNS = 'id, unit_type, name, code, parent_id, path, depth, is_root, retired_at, ' \
            'created_at, updated_at, version'

  def setup
    super
    Store.with do |con|
      con.query('DELETE FROM org_placements')
      con.query('DELETE FROM org_units')
    end
  end

  def add_unit(id:, type:, name:, parent:, path:, depth:, root: nil, retired: nil, code: nil)
    now = Time.now.utc
    Store.with do |con|
      con.query("INSERT INTO org_units (#{COLUMNS}) VALUES (?,?,?,?,?,?,?,?,?,?,?,1)",
                id, type, name, code, parent, path, depth, root, retired, now, now)
    end
  end

  def build_tree!
    add_unit(id: 'org', type: 'organization', name: 'Crescendo', parent: nil, path: '/org/', depth: 0, root: true)
    add_unit(id: 'tx', type: 'area', name: 'Texas', parent: 'org', path: '/org/tx/', depth: 1)
    add_unit(id: 'aus', type: 'market', name: 'Austin', parent: 'tx', path: '/org/tx/aus/', depth: 2)
  end

  def violations
    Store.with { |con| con.query('SELECT id FROM v_org_integrity ORDER BY id').to_a.flatten }
  end

  # ---------------------------------------------------------------------------
  # The reference table
  # ---------------------------------------------------------------------------

  def test_the_three_levels_are_seeded_in_order
    codes = Store.with do |con|
      con.query('SELECT code FROM org_unit_types ORDER BY display_order').to_a.flatten
    end

    assert_equal %w[organization area market], codes
  end

  # Every "find the root" query in the system rests on this being one row.
  def test_exactly_one_type_is_the_root
    count = Store.with { |con| con.query('SELECT count(*) FROM org_unit_types WHERE is_root').to_a.first.first }
    assert_equal 1, count
  end

  # The backfill and every rollup assume clinics hang off exactly one level.
  def test_exactly_one_type_can_contain_clinics
    row = Store.with do |con|
      con.query('SELECT code FROM org_unit_types WHERE can_contain_clinics').to_a.flatten
    end

    assert_equal ['market'], row
  end

  def test_depths_are_contiguous_from_zero
    depths = Store.with { |con| con.query('SELECT depth FROM org_unit_types ORDER BY depth').to_a.flatten }
    assert_equal [0, 1, 2], depths
  end

  # ---------------------------------------------------------------------------
  # Rules the database enforces
  # ---------------------------------------------------------------------------

  def test_a_valid_tree_is_accepted
    build_tree!

    assert_equal 3, Store.with { |con| con.query('SELECT count(*) FROM org_units').to_a.first.first }
  end

  # Enforced by a unique index on a NULLABLE marker. A BOOLEAN NOT NULL column
  # could not express this: every `false` would collide with every other.
  def test_there_can_be_only_one_root
    build_tree!

    assert_raises(DuckDB::Error) do
      add_unit(id: 'org2', type: 'organization', name: 'Other', parent: nil, path: '/org2/', depth: 0, root: true)
    end
  end

  def test_siblings_cannot_share_a_name
    build_tree!

    assert_raises(DuckDB::Error) do
      add_unit(id: 'tx2', type: 'area', name: 'Texas', parent: 'org', path: '/org/tx2/', depth: 1)
    end
  end

  # The uniqueness is per-parent, not global. Two markets in different areas may
  # both be called Springfield, and in this industry they will be.
  def test_the_same_name_under_a_different_parent_is_fine
    build_tree!
    add_unit(id: 'aus2', type: 'market', name: 'Texas', parent: 'tx', path: '/org/tx/aus2/', depth: 2)

    assert_equal 2, Store.with { |con| con.query("SELECT count(*) FROM org_units WHERE name = 'Texas'").to_a.first.first }
  end

  # Partial indexes are not implemented in DuckDB, so retired rows are excluded
  # by mangling their index key instead. Without this, closing a market would
  # reserve its name forever.
  def test_retiring_a_unit_frees_its_name_for_reuse
    build_tree!
    Store.with { |con| con.query("UPDATE org_units SET retired_at = ? WHERE id = 'tx'", Time.now.utc) }

    add_unit(id: 'tx4', type: 'area', name: 'Texas', parent: 'org', path: '/org/tx4/', depth: 1)

    both = Store.with do |con|
      con.query("SELECT count(*) FROM org_units WHERE name = 'Texas' AND parent_id = 'org'").to_a.first.first
    end
    assert_equal 2, both, 'the retired unit and its replacement coexist'
  end

  def test_only_the_root_may_be_parentless
    assert_raises(DuckDB::Error) do
      add_unit(id: 'b1', type: 'area', name: 'B1', parent: nil, path: '/b1/', depth: 1)
    end
  end

  def test_a_path_must_be_delimited_at_both_ends
    build_tree!

    assert_raises(DuckDB::Error) do
      add_unit(id: 'b3', type: 'area', name: 'B3', parent: 'org', path: '/org/b3', depth: 1)
    end
  end

  # This is the exact shape of the scope predicate, so it is worth stating
  # precisely rather than by feel.
  #
  # `path LIKE '<scope_path>%'` where scope_path ends in '/' selects the scope
  # root AND its descendants, because `%` also matches the empty string. That is
  # what scope wants: a Market Director for Austin can see Austin. Written
  # instead as `'<scope_path>/%'` against a path that already ends in '/', the
  # doubled delimiter matches nothing at all.
  #
  # The trailing delimiter is what keeps a similarly-named sibling out: without
  # it, '/org/tx' would prefix-match '/org/tx2/' and a scope on one area would
  # silently include another.
  def test_the_scope_prefix_selects_the_root_and_its_descendants_only
    build_tree!
    add_unit(id: 'tx2', type: 'area', name: 'Texas Two', parent: 'org', path: '/org/tx2/', depth: 1)

    in_scope = Store.with do |con|
      con.query("SELECT id FROM org_units WHERE path LIKE '/org/tx/' || '%' ORDER BY id").to_a.flatten
    end

    assert_equal %w[aus tx], in_scope, 'the area itself and what is under it'
    refute_includes in_scope, 'tx2', 'never the similarly-named sibling'
  end

  def test_a_doubled_delimiter_matches_nothing
    build_tree!

    none = Store.with do |con|
      con.query("SELECT count(*) FROM org_units WHERE path LIKE '/org/tx/' || '/%'").to_a.first.first
    end
    assert_equal 0, none, 'the plausible-looking wrong predicate silently returns an empty scope'
  end

  def test_a_path_must_contain_its_own_id
    build_tree!

    assert_raises(DuckDB::Error) do
      add_unit(id: 'b4', type: 'area', name: 'B4', parent: 'org', path: '/org/elsewhere/', depth: 1)
    end
  end

  def test_the_unit_type_must_exist
    build_tree!

    assert_raises(DuckDB::Error) do
      add_unit(id: 'b5', type: 'region', name: 'B5', parent: 'org', path: '/org/b5/', depth: 1)
    end
  end

  def test_a_name_cannot_be_blank
    build_tree!

    assert_raises(DuckDB::Error) do
      add_unit(id: 'b6', type: 'area', name: '   ', parent: 'org', path: '/org/b6/', depth: 1)
    end
  end

  # ---------------------------------------------------------------------------
  # Placements
  # ---------------------------------------------------------------------------

  def add_placement(id:, subject:, parent:, from:, to: nil, kind: 'org_unit',
                    superseded_at: nil, superseded_by: nil, note: nil)
    Store.with do |con|
      con.query(<<~SQL, id, kind, subject, parent, from, to, Time.now.utc, 'u1', superseded_at, superseded_by, note)
        INSERT INTO org_placements (id, subject_kind, subject_id, parent_id, effective_from,
                                    effective_to, recorded_at, recorded_by, superseded_at,
                                    superseded_by, note)
        VALUES (?,?,?,?,?,?,?,?,?,?,?)
      SQL
    end
  end

  def test_an_open_placement_is_accepted
    add_placement(id: 'p1', subject: 'tx', parent: 'org', from: Date.new(2026, 1, 1))

    assert_equal 1, Store.with { |con| con.query('SELECT count(*) FROM org_placements').to_a.first.first }
  end

  def test_an_interval_cannot_end_before_it_starts
    assert_raises(DuckDB::Error) do
      add_placement(id: 'p2', subject: 'tx', parent: 'org',
                    from: Date.new(2026, 6, 1), to: Date.new(2026, 1, 1))
    end
  end

  # A correction nobody can explain later is barely better than an overwrite.
  def test_a_correction_must_carry_a_reason
    assert_raises(DuckDB::Error) do
      add_placement(id: 'p3', subject: 'tx', parent: 'org', from: Date.new(2026, 1, 1),
                    superseded_at: Time.now.utc, superseded_by: 'p9')
    end

    add_placement(id: 'p4', subject: 'tx', parent: 'org', from: Date.new(2026, 1, 1),
                  superseded_at: Time.now.utc, superseded_by: 'p9',
                  note: 'entered against the wrong market')
  end

  def test_a_replacement_cannot_be_named_without_a_tombstone
    assert_raises(DuckDB::Error) do
      add_placement(id: 'p5', subject: 'tx', parent: 'org', from: Date.new(2026, 1, 1),
                    superseded_by: 'p9', note: 'x')
    end
  end

  def test_the_subject_kind_is_closed
    assert_raises(DuckDB::Error) do
      add_placement(id: 'p6', subject: 'x', parent: 'org', from: Date.new(2026, 1, 1), kind: 'building')
    end
  end

  # ---------------------------------------------------------------------------
  # Rules only the view can see
  #
  # These are the ones given up by carrying no inbound foreign key and no
  # self-reference. The database accepts every insert below; the view is the
  # only thing that objects.
  # ---------------------------------------------------------------------------

  def test_a_healthy_tree_reports_no_violations
    build_tree!
    %w[org tx aus].each_with_index do |id, i|
      add_placement(id: "p#{i}", subject: id, parent: id == 'org' ? nil : (id == 'tx' ? 'org' : 'tx'),
                    from: Date.new(2026, 1, 1))
    end

    assert_empty violations
  end

  def test_an_orphan_parent_is_accepted_by_the_schema_and_caught_by_the_view
    add_unit(id: 'lost', type: 'area', name: 'Lost', parent: 'nobody', path: '/nobody/lost/', depth: 1)

    assert_includes violations, 'lost'
  end

  def test_a_parent_more_than_one_level_up_is_caught
    build_tree!
    add_placement(id: 'p0', subject: 'org', parent: nil, from: Date.new(2026, 1, 1))
    add_placement(id: 'p1', subject: 'tx', parent: 'org', from: Date.new(2026, 1, 1))
    add_placement(id: 'p2', subject: 'aus', parent: 'tx', from: Date.new(2026, 1, 1))
    # A market hanging directly off the organization: every row-level rule is
    # satisfied and the relationship is still wrong.
    add_unit(id: 'skip', type: 'market', name: 'Skipped', parent: 'org', path: '/org/skip/', depth: 2)
    add_placement(id: 'p3', subject: 'skip', parent: 'org', from: Date.new(2026, 1, 1))

    assert_includes violations, 'skip'
  end

  def test_a_depth_that_disagrees_with_its_type_is_caught
    build_tree!
    add_unit(id: 'deep', type: 'area', name: 'Deep', parent: 'tx', path: '/org/tx/deep/', depth: 2)

    assert_includes violations, 'deep'
  end

  # The cache-versus-source check. This is the one that makes the derived path
  # defensible rather than a second authority.
  def test_a_path_that_disagrees_with_the_parent_is_caught
    build_tree!
    Store.with { |con| con.query("UPDATE org_units SET path = '/org/wrong/aus/' WHERE id = 'aus'") }

    assert_includes violations, 'aus'
  end

  def test_a_unit_with_no_placement_is_caught
    build_tree!

    assert_equal %w[aus org tx], violations.sort, 'every unit is unplaced until a placement exists'
  end

  def test_a_placement_that_disagrees_with_the_cached_parent_is_caught
    build_tree!
    add_placement(id: 'p0', subject: 'org', parent: nil, from: Date.new(2026, 1, 1))
    add_placement(id: 'p1', subject: 'tx', parent: 'org', from: Date.new(2026, 1, 1))
    # The source says Austin sits under the organization; the cache says Texas.
    add_placement(id: 'p2', subject: 'aus', parent: 'org', from: Date.new(2026, 1, 1))

    assert_includes violations, 'aus'
  end

  # A superseded placement is not the current one, so it must not be what the
  # cache is compared against.
  def test_a_superseded_placement_does_not_count_as_current
    build_tree!
    add_placement(id: 'p0', subject: 'org', parent: nil, from: Date.new(2026, 1, 1))
    add_placement(id: 'p1', subject: 'tx', parent: 'org', from: Date.new(2026, 1, 1))
    add_placement(id: 'bad', subject: 'aus', parent: 'org', from: Date.new(2026, 1, 1),
                  superseded_at: Time.now.utc, superseded_by: 'good', note: 'wrong market')
    add_placement(id: 'good', subject: 'aus', parent: 'tx', from: Date.new(2026, 1, 1))

    assert_empty violations, 'the corrected placement is the one that counts'
  end

  # A closed placement is history, not the present.
  def test_a_closed_placement_does_not_count_as_current
    build_tree!
    add_placement(id: 'p0', subject: 'org', parent: nil, from: Date.new(2026, 1, 1))
    add_placement(id: 'p1', subject: 'tx', parent: 'org', from: Date.new(2026, 1, 1))
    add_placement(id: 'old', subject: 'aus', parent: 'org',
                  from: Date.new(2025, 1, 1), to: Date.new(2026, 1, 1))
    add_placement(id: 'now', subject: 'aus', parent: 'tx', from: Date.new(2026, 1, 1))

    assert_empty violations
  end
end
