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
    opened_on closed_on created_at updated_at version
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
  def list_clinics(after: nil, limit: 25, status: nil)
    sql = +"SELECT #{CLINIC_SELECT} FROM clinics"
    args = []
    conditions = []

    if after
      conditions << 'id > ?'
      args << after
    end
    if status
      conditions << 'status = ?'
      args << status
    end
    sql << " WHERE #{conditions.join(' AND ')}" unless conditions.empty?

    sql << ' ORDER BY id LIMIT ?'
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
    assignable = CLINIC_COLUMNS - %i[id created_at version]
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

  def delete_clinic(id, expected_version)
    returned = with do |con|
      con.query('DELETE FROM clinics WHERE id = ? AND version = ? RETURNING id', id, expected_version).to_a
    end
    raise StaleWrite if returned.empty?

    true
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
