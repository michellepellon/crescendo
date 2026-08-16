#!/usr/bin/env ruby
# frozen_string_literal: true

# =============================================================================
# migrate.rb — idempotent SQL migrations for DuckDB / MotherDuck
#
#   ruby migrate.rb status                 show applied, skipped and pending
#   ruby migrate.rb up [--to VERSION]      apply pending migrations
#   ruby migrate.rb up --dry-run           print what would run, change nothing
#   ruby migrate.rb down                   roll back the most recent migration
#   ruby migrate.rb new add_service_lines  scaffold a timestamped file
#   ruby migrate.rb unlock                 clear a lock left by a crashed run
#
# Environment:
#   DUCKDB_PATH        file path, ':memory:', or an md: connection string
#   MIGRATE_DIR        defaults to ./db/migrate
#   MIGRATE_LOCK_TTL   seconds before a held lock is considered abandoned (900)
#
# -----------------------------------------------------------------------------
# SAFE TO RUN ON EVERY DEPLOY
#
# Three independent layers, so no single failure makes a re-run destructive:
#
#   1. The ledger. schema_migrations records what has run. A second invocation
#      finds nothing pending and exits clean. This is the normal path.
#
#   2. The guard. An optional `-- migrate:guard` query that asks the live schema
#      whether this change is already in place. If it answers false, the
#      migration is skipped and recorded as skipped. This is what saves you
#      when the ledger and the database disagree — a restored snapshot, a
#      hand-applied hotfix, a database that was rebuilt from a dump.
#
#   3. The statements themselves. IF NOT EXISTS, IF EXISTS, ON CONFLICT and a
#      DROP of any scratch table left behind by an aborted attempt, so that
#      running a migration body by hand is non-destructive too.
#
# And one layer that catches the change being *wrong* rather than repeated:
#
#   4. The verify. An optional `-- migrate:verify` block of assertions that run
#      inside the same transaction as the change. Any assertion returning false
#      rolls the whole migration back. This is where a rebuild proves it did
#      not silently drop rows or constraints — the single most likely way a
#      DuckDB table rebuild goes wrong.
#
# -----------------------------------------------------------------------------
# WHAT DUCKDB CANNOT DO, AND WHAT THAT IMPLIES
#
#   1. ADD CONSTRAINT / DROP CONSTRAINT are not implemented. Every constraint
#      must be declared inside CREATE TABLE, so adding, changing or removing
#      one means rebuilding the table.
#
#   2. ALTER TABLE fails on any column with a dependency. An index — including
#      the implicit ART index behind a PRIMARY KEY, UNIQUE, or FOREIGN KEY —
#      blocks DROP COLUMN and type changes on that column.
#
#   3. ADD COLUMN cannot carry a constraint, so a new NOT NULL column is a
#      rebuild too.
#
#   4. ALTER COLUMN ... TYPE fails if an incompatible value has *ever* been in
#      the column, even if it was deleted. Row-group statistics remember.
#
#   5. Foreign keys do not cascade. ON DELETE CASCADE parses but is ignored on
#      an ordinary FK and the delete then fails as if it were RESTRICT; on a
#      SELF-referencing FK it is a hard parser error. A referenced table cannot
#      be dropped while a referencing table exists — which means rebuilding a
#      *parent* table is a three-step dance: rebuild the child without its FK,
#      rebuild the parent, rebuild the child with the FK.
#
#      Measured, so the advice is not stricter than the truth: a plain nullable
#      ADD COLUMN on a referenced table DOES work. It is NOT NULL adds, drops,
#      renames and type changes that need the dance. Design lookup tables with
#      every column they will ever need anyway, because a column you cannot add
#      without three rebuilds is one you will not add.
#
#      A self-referencing FK is a special case worth avoiding outright. It makes
#      an interior node un-re-parentable: UPDATE t SET parent_id = ... is
#      refused whenever the row has children, INCLUDING a no-op that writes back
#      the value already there. A multi-level tree also cannot be loaded in one
#      INSERT, even parent-first. For a hierarchy, keep parent_id as a plain
#      column and enforce the reference in the application with an integrity
#      view as the compensating control.
#
#   6. ALTER TABLE ... RENAME TO leaves a stale foreign-key dependency behind.
#      DuckDB records a parent's dependents under the child's *creation* name
#      and never updates it, so renaming a rebuilt table into place leaves the
#      parent believing a table that no longer exists still references it. The
#      record is written to disk and survives a reconnect, and nothing goes
#      wrong until somebody tries to drop or restructure the parent -- typically
#      a migration or two later, looking entirely unrelated.
#
#      Since the rebuild is the normal migration here, the obvious pattern would
#      poison a little more of the schema every time it ran. So: NEVER RENAME.
#      A table is always created under the name it keeps.
#
# -----------------------------------------------------------------------------
# THE REBUILD PATTERN
#
# The upshot of all of the above: the table rebuild is the normal migration in
# DuckDB, not the exception. The scratch table holds the rows while the real one
# is recreated under its own name.
#
#   DROP TABLE IF EXISTS t__copy;             -- clear an aborted prior attempt
#   CREATE TABLE t__copy (...);               -- no constraints; it is a buffer
#   INSERT INTO t__copy SELECT ... FROM t;    -- explicit column list, never *
#   DROP TABLE t;
#   CREATE TABLE t (...);                     -- new shape, all constraints inline
#   INSERT INTO t SELECT ... FROM t__copy;    -- explicit column list, never *
#   DROP TABLE t__copy;
#
# It copies twice, which costs roughly 15ms per 5,000 rows each way. That buys a
# schema where no ghost dependency is ever recorded. Do not be tempted back to
# CREATE-DROP-RENAME by the saving; see item 6, and see
# test/integration/table_rebuild_test.rb, which pins both behaviours.
#
# DDL respects transactional semantics, so the whole rebuild commits or rolls
# back as a unit.
# =============================================================================

require 'duckdb'
require 'digest'
require 'time'
require 'fileutils'

module Migrator
  MIGRATE_DIR = ENV.fetch('MIGRATE_DIR', File.join(__dir__, 'db', 'migrate'))
  DB_PATH     = ENV.fetch('DUCKDB_PATH', File.join(__dir__, 'db', 'app.duckdb'))
  LOCK_TTL    = Integer(ENV.fetch('MIGRATE_LOCK_TTL', 900))
  LOCK_ID     = 1

  SECTION_RE = /^[ \t]*--[ \t]*migrate:(guard|up|verify|down)[ \t]*$/

  Migration = Struct.new(:version, :name, :path, :guard, :up, :verify, :down, :checksum)

  class Error < StandardError; end

  module_function

  # ---------------------------------------------------------------------------
  # Connection and ledger
  # ---------------------------------------------------------------------------
  def connect
    db = DuckDB::Database.open(DB_PATH)
    con = db.connect
    yield con
  ensure
    con&.close
  end

  def bootstrap(con)
    # This table's own shape is never migrated, so keep it boring. If you ever
    # must extend it, do so additively with a rescued ALTER TABLE ADD COLUMN.
    con.query(<<~SQL)
      CREATE TABLE IF NOT EXISTS schema_migrations (
        version     VARCHAR     NOT NULL,
        name        VARCHAR     NOT NULL,
        checksum    VARCHAR     NOT NULL,
        state       VARCHAR     NOT NULL,
        applied_at  TIMESTAMPTZ NOT NULL,
        duration_ms DOUBLE      NOT NULL,
        PRIMARY KEY (version)
      )
    SQL
    con.query(<<~SQL)
      CREATE TABLE IF NOT EXISTS schema_migrations_lock (
        id        INTEGER     NOT NULL,
        locked_by VARCHAR     NOT NULL,
        locked_at TIMESTAMPTZ NOT NULL,
        PRIMARY KEY (id)
      )
    SQL
  end

  # A local DuckDB file is single-writer, so this lock is redundant there. It is
  # not redundant against MotherDuck, where several processes hold write
  # connections to the same database and two deploys can land together.
  #
  # The TTL matters specifically because this runs on every deploy: a crashed
  # run must not wedge every subsequent one until a human intervenes.
  # Release only what this process acquired, on both axes.
  #
  # The acquire sits outside the begin, so a failed acquire skips the ensure
  # entirely. With the ensure wrapped around it instead, the process that LOST
  # the race deleted the winner's row on its way out — every contender freeing
  # the lock it had just been refused, which defeats the lock in exactly the
  # concurrent-deploy case it exists for.
  #
  # The DELETE names the owner as well as the id for the other direction: a run
  # that outlives LOCK_TTL has its lock broken and taken over by the next one,
  # and when it finally finishes the row is somebody else's to remove.
  def with_lock(con)
    owner = "#{hostname}:#{Process.pid}"
    acquire(con, owner)
    begin
      yield
    ensure
      con.query('DELETE FROM schema_migrations_lock WHERE id = ? AND locked_by = ?', LOCK_ID, owner)
    end
  end

  def acquire(con, owner, retried: false)
    con.query('INSERT INTO schema_migrations_lock VALUES (?, ?, ?)', LOCK_ID, owner, Time.now.utc)
  rescue StandardError
    held = con.query('SELECT locked_by, locked_at FROM schema_migrations_lock WHERE id = ?', LOCK_ID).to_a.first
    raise Error, 'lock contention; another migration run is in progress' if held.nil? || retried

    age = Time.now.utc - held.last.utc
    raise Error, "migrations are locked by #{held.first} since #{held.last} (#{age.to_i}s ago); " \
                 'run `migrate.rb unlock` if that process is gone' if age < LOCK_TTL

    warn "breaking abandoned lock held by #{held.first} for #{age.to_i}s (TTL #{LOCK_TTL}s)"
    con.query('DELETE FROM schema_migrations_lock WHERE id = ?', LOCK_ID)
    acquire(con, owner, retried: true)
  end

  def hostname = (ENV['HOSTNAME'] || `hostname`.strip rescue 'unknown')

  # ---------------------------------------------------------------------------
  # Loading migration files
  # ---------------------------------------------------------------------------
  def load_all
    Dir.glob(File.join(MIGRATE_DIR, '*.sql')).sort.map do |path|
      basename = File.basename(path, '.sql')
      version, name = basename.split('_', 2)
      raise Error, "bad migration filename: #{basename} (expected VERSION_name.sql)" unless version && name

      s = parse_sections(File.read(path), path)
      # The checksum covers the up section only, so comments, the guard and the
      # verify stay editable without tripping the drift check.
      Migration.new(version, name, path, s[:guard], s[:up], s[:verify], s[:down],
                    Digest::SHA256.hexdigest(s[:up])[0, 32])
    end
  end

  def parse_sections(body, path)
    parts = body.split(SECTION_RE)
    sections = {}
    parts.drop(1).each_slice(2) { |marker, content| sections[marker.to_sym] = content.to_s.strip }
    raise Error, "#{File.basename(path)} is missing a '-- migrate:up' marker" unless sections[:up]

    sections.transform_values { |v| v.empty? ? nil : v }.tap { |h| h[:up] ||= '' }
  end

  def applied(con)
    con.query('SELECT version, checksum, name, state FROM schema_migrations ORDER BY version').to_a
       .to_h { |v, c, n, s| [v, { checksum: c, name: n, state: s }] }
  end

  # ---------------------------------------------------------------------------
  # Statement splitting
  #
  # ruby-duckdb executes one statement per call, so a multi-statement migration
  # has to be split. Naive String#split(';') corrupts any semicolon inside a
  # string literal, a quoted identifier or a comment — all three occur in real
  # DDL (DEFAULT '[]', regex CHECKs, explanatory prose).
  # ---------------------------------------------------------------------------
  def split_statements(sql)
    return [] if sql.nil?

    statements = []
    current = +''
    i = 0
    len = sql.length

    while i < len
      ch = sql[i]

      # Single-quoted string, with '' as the escape.
      if ch == "'"
        current << ch
        i += 1
        while i < len
          current << sql[i]
          if sql[i] == "'"
            if sql[i + 1] == "'"
              current << sql[i + 1]
              i += 2
              next
            end
            i += 1
            break
          end
          i += 1
        end
        next
      end

      # Double-quoted identifier.
      if ch == '"'
        current << ch
        i += 1
        while i < len
          current << sql[i]
          closed = sql[i] == '"'
          i += 1
          break if closed
        end
        next
      end

      # Line comment.
      if ch == '-' && sql[i + 1] == '-'
        stop = sql.index("\n", i) || len
        current << sql[i...stop]
        i = stop
        next
      end

      # Block comment.
      if ch == '/' && sql[i + 1] == '*'
        stop = sql.index('*/', i)
        stop = stop ? stop + 2 : len
        current << sql[i...stop]
        i = stop
        next
      end

      # Dollar-quoted string.
      if ch == '$' && (m = sql[i..].match(/\A\$([A-Za-z_][A-Za-z0-9_]*)?\$/))
        tag = m[0]
        close = sql.index(tag, i + tag.length)
        stop = close ? close + tag.length : len
        current << sql[i...stop]
        i = stop
        next
      end

      if ch == ';'
        statements << current.strip unless current.strip.empty?
        current = +''
        i += 1
        next
      end

      current << ch
      i += 1
    end

    statements << current.strip unless current.strip.empty?

    # A trailing comment block after the final semicolon splits off as its own
    # fragment with no SQL in it. Sending that to DuckDB is a parser error.
    statements.select { |s| executable?(s) }
  end

  def executable?(statement)
    !statement.gsub(%r{/\*.*?\*/}m, ' ').gsub(/--[^\n]*/, ' ').strip.empty?
  end

  # ---------------------------------------------------------------------------
  # Guard and verify
  # ---------------------------------------------------------------------------

  # A guard is a single query returning one truthy/falsy value. True means
  # "this change is not yet present, go ahead"; false means "already there".
  def guard_says_run?(con, migration)
    return true unless migration.guard

    statements = split_statements(migration.guard)
    return true if statements.empty?

    raise Error, "#{migration.version}_#{migration.name}: guard must be a single query" if statements.length > 1

    truthy?(con.query(statements.first).to_a.first&.first)
  end

  # Assertions run inside the migration's transaction. Any falsy result rolls
  # the whole thing back, so a rebuild that lost rows or constraints never
  # commits.
  def run_verifications(con, migration)
    split_statements(migration.verify).each do |assertion|
      result = con.query(assertion).to_a.first&.first
      next if truthy?(result)

      first_line = assertion.lines.find { |l| executable?(l) }.to_s.strip
      raise Error, "verification failed (returned #{result.inspect}): #{first_line}"
    end
  end

  def truthy?(value)
    case value
    when nil            then false
    when true, false    then value
    when Numeric        then !value.zero?
    when String         then !%w[false f 0 ''].include?(value.downcase)
    else true
    end
  end

  # ---------------------------------------------------------------------------
  # Commands
  # ---------------------------------------------------------------------------
  def status
    connect do |con|
      bootstrap(con)
      done = applied(con)
      all  = load_all

      puts "database:  #{DB_PATH}"
      puts "directory: #{MIGRATE_DIR}"
      puts

      all.each do |m|
        rec = done[m.version]
        state =
          if rec.nil?                          then 'pending'
          elsif rec[:checksum] != m.checksum   then 'DRIFTED'
          else rec[:state]
          end
        suffix = state == 'DRIFTED' ? '  <- file changed after it was applied' : ''
        puts format('  %-8s %-16s %s%s', state, m.version, m.name, suffix)
      end

      (done.keys - all.map(&:version)).each do |v|
        puts format('  %-8s %-16s %s  <- recorded but no file', 'ORPHAN', v, done[v][:name])
      end

      puts
      puts "#{all.count { |m| done.key?(m.version) }} recorded, " \
           "#{all.count { |m| !done.key?(m.version) }} pending"
    end
  end

  def up(to: nil, dry_run: false)
    connect do |con|
      bootstrap(con)
      done = applied(con)
      all  = load_all

      # Drift is a hard stop, not a warning. A migration whose file no longer
      # matches what ran means environments have silently diverged, and every
      # later migration rests on an assumption that may not hold.
      all.each do |m|
        rec = done[m.version]
        next unless rec && rec[:checksum] != m.checksum

        raise Error, "#{m.version}_#{m.name} was applied with a different body " \
                     '(fix the file or write a new migration; never edit an applied one)'
      end

      pending = all.reject { |m| done.key?(m.version) }
      pending = pending.select { |m| m.version <= to } if to

      # Out-of-order arrivals happen whenever two branches merge. Refuse rather
      # than guess: applying 004 then 003 produces a schema no one has tested.
      if (stale = pending.find { |m| done.keys.any? { |v| v > m.version } })
        raise Error, "#{stale.version}_#{stale.name} is older than an already-applied migration; " \
                     'renumber it above the latest applied version and re-run'
      end

      if pending.empty?
        puts 'nothing to apply'
        return
      end

      with_lock(con) do
        pending.each { |m| apply_one(con, m, dry_run) }
      end
    end
  end

  def apply_one(con, m, dry_run)
    statements = split_statements(m.up)

    if dry_run
      runnable = guard_says_run?(con, m)
      puts "-- #{m.version}_#{m.name}: #{runnable ? "would apply #{statements.length} statements" : 'would SKIP (guard)'}"
      statements.each { |s| puts "#{s};" } if runnable
      return
    end

    unless guard_says_run?(con, m)
      # Recorded, not run. The ledger stays the source of truth for ordering
      # while remaining honest about what actually executed.
      con.query('INSERT INTO schema_migrations VALUES (?, ?, ?, ?, ?, ?)',
                m.version, m.name, m.checksum, 'skipped', Time.now.utc, 0.0)
      puts "skipping #{m.version}_#{m.name} (guard: already in the desired state)"
      return
    end

    print "applying #{m.version}_#{m.name} ... "
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    con.query('BEGIN TRANSACTION')
    begin
      statements.each { |s| con.query(s) }
      run_verifications(con, m)
      duration = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000
      con.query('INSERT INTO schema_migrations VALUES (?, ?, ?, ?, ?, ?)',
                m.version, m.name, m.checksum, 'applied', Time.now.utc, duration)
      con.query('COMMIT')
      puts format('ok (%.1fms)', duration)
    rescue StandardError => e
      con.query('ROLLBACK')
      puts 'FAILED'
      raise Error, "#{m.version}_#{m.name}: #{e.message}"
    end
  end

  def down
    connect do |con|
      bootstrap(con)
      done = applied(con)
      raise Error, 'nothing to roll back' if done.empty?

      version = done.keys.max
      m = load_all.find { |x| x.version == version }
      raise Error, "no file found for applied migration #{version}" unless m
      raise Error, "#{m.version}_#{m.name} has no -- migrate:down section" unless m.down

      with_lock(con) do
        print "rolling back #{m.version}_#{m.name} ... "
        con.query('BEGIN TRANSACTION')
        begin
          split_statements(m.down).each { |s| con.query(s) }
          con.query('DELETE FROM schema_migrations WHERE version = ?', m.version)
          con.query('COMMIT')
          puts 'ok'
        rescue StandardError => e
          con.query('ROLLBACK')
          puts 'FAILED'
          raise Error, e.message
        end
      end
    end
  end

  def new(name)
    slug = name.strip.downcase.gsub(/[^a-z0-9]+/, '_').gsub(/\A_|_\z/, '')
    raise Error, 'a name is required' if slug.empty?

    FileUtils.mkdir_p(MIGRATE_DIR)
    path = File.join(MIGRATE_DIR, "#{Time.now.utc.strftime('%Y%m%d%H%M%S')}_#{slug}.sql")
    File.write(path, <<~SQL)
      -- migrate:guard
      -- One query returning true when this migration still needs to run.
      -- Omit the section entirely if every statement below is already
      -- idempotent (IF NOT EXISTS / ON CONFLICT).
      --
      -- SELECT count(*) = 0
      -- FROM duckdb_columns()
      -- WHERE table_name = 'clinics' AND column_name = 'new_column';

      -- migrate:up


      -- migrate:verify
      -- Assertions run inside the same transaction. Any false result rolls the
      -- migration back. Prove the change did what you intended, especially for
      -- rebuilds: row counts preserved, constraints not silently dropped.

      -- migrate:down

      -- Optional. Forward-only is a defensible policy for an analytical store:
      -- a down migration that drops a column cannot restore the data in it.
    SQL
    puts path
  end

  def unlock
    connect do |con|
      bootstrap(con)
      held = con.query('SELECT locked_by, locked_at FROM schema_migrations_lock WHERE id = ?', LOCK_ID).to_a.first
      if held
        con.query('DELETE FROM schema_migrations_lock WHERE id = ?', LOCK_ID)
        puts "released lock held by #{held.first} since #{held.last}"
      else
        puts 'not locked'
      end
    end
  end
end

# -----------------------------------------------------------------------------
if $PROGRAM_NAME == __FILE__
  args = ARGV.dup
  command = args.shift

  begin
    case command
    when 'status', nil then Migrator.status
    when 'up'
      to = args.include?('--to') ? args[args.index('--to') + 1] : nil
      Migrator.up(to: to, dry_run: args.include?('--dry-run'))
    when 'down'   then Migrator.down
    when 'new'    then Migrator.new(args.join(' '))
    when 'unlock' then Migrator.unlock
    else
      warn "unknown command: #{command}"
      warn 'usage: migrate.rb [status|up|down|new NAME|unlock]'
      exit 1
    end
  rescue Migrator::Error => e
    warn "error: #{e.message}"
    exit 1
  end
end
