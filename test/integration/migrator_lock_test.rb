# ABOUTME: Integration tests for the migration advisory lock, against a real DuckDB file.
# ABOUTME: The subject is who deletes the lock row, not who manages to insert it.

# frozen_string_literal: true

require 'minitest/autorun'
require 'fileutils'
require 'tmpdir'
require 'duckdb'

require File.expand_path('../../migrator.rb', __dir__)

# SEC-11. A local DuckDB file is single-writer, so this lock has never mattered
# against one; it exists for MotherDuck, where several processes hold write
# connections to the same database and two deploys can land together.
#
# Two connections to one file reproduce the part under test faithfully, because
# the lock is a row and the question is which connection deletes it. Nothing
# here goes near a migration file: the lock is the subject.
class MigratorLockTest < Minitest::Test
  def setup
    super
    @tmp = Dir.mktmpdir('crescendo-migrator-lock')
    @database = DuckDB::Database.open(File.join(@tmp, 'lock.duckdb'))
    @winner = @database.connect
    @loser = @database.connect
    Migrator.bootstrap(@winner)
  end

  def teardown
    @winner.close
    @loser.close
    FileUtils.rm_rf(@tmp)
    super
  end

  def holders
    @winner.query('SELECT locked_by FROM schema_migrations_lock WHERE id = ?', Migrator::LOCK_ID)
           .to_a.flatten
  end

  def test_the_lock_is_held_inside_the_block_and_released_after_it
    Migrator.with_lock(@winner) do
      assert_equal 1, holders.length
    end

    assert_empty holders
  end

  # The bug. The `ensure` sat outside the acquire, so a process whose acquire
  # had just raised still ran the DELETE on its way out -- the loser of the
  # race removing the winner's row, and every later contender then acquiring
  # freely. It is exactly the concurrent-deploy case the lock exists for.
  def test_a_contender_that_loses_the_race_leaves_the_winners_lock_intact
    Migrator.with_lock(@winner) do
      owner = holders.first

      assert_raises(Migrator::Error) do
        Migrator.with_lock(@loser) { flunk 'the loser must never enter the guarded section' }
      end

      assert_equal [owner], holders, 'the losing process deleted a lock it never acquired'
    end
  end

  # The consequence of the bug, stated as a contract rather than as a row
  # count: after a contender has come and gone, the section is still guarded.
  def test_the_lock_still_excludes_a_second_contender_after_the_first_bailed
    Migrator.with_lock(@winner) do
      assert_raises(Migrator::Error) { Migrator.with_lock(@loser) { nil } }
      assert_raises(Migrator::Error) { Migrator.with_lock(@loser) { nil } }
    end

    assert_empty holders
  end

  # The fix must not make a failed migration a wedged one: a run that raises
  # inside the guarded section still holds the lock and still has to drop it.
  def test_the_lock_is_released_when_the_guarded_block_raises
    assert_raises(RuntimeError) { Migrator.with_lock(@winner) { raise 'migration failed' } }

    assert_empty holders
  end

  # A run that outlives MIGRATE_LOCK_TTL has its lock broken and taken by the
  # next one. When the slow run eventually finishes it must not delete a row
  # that now belongs to somebody else, so the release names the owner as well
  # as the id.
  def test_a_release_does_not_delete_a_lock_that_was_taken_over
    Migrator.with_lock(@winner) do
      @loser.query('DELETE FROM schema_migrations_lock WHERE id = ?', Migrator::LOCK_ID)
      @loser.query('INSERT INTO schema_migrations_lock VALUES (?, ?, ?)',
                   Migrator::LOCK_ID, 'someone-else:99', Time.now.utc)
    end

    assert_equal ['someone-else:99'], holders
  end
end
