# ABOUTME: DuckDB access for clinics and clinic statuses, over a connection pool.
# ABOUTME: Returns plain hashes; every write is a single statement so it is atomic.

# frozen_string_literal: true

require 'connection_pool'
require 'duckdb'

# One DuckDB database, N connections, one checked out per request.
#
# Every method here is a single SQL statement. That is deliberate: DuckDB gives
# a statement atomicity for free, so the optimistic-concurrency writes below
# need no explicit transaction and cannot interleave a check with its write.
module Store
  # The column list is written once and reused, so a column added to the table
  # in a later migration cannot be silently missing from one query and present
  # in another.
  CLINIC_COLUMNS = %i[
    id name status npi cost_center capacity time_zone
    addr_line1 addr_line2 addr_locality addr_region addr_postal_code addr_country
    latitude longitude phone fax email hours
    opened_on closed_on org_unit_id created_at updated_at version
  ].freeze

  STATUS_COLUMNS = %i[
    code label description display_order
    is_operational counts_toward_capacity
    requires_open_date requires_close_date retired_at
  ].freeze

  CLINIC_SELECT = CLINIC_COLUMNS.join(', ')
  STATUS_SELECT = STATUS_COLUMNS.join(', ')

  # Raised when a write loses an optimistic-concurrency race. The caller cannot
  # tell 'no such row' from 'wrong version' by the write alone -- both return
  # zero rows -- so it re-reads to decide between 404 and 412.
  class StaleWrite < StandardError; end

  # Two writers touched the same rows inside overlapping transactions. Distinct
  # from StaleWrite, which is one writer losing an optimistic-concurrency check:
  # this one nobody predicted and retrying is reasonable.
  class Conflict < StandardError; end

  module_function

  # Opened lazily so that requiring this file does not demand a database. Tests
  # point DUCKDB_PATH at a scratch file and get a private database per run.
  def database
    @database ||= DuckDB::Database.open(ENV.fetch('DUCKDB_PATH'))
  end

  def pool
    @pool ||= ConnectionPool.new(size: Integer(ENV.fetch('DB_POOL', 5)), timeout: 5) { database.connect }
  end

  def with(&blk) = pool.with(&blk)

  # Runs a block inside one transaction, on ONE pooled connection.
  #
  # Every other method here is a single statement, which is why none of them
  # need this: DuckDB gives a statement atomicity for free. Moving a unit is not
  # a single statement -- it closes a placement, opens another, and rewrites a
  # subtree of paths -- so it needs a real transaction, and it needs all of that
  # on the same connection.
  #
  # The connection is yielded so a caller can be explicit about what runs where.
  # It is not load-bearing for correctness: ConnectionPool#with is reentrant per
  # thread, so a nested `Store.with` inside this block hands back the SAME
  # connection and therefore stays inside the transaction. Verified, because the
  # opposite would be an easy and invisible way to write outside a transaction
  # you believed you were in. Prefer the yielded connection anyway -- it says at
  # the call site which statements are meant to be atomic together.
  #
  # Do NOT nest transactions. DuckDB has no nested transactions, and a nested
  # BEGIN would silently join the outer one and then commit it early.
  # The unwind is `ensure`, not `rescue StandardError`, and that is the whole
  # point. A block can leave by other routes: `return` from the enclosing
  # method, Roda's `halt` (a throw), or an Exception that is not a StandardError.
  # None of those are rescued, so under the obvious spelling the COMMIT is
  # skipped, no ROLLBACK runs, and the connection goes back to the pool with an
  # open transaction. The next checkout then fails every statement with
  # "Current transaction is aborted" -- on a completely unrelated request. That
  # is a poisoned pool from one stray keyword, and `ensure` is the only
  # construct that covers all of the ways out.
  def transaction
    with do |con|
      con.query('BEGIN TRANSACTION')
      committed = false
      begin
        result = yield con
        con.query('COMMIT')
        committed = true
        result
      ensure
        rollback_quietly(con) unless committed
      end
    end
  rescue DuckDB::Error => e
    raise Conflict, 'another write touched the same rows; retry the operation' if conflict?(e)

    raise
  end

  # DuckDB reports a write-write conflict as a bare DuckDB::Error, and it raises
  # at the conflicting statement rather than at COMMIT. Without this it reaches
  # a client as a 500, which is the wrong answer: nothing is broken, the caller
  # simply lost a race and retrying is reasonable.
  def conflict?(error) = error.message.include?('TransactionContext Error')

  # The failure that brought us here may already have aborted the transaction,
  # in which case ROLLBACK is redundant and DuckDB may object to it. Swallowing
  # that is right: raising from an `ensure` replaces the real exception with a
  # cleanup detail, and the connection is being released either way.
  def rollback_quietly(con)
    con.query('ROLLBACK')
  rescue DuckDB::Error
    nil
  end

  # Drops the memoized handles so a test can repoint DUCKDB_PATH mid-process.
  # Not used by the running server, where the path is fixed at boot.
  def reset!
    @pool&.shutdown(&:close)
    @pool = nil
    @database = nil
  end

  def healthy?
    with { |con| con.query('SELECT 1').to_a.first&.first == 1 }
  rescue StandardError
    false
  end

  # ---------------------------------------------------------------------------
  # Reference data
  # ---------------------------------------------------------------------------

  # Retired statuses stay readable -- a clinic created years ago still points at
  # one, and a client rendering that clinic needs the label.
  def list_clinic_statuses(include_retired: false)
    sql = +"SELECT #{STATUS_SELECT} FROM clinic_statuses"
    sql << ' WHERE retired_at IS NULL' unless include_retired
    sql << ' ORDER BY display_order'
    with { |con| rows(con.query(sql), STATUS_COLUMNS) }
  end

  def find_clinic_status(code)
    with do |con|
      rows(con.query("SELECT #{STATUS_SELECT} FROM clinic_statuses WHERE code = ?", code), STATUS_COLUMNS).first
    end
  end

  # ---------------------------------------------------------------------------
  # Clinics
  # ---------------------------------------------------------------------------

  # Keyset pagination. UUIDv7 sorts lexicographically by creation time, so the
  # primary key alone is a valid, stable cursor -- no OFFSET, no drift when rows
  # are inserted mid-scan. Fetch limit+1 to detect a further page without a
  # second COUNT query.
  #
  # Returns [rows, more?]. `more?` is what the caller turns into a next Link.
  # `org_path` filters to a subtree by prefix. It composes with the cursor
  # because it constrains a different column, and filtering never reorders, so
  # the ordering on id stays total and limit+1 still detects a further page.
  #
  # Built here unscoped and proven by its own tests, because scoped
  # authorization reuses this exact predicate rather than inventing a second one.
  def list_clinics(after: nil, limit: 25, status: nil, org_path: nil)
    sql = +"SELECT #{CLINIC_COLUMNS.map { |c| "c.#{c}" }.join(', ')} FROM clinics c"
    sql << ' JOIN org_units u ON c.org_unit_id = u.id' if org_path
    args = []
    conditions = []

    if after
      conditions << 'c.id > ?'
      args << after
    end
    if status
      conditions << 'c.status = ?'
      args << status
    end
    if org_path
      conditions << "u.path LIKE ? || '%'"
      args << org_path
    end
    sql << " WHERE #{conditions.join(' AND ')}" unless conditions.empty?

    sql << ' ORDER BY c.id LIMIT ?'
    args << limit + 1

    found = with { |con| rows(con.query(sql, *args), CLINIC_COLUMNS) }
    [found.first(limit), found.length > limit]
  end

  def find_clinic(id)
    with do |con|
      rows(con.query("SELECT #{CLINIC_SELECT} FROM clinics WHERE id = ?", id), CLINIC_COLUMNS).first
    end
  end

  def clinic_exists?(id)
    with { |con| !con.query('SELECT 1 FROM clinics WHERE id = ?', id).to_a.empty? }
  end

  # `attrs` must already be validated and complete -- this layer does no
  # defaulting, so a missing key becomes an explicit NULL rather than a silent
  # database default that Ruby never sees.
  def insert_clinic(attrs)
    columns = CLINIC_COLUMNS
    placeholders = Array.new(columns.length, '?').join(', ')
    values = columns.map { |c| attrs[c] }

    with do |con|
      con.query("INSERT INTO clinics (#{columns.join(', ')}) VALUES (#{placeholders})", *values)
    end
    attrs
  end

  # The version check and the write are one statement, which is the only reason
  # this is safe without a transaction: two concurrent replaces at version 3
  # cannot both match. RETURNING tells us which one won -- an empty result means
  # this caller lost, or the row is gone.
  def replace_clinic(id, attrs, expected_version)
    # org_unit_id is readable but NOT assignable. It is a cache of the open row
    # in org_placements, and an ordinary PUT that could write it would make this
    # a second writer of that cache -- which is the single most likely way the
    # derived-path design gets quietly broken. Moving a clinic goes through its
    # own route, which writes both stores together.
    assignable = CLINIC_COLUMNS - %i[id created_at version org_unit_id]
    assignments = assignable.map { |c| "#{c} = ?" }.join(', ')
    values = assignable.map { |c| attrs[c] }

    returned = with do |con|
      con.query(
        "UPDATE clinics SET #{assignments}, version = version + 1 " \
        'WHERE id = ? AND version = ? RETURNING version',
        *values, id, expected_version
      ).to_a
    end

    raise StaleWrite if returned.empty?

    returned.first.first
  end

  # A transaction rather than a single statement, unlike its neighbours, because
  # deleting a clinic has to delete its placement history with it.
  #
  # Leaving those rows behind is invisible: both integrity views start FROM the
  # subject table, so a placement whose clinic is gone is absent from the very
  # query that would look for it. They would simply accumulate, and the first
  # symptom would be a clinic created years later reusing nothing and inheriting
  # nothing -- ids are UUIDs, so not even a collision to notice.
  #
  # Order matters: the clinic goes last, so the version check still decides
  # whether anything happens at all and a lost race rolls the placements back
  # with it.
  def delete_clinic(id, expected_version)
    transaction do |con|
      con.query('DELETE FROM org_placements WHERE subject_id = ?', id)
      returned = con.query('DELETE FROM clinics WHERE id = ? AND version = ? RETURNING id',
                           id, expected_version).to_a
      raise StaleWrite if returned.empty?

      true
    end
  end

  def count_clinics
    with { |con| con.query('SELECT count(*) FROM clinics').to_a.first.first }
  end

  # The compensating control from the migration, exposed so /health/ready and
  # any scheduled check read the same view rather than two drifting copies.
  def integrity_violations
    with { |con| con.query('SELECT count(*) FROM v_clinic_integrity').to_a.first.first }
  end

  # ---------------------------------------------------------------------------

  # ruby-duckdb yields positional arrays. Zipping against the column list we
  # asked for keeps callers off numeric indexes, which silently shift the day a
  # column is added.
  def rows(result, columns)
    result.to_a.map { |row| columns.zip(row).to_h }
  end
end
