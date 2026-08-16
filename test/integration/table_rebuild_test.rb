# ABOUTME: Tests that rebuilding a table leaves its parent droppable afterwards.
# ABOUTME: The subject is DuckDB's stale dependency after RENAME, not migration mechanics.

# frozen_string_literal: true

require 'minitest/autorun'
require 'fileutils'
require 'tmpdir'
require 'duckdb'

require File.expand_path('../../migrator.rb', __dir__)

# THE BUG THIS EXISTS FOR
#
# DuckDB records a foreign-key dependency on the parent under the CHILD'S
# CREATION NAME, and never updates it when the child is renamed. So the rebuild
# pattern
#
#   CREATE TABLE t__new (...); INSERT; DROP TABLE t; ALTER TABLE t__new RENAME TO t
#
# leaves the parent believing a table called `t__new` still references it,
# forever. The record is written to disk and survives a reconnect, and the
# failure does not appear at rebuild time -- it appears the next time anybody
# tries to drop or restructure the parent, which is typically a migration or two
# later and looks unrelated.
#
# Since a rebuild is the *normal* migration in DuckDB, that pattern poisons a
# little more of the schema every time it is used. The fix is to never rename: a
# table is always created under the name it keeps.
#
# These tests are deliberately about DuckDB's behaviour rather than about
# Migrator, because the thing to protect is the pattern the migrator's header
# tells people to write by hand in a .sql file.
class TableRebuildTest < Minitest::Test
  def setup
    super
    @tmp = Dir.mktmpdir('crescendo-rebuild')
    @path = File.join(@tmp, 'rebuild.duckdb')
    @database = DuckDB::Database.open(@path)
    @con = @database.connect
    seed_parent_and_child
  end

  def teardown
    @con.close
    FileUtils.rm_rf(@tmp)
    super
  end

  def seed_parent_and_child
    @con.query('CREATE TABLE clinic_statuses (code VARCHAR PRIMARY KEY, label VARCHAR NOT NULL)')
    @con.query("INSERT INTO clinic_statuses VALUES ('open', 'Open')")
    @con.query(<<~SQL)
      CREATE TABLE clinics (
        id VARCHAR NOT NULL, name VARCHAR NOT NULL, status VARCHAR NOT NULL,
        PRIMARY KEY (id),
        FOREIGN KEY (status) REFERENCES clinic_statuses (code),
        CHECK (length(trim(name)) > 0)
      )
    SQL
    @con.query("INSERT INTO clinics VALUES ('c1', 'Cedar Park', 'open')")
  end

  def dropping_the_parent
    @con.query('DROP TABLE clinics')
    @con.query('DROP TABLE clinic_statuses')
    nil
  rescue DuckDB::Error => e
    e.message
  end

  # ---------------------------------------------------------------------------
  # The bug, pinned. If a future DuckDB fixes this, this test tells us.
  # ---------------------------------------------------------------------------

  def test_the_rename_pattern_poisons_the_parent
    rebuild_by_renaming

    failure = dropping_the_parent
    refute_nil failure, 'if this passes, DuckDB has fixed the stale dependency and the workaround can go'
    assert_includes failure, 'clinics__new',
                    'the parent still names the scratch table that no longer exists'
  end

  # ---------------------------------------------------------------------------
  # The pattern the migrator should document instead.
  # ---------------------------------------------------------------------------

  def test_the_recreate_pattern_leaves_the_parent_droppable
    rebuild_without_renaming

    assert_nil dropping_the_parent, 'a rebuilt table must not poison the table it references'
  end

  def test_the_recreate_pattern_preserves_the_rows
    rebuild_without_renaming

    assert_equal [['c1', 'Cedar Park', 'open', 40]],
                 @con.query('SELECT id, name, status, capacity FROM clinics').to_a
  end

  def test_the_recreate_pattern_preserves_the_constraints
    rebuild_without_renaming

    kinds = @con.query(<<~SQL).to_a.to_h
      SELECT constraint_type, count(*) FROM duckdb_constraints()
      WHERE table_name = 'clinics' GROUP BY 1
    SQL

    assert_equal 1, kinds['PRIMARY KEY']
    assert_equal 1, kinds['FOREIGN KEY'], 'the foreign key must survive the rebuild'
    assert_operator kinds['CHECK'], :>=, 2, 'the original CHECK plus the new one'
  end

  def test_the_new_constraint_is_actually_enforced_after_the_rebuild
    rebuild_without_renaming

    error = assert_raises(DuckDB::Error) do
      @con.query("INSERT INTO clinics VALUES ('c2', 'Round Rock', 'open', -5)")
    end
    assert_includes error.message, 'CHECK'
  end

  # A rebuilt table can itself be rebuilt again. The poisoning is cumulative
  # under the rename pattern, so this is the case that would fail second.
  def test_a_table_can_be_rebuilt_twice_and_still_leave_the_parent_droppable
    rebuild_without_renaming
    rebuild_again_adding_a_column

    assert_nil dropping_the_parent
  end

  # The dependency is persisted, so a fresh connection must see the same thing.
  # This is what makes the bug survive a deploy rather than a process.
  def test_the_clean_pattern_survives_a_reconnect
    rebuild_without_renaming
    @con.close
    @con = DuckDB::Database.open(@path).connect

    assert_nil dropping_the_parent
  end

  private

  # What migrator.rb documents today.
  def rebuild_by_renaming
    @con.query('BEGIN TRANSACTION')
    @con.query(<<~SQL)
      CREATE TABLE clinics__new (
        id VARCHAR NOT NULL, name VARCHAR NOT NULL, status VARCHAR NOT NULL,
        capacity INTEGER NOT NULL,
        PRIMARY KEY (id),
        FOREIGN KEY (status) REFERENCES clinic_statuses (code),
        CHECK (length(trim(name)) > 0),
        CHECK (capacity >= 0)
      )
    SQL
    @con.query('INSERT INTO clinics__new SELECT id, name, status, 40 FROM clinics')
    @con.query('DROP TABLE clinics')
    @con.query('ALTER TABLE clinics__new RENAME TO clinics')
    @con.query('COMMIT')
  end

  # What it should document. The scratch table holds the rows while the real one
  # is recreated under its own name, so no table is ever renamed and no ghost
  # dependency is recorded.
  def rebuild_without_renaming
    @con.query('BEGIN TRANSACTION')
    @con.query('DROP TABLE IF EXISTS clinics__copy')
    @con.query('CREATE TABLE clinics__copy (id VARCHAR, name VARCHAR, status VARCHAR, capacity INTEGER)')
    @con.query('INSERT INTO clinics__copy SELECT id, name, status, 40 FROM clinics')
    @con.query('DROP TABLE clinics')
    @con.query(<<~SQL)
      CREATE TABLE clinics (
        id VARCHAR NOT NULL, name VARCHAR NOT NULL, status VARCHAR NOT NULL,
        capacity INTEGER NOT NULL,
        PRIMARY KEY (id),
        FOREIGN KEY (status) REFERENCES clinic_statuses (code),
        CHECK (length(trim(name)) > 0),
        CHECK (capacity >= 0)
      )
    SQL
    @con.query('INSERT INTO clinics SELECT id, name, status, capacity FROM clinics__copy')
    @con.query('DROP TABLE clinics__copy')
    @con.query('COMMIT')
  end

  def rebuild_again_adding_a_column
    @con.query('BEGIN TRANSACTION')
    @con.query('DROP TABLE IF EXISTS clinics__copy')
    @con.query('CREATE TABLE clinics__copy (id VARCHAR, name VARCHAR, status VARCHAR, capacity INTEGER)')
    @con.query('INSERT INTO clinics__copy SELECT id, name, status, capacity FROM clinics')
    @con.query('DROP TABLE clinics')
    @con.query(<<~SQL)
      CREATE TABLE clinics (
        id VARCHAR NOT NULL, name VARCHAR NOT NULL, status VARCHAR NOT NULL,
        capacity INTEGER NOT NULL, cost_center VARCHAR,
        PRIMARY KEY (id),
        FOREIGN KEY (status) REFERENCES clinic_statuses (code),
        CHECK (length(trim(name)) > 0),
        CHECK (capacity >= 0)
      )
    SQL
    @con.query('INSERT INTO clinics SELECT id, name, status, capacity, NULL FROM clinics__copy')
    @con.query('DROP TABLE clinics__copy')
    @con.query('COMMIT')
  end
end
