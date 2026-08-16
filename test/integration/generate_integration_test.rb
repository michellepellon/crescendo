# ABOUTME: Integration tests for bin/generate against a real, freshly migrated DuckDB file.
# ABOUTME: Drives the CLI as a subprocess and inspects the resulting table directly.

# frozen_string_literal: true

require 'minitest/autorun'
require 'English'
require 'fileutils'
require 'json'
require 'tmpdir'
require 'duckdb'

# Nothing here loads bin/generate or lib/store.rb. The point of this file is that
# the shipped command line, run the way a developer runs it, produces a database
# that satisfies every constraint the migration declares -- so it goes through
# the process boundary and reads the result back with a fresh connection.
class GenerateIntegrationTest < Minitest::Test
  APP_ROOT   = File.expand_path('../..', __dir__)
  MIGRATIONS = File.join(APP_ROOT, 'db', 'migrations')

  def setup
    @tmp = Dir.mktmpdir('crescendo-generate-integration')
    @db  = File.join(@tmp, 'integration.duckdb')
  end

  def teardown
    FileUtils.rm_rf(@tmp)
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  # Returns [stdout+stderr, success?]. Combined because the assertions care
  # about what a developer sees, and errors go to stderr by design.
  def cli(*argv, env: {})
    full = { 'DUCKDB_PATH' => @db, 'MIGRATE_DIR' => MIGRATIONS }.merge(env)
    output = IO.popen(full, ['ruby', *argv], chdir: APP_ROOT, err: %i[child out], &:read)
    [output, $CHILD_STATUS.success?]
  end

  def migrate!
    output, ok = cli('migrator.rb', 'up')

    assert ok, "migration failed:\n#{output}"
  end

  # The tree first, then the clinics -- the order docker-entrypoint.sh uses, and
  # the order that matters: clinics are placed into markets as they are inserted,
  # so generating them against an empty tree leaves every one of them unplaced
  # and v_clinic_integrity full. `org` refuses rather than merges when a tree
  # already exists, so calling it before every run is safe.
  def generate(*args, env: {})
    tree, tree_ok = cli('bin/generate', 'org', env: env)

    assert tree_ok, "generate org failed:\n#{tree}"

    output, ok = cli('bin/generate', 'clinics', *args, env: env)

    assert ok, "generate failed:\n#{output}"
    output
  end

  # A connection opened only for the duration of the query, so the next
  # subprocess can take the write lock back.
  def query(sql)
    database = DuckDB::Database.open(@db)
    con = database.connect
    con.query(sql).to_a
  ensure
    con&.close
    database&.close
  end

  def scalar(sql) = query(sql).first.first

  def clinics = query('SELECT * FROM clinics ORDER BY id')

  # ---------------------------------------------------------------------------
  # Tests
  # ---------------------------------------------------------------------------

  def test_generates_the_requested_rows_into_a_freshly_migrated_database
    migrate!
    output = generate('--count', '200', '--seed', '31')

    assert_equal 200, scalar('SELECT count(*) FROM clinics')

    # Every CHECK constraint held, or the INSERT that broke one would have
    # aborted the run and failed the assertion above.
    assert_equal 0, scalar('SELECT count(*) FROM v_clinic_integrity')

    assert_match(/inserted 200 clinics/, output)
    assert_match(/seed 31/, output)
    assert_match(/integrity violations: 0/, output)
  end

  def test_every_status_date_rule_from_the_reference_table_holds
    migrate!
    generate('--count', '400', '--seed', '5')

    # The same rules v_clinic_integrity encodes, asserted the other way round so
    # a broken view cannot make this pass.
    assert_equal 0, scalar(<<~SQL)
      SELECT count(*) FROM clinics c JOIN clinic_statuses s ON s.code = c.status
      WHERE (s.requires_open_date AND c.opened_on IS NULL)
         OR (s.requires_close_date AND c.closed_on IS NULL)
         OR (c.closed_on IS NOT NULL AND c.opened_on IS NOT NULL AND c.closed_on < c.opened_on)
    SQL

    # Every status the reference table offers is represented, so the fixtures
    # exercise each branch of the API.
    assert_equal scalar('SELECT count(*) FROM clinic_statuses'),
                 scalar('SELECT count(DISTINCT status) FROM clinics')
  end

  def test_ids_are_a_usable_pagination_cursor
    migrate!
    generate('--count', '300', '--seed', '9')

    ids = query('SELECT id FROM clinics').flatten

    assert_equal 300, ids.uniq.length
    # Ordering by id must be ordering by creation time, which is what makes
    # `WHERE id > ?` correct without a secondary sort.
    assert_equal query('SELECT id FROM clinics ORDER BY created_at, id').flatten.sort, ids.sort
    assert_equal query('SELECT id FROM clinics ORDER BY id').flatten,
                 query('SELECT id FROM clinics ORDER BY created_at').flatten
  end

  def test_hours_column_holds_parseable_json
    migrate!
    generate('--count', '150', '--seed', '2')

    query('SELECT hours FROM clinics').flatten.each do |raw|
      parsed = JSON.parse(raw)

      assert_kind_of Array, parsed
      parsed.each { |entry| assert_equal %w[closes day opens], entry.keys.sort }
    end

    # DuckDB agrees it is JSON, which is what a later promotion to a real column
    # would rely on.
    assert_equal 0, scalar("SELECT count(*) FROM clinics WHERE NOT json_valid(hours)")
  end

  def test_generating_twice_without_truncate_appends
    migrate!
    generate('--count', '50', '--seed', '1')
    generate('--count', '50', '--seed', '2')

    assert_equal 100, scalar('SELECT count(*) FROM clinics')
    assert_equal 0, scalar('SELECT count(*) FROM v_clinic_integrity')
  end

  def test_truncate_empties_the_table_and_says_so
    migrate!
    generate('--count', '80', '--seed', '1')
    output = generate('--count', '30', '--seed', '1', '--truncate')

    assert_equal 30, scalar('SELECT count(*) FROM clinics')
    assert_match(/deleted 80 rows/, output)
  end

  def test_same_seed_after_a_truncate_reproduces_identical_rows
    migrate!
    generate('--count', '120', '--seed', '4242')
    before = clinics

    generate('--count', '120', '--seed', '4242', '--truncate')

    assert_equal before, clinics
    assert_equal 120, before.length
  end

  def test_a_different_seed_produces_a_different_network
    migrate!
    generate('--count', '120', '--seed', '4242')
    before = clinics

    generate('--count', '120', '--seed', '4243', '--truncate')

    refute_equal before, clinics
    assert_empty before.map(&:first) & clinics.map(&:first)
  end

  def test_dry_run_writes_nothing
    migrate!
    generate('--count', '40', '--seed', '1')
    before = clinics

    output = generate('--count', '999', '--seed', '77', '--dry-run')

    assert_equal before, clinics
    assert_match(/dry run: would insert 999 clinics/, output)
    assert_match(/nothing was written/, output)
  end

  def test_dry_run_with_truncate_deletes_nothing
    migrate!
    generate('--count', '40', '--seed', '1')

    generate('--count', '10', '--seed', '1', '--truncate', '--dry-run')

    assert_equal 40, scalar('SELECT count(*) FROM clinics')
  end

  def test_truncate_refuses_in_production_and_leaves_the_rows_alone
    migrate!
    generate('--count', '25', '--seed', '1')

    output, ok = cli('bin/generate', 'clinics', '--truncate', env: { 'RACK_ENV' => 'production' })

    refute ok, 'expected a non-zero exit'
    assert_match(/refuses to run with RACK_ENV=production/, output)
    assert_equal 25, scalar('SELECT count(*) FROM clinics')
  end

  def test_truncate_refuses_in_an_unrecognised_environment
    migrate!
    generate('--count', '25', '--seed', '1')

    output, ok = cli('bin/generate', 'clinics', '--truncate', env: { 'RACK_ENV' => 'staging' })

    refute ok
    assert_match(/RACK_ENV=staging/, output)
    assert_equal 25, scalar('SELECT count(*) FROM clinics')
  end

  def test_status_reports_counts_and_the_integrity_check
    migrate!
    generate('--count', '90', '--seed', '11')

    output, ok = cli('bin/generate', 'status')

    assert ok, output
    assert_match(/integrity violations: 0/, output)
    assert_match(/total\s+90/, output)

    # Every status in the reference table gets a line, including any with no
    # clinics, so a zero is visible rather than absent.
    query('SELECT code FROM clinic_statuses').flatten.each { |code| assert_match(/#{code}/, output) }
  end

  def test_refuses_clearly_when_the_schema_is_missing
    output, ok = cli('bin/generate', 'clinics', '--count', '5')

    refute ok, 'expected a non-zero exit against an unmigrated database'
    assert_match(/no clinics table/, output)
    assert_match(/migrator\.rb up/, output)
  end

  def test_status_also_refuses_when_the_schema_is_missing
    output, ok = cli('bin/generate', 'status')

    refute ok
    assert_match(/migrator\.rb up/, output)
  end

  def test_help_documents_the_commands_and_exits_clean
    output, ok = cli('bin/generate', '--help')

    assert ok
    assert_match(/bin\/generate <command>/, output)
    assert_match(/--truncate/, output)
    assert_match(/--dry-run/, output)
    assert_match(/DUCKDB_PATH/, output)
  end

  def test_unknown_command_fails_with_usage
    output, ok = cli('bin/generate', 'widgets')

    refute ok
    assert_match(/unknown command: widgets/, output)
  end

  def test_generating_a_few_thousand_rows_stays_consistent
    migrate!
    output = generate('--count', '3000', '--seed', '8')

    assert_equal 3000, scalar('SELECT count(*) FROM clinics')
    assert_equal 0, scalar('SELECT count(*) FROM v_clinic_integrity')
    assert_equal 3000, scalar('SELECT count(DISTINCT name) FROM clinics')
    assert_match(/inserted 3000 clinics/, output)

    # NPIs are optional but never reused, and coordinates are always a pair.
    assert_equal 0, scalar(<<~SQL)
      SELECT count(*) FROM clinics WHERE (latitude IS NULL) <> (longitude IS NULL)
    SQL
    assert_equal scalar('SELECT count(npi) FROM clinics'), scalar('SELECT count(DISTINCT npi) FROM clinics')
  end
end
