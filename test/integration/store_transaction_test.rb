# ABOUTME: Tests Store.transaction: rollback, connection pinning, and conflict classification.
# ABOUTME: The first multi-statement write in this codebase, so none of this was exercised before.

# frozen_string_literal: true

require_relative '../test_helper'

# Every other method in Store is a single statement, which is why none of them
# needed a transaction: DuckDB gives statement atomicity for free. Moving an org
# unit is not one statement, so this is new machinery and the failure modes are
# new with it.
#
# Two of them are easy to get wrong and invisible until production. A block that
# reaches for a second pooled connection silently escapes the transaction it
# thinks it is in. And a write-write conflict arrives as a bare DuckDB::Error at
# the conflicting statement rather than at COMMIT, so without classification it
# reaches a client as a 500 for something that is merely a lost race.
class StoreTransactionTest < StorageTest
  def setup
    super
    Store.with { |con| con.query('DELETE FROM org_placements') }
  end

  def placement_count
    Store.with { |con| con.query('SELECT count(*) FROM org_placements').to_a.first.first }
  end

  def insert(con, id)
    con.query(<<~SQL, id, Time.now.utc)
      INSERT INTO org_placements (id, subject_kind, subject_id, parent_id, effective_from,
                                  effective_to, recorded_at, recorded_by, superseded_at,
                                  superseded_by, note)
      VALUES (?, 'org_unit', 'subject', NULL, DATE '2026-01-01', NULL, ?, NULL, NULL, NULL, NULL)
    SQL
  end

  # ---------------------------------------------------------------------------

  def test_a_committed_block_persists_every_statement
    Store.transaction do |con|
      insert(con, 'a')
      insert(con, 'b')
    end

    assert_equal 2, placement_count
  end

  def test_the_block_result_is_returned
    assert_equal :done, Store.transaction { |_con| :done }
  end

  # The whole reason a move needs this: a half-applied move leaves the cache
  # describing a tree that never existed.
  def test_a_raise_rolls_back_every_statement_not_just_the_failing_one
    assert_raises(RuntimeError) do
      Store.transaction do |con|
        insert(con, 'a')
        insert(con, 'b')
        raise 'something went wrong after two good writes'
      end
    end

    assert_equal 0, placement_count, 'the two successful inserts must not survive the raise'
  end

  def test_a_constraint_violation_rolls_back_the_earlier_statements
    assert_raises(DuckDB::Error) do
      Store.transaction do |con|
        insert(con, 'a')
        # effective_to before effective_from: refused by a CHECK.
        con.query(<<~SQL, Time.now.utc)
          INSERT INTO org_placements (id, subject_kind, subject_id, parent_id, effective_from,
                                      effective_to, recorded_at, recorded_by, superseded_at,
                                      superseded_by, note)
          VALUES ('bad', 'org_unit', 's', NULL, DATE '2026-06-01', DATE '2026-01-01', ?, NULL, NULL, NULL, NULL)
        SQL
      end
    end

    assert_equal 0, placement_count
  end

  def test_the_connection_is_usable_again_after_a_rollback
    assert_raises(RuntimeError) { Store.transaction { |con| insert(con, 'a') && raise('nope') } }

    Store.transaction { |con| insert(con, 'b') }
    assert_equal 1, placement_count, 'a rolled-back transaction must not poison the pooled connection'
  end

  # The reassuring half of the design, and not what I expected.
  #
  # ConnectionPool#with is reentrant per thread, so a nested Store.with inside a
  # transaction hands back the SAME connection and its writes are part of the
  # transaction. That means calling an ordinary Store or Org helper from inside
  # a transaction block is safe rather than an invisible escape hatch.
  #
  # Worth pinning: if connection_pool ever stopped being reentrant, every helper
  # called from inside a transaction would silently start writing outside it,
  # and nothing else in the suite would notice.
  def test_a_nested_checkout_stays_inside_the_transaction
    assert_raises(RuntimeError) do
      Store.transaction do |con|
        insert(con, 'inside')
        Store.with { |other| insert(other, 'nested') }
        raise 'roll it back'
      end
    end

    assert_equal 0, placement_count, 'a nested checkout rolls back with the transaction that contains it'
  end

  def test_the_pool_hands_the_same_connection_to_a_nested_checkout
    Store.with do |outer|
      Store.with { |inner| assert_same outer, inner }
    end
  end

  # ---------------------------------------------------------------------------
  # Conflict classification
  # ---------------------------------------------------------------------------

  def test_a_write_write_conflict_is_raised_as_a_named_error
    Store.transaction { |con| insert(con, 'contested') }

    # Two transactions on two pooled connections, both updating the same row.
    # DuckDB raises at the second UPDATE rather than at its COMMIT.
    outer = Store.pool.checkout
    begin
      outer.query('BEGIN TRANSACTION')
      outer.query("UPDATE org_placements SET note = 'first' WHERE id = 'contested'")

      error = assert_raises(Store::Conflict) do
        Store.transaction do |con|
          con.query("UPDATE org_placements SET note = 'second' WHERE id = 'contested'")
        end
      end
      assert_match(/retry/, error.message)

      outer.query('ROLLBACK')
    ensure
      Store.pool.checkin
    end
  end

  # ---------------------------------------------------------------------------
  # Leaving the block by a route that is not an exception
  # ---------------------------------------------------------------------------
  #
  # These are the reason the unwind is `ensure` and not `rescue StandardError`.
  # Each one skips the COMMIT, and under a rescue-based unwind each one also
  # skips the ROLLBACK -- so the connection returns to the pool mid-transaction
  # and poisons whichever unrelated request checks it out next. The assertion is
  # always the same: after the exit, a fresh statement on that connection works.
  #
  # `pool.size` iterations because the poisoned connection is one of several and
  # the next checkout need not be it.
  # A table of its own, so the probe writes nothing a real constraint has an
  # opinion about and a failure can only mean the transaction misbehaved.
  def with_probe_table
    Store.with { |con| con.query('CREATE OR REPLACE TABLE tx_probe (mark VARCHAR)') }
    yield
  ensure
    Store.with { |con| con.query('DROP TABLE IF EXISTS tx_probe') }
  end

  def probe_marks
    Store.with { |con| con.query('SELECT mark FROM tx_probe').to_a.flatten }
  end

  def assert_pool_is_usable
    Store.pool.size.times do
      assert_equal 1, Store.with { |con| con.query('SELECT 1').to_a.first.first }
    end
  end

  # The one that actually happened: `return current if ...` as an early exit in
  # a transaction block, which returns from the enclosing method and takes the
  # COMMIT with it.
  def returns_from_inside_a_transaction
    Store.transaction do |con|
      con.query("INSERT INTO tx_probe VALUES ('returned')")
      return :left_early
    end
  end

  def test_a_return_from_the_block_does_not_strand_the_transaction
    with_probe_table do
      assert_equal :left_early, returns_from_inside_a_transaction

      assert_pool_is_usable
      assert_empty probe_marks, 'an abandoned transaction must not have committed'
    end
  end

  # Roda halts by throwing, so every problem! inside a transaction block takes
  # this path. That is not hypothetical: the move route calls problem! between
  # writes.
  def test_a_throw_from_the_block_does_not_strand_the_transaction
    with_probe_table do
      caught = catch(:halt) do
        Store.transaction do |con|
          con.query("INSERT INTO tx_probe VALUES ('thrown')")
          throw :halt, :halted
        end
      end

      assert_equal :halted, caught
      assert_pool_is_usable
      assert_empty probe_marks
    end
  end

  # Interrupt and NoMemoryError are not StandardErrors. A request timeout built
  # on Thread#raise would arrive this way.
  def test_a_non_standard_error_does_not_strand_the_transaction
    with_probe_table do
      assert_raises(NotImplementedError) do
        Store.transaction do |con|
          con.query("INSERT INTO tx_probe VALUES ('raised')")
          raise NotImplementedError, 'not a StandardError'
        end
      end

      assert_pool_is_usable
      assert_empty probe_marks
    end
  end

  # The ordinary case, kept beside the exotic ones so a regression that fixes
  # the unwind by never committing is caught.
  def test_the_block_result_is_returned_and_committed
    with_probe_table do
      result = Store.transaction do |con|
        con.query("INSERT INTO tx_probe VALUES ('kept')")
        :committed
      end

      assert_equal :committed, result
      assert_equal ['kept'], probe_marks
    end
  end

  # A conflict is not a StaleWrite. One is a lost race nobody predicted and
  # retrying is reasonable; the other is an optimistic-concurrency check doing
  # exactly its job, and retrying without re-reading would be wrong.
  def test_a_conflict_is_a_distinct_class_from_a_stale_write
    refute_operator Store::Conflict, :<=, Store::StaleWrite
    refute_operator Store::StaleWrite, :<=, Store::Conflict
  end

  def test_the_classifier_recognises_duckdbs_wording
    assert Store.conflict?(DuckDB::Error.new('TransactionContext Error: Conflict on update!'))
    refute Store.conflict?(DuckDB::Error.new('Constraint Error: CHECK constraint failed'))
  end
end
