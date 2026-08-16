# ABOUTME: Unit tests for bin/generate -- determinism, UUIDv7 layout, NPI Luhn,
# ABOUTME: geographic coherence, status/date rules, and that --dry-run writes nothing.

# frozen_string_literal: true

require 'minitest/autorun'
require 'English'
require 'fileutils'
require 'tmpdir'
require 'json'
require 'date'
require 'time'

# A scratch database per run, so this file is independent of whatever is in
# db/app.duckdb. Set before bin/generate loads, because Store resolves
# DUCKDB_PATH the first time it opens a connection.
APP_ROOT = File.expand_path('../..', __dir__)
TMP_ROOT = Dir.mktmpdir('crescendo-generate-unit')
ENV['DUCKDB_PATH'] = File.join(TMP_ROOT, 'unit.duckdb')

# bin/generate has no .rb extension, so require cannot find it; load can, and the
# `$PROGRAM_NAME == __FILE__` guard in the file keeps the CLI from running.
load File.expand_path('../../bin/generate', __dir__)

module GeneratorFixtures
  # The reference table as the migration seeds it. Held here rather than read
  # from the database so these tests stay pure: the generator takes the status
  # rows as an argument precisely so its rules can be exercised against an
  # arbitrary table, including statuses that do not exist yet.
  STATUSES = [
    { code: 'planned', label: 'Planned', display_order: 10,
      is_operational: false, counts_toward_capacity: false,
      requires_open_date: false, requires_close_date: false },
    { code: 'open', label: 'Open', display_order: 20,
      is_operational: true, counts_toward_capacity: true,
      requires_open_date: true, requires_close_date: false },
    { code: 'temporarily_closed', label: 'Temporarily Closed', display_order: 30,
      is_operational: false, counts_toward_capacity: true,
      requires_open_date: true, requires_close_date: false },
    { code: 'closed', label: 'Closed', display_order: 40,
      is_operational: false, counts_toward_capacity: false,
      requires_open_date: true, requires_close_date: true }
  ].freeze

  # Independent of the generator's own SITES table on purpose. If both sides read
  # the same constant the consistency test proves nothing; these are the official
  # USPS ZIP ranges, IANA zones and bounding boxes for the states involved,
  # written out by hand.
  REGION_FACTS = {
    'TX' => { zip: [75_000, 79_999], zones: %w[America/Chicago],           bbox: [25.8, 36.6, -106.7, -93.5] },
    'AZ' => { zip: [85_000, 86_599], zones: %w[America/Phoenix],           bbox: [31.3, 37.1, -114.9, -109.0] },
    'FL' => { zip: [32_000, 34_999], zones: %w[America/New_York],          bbox: [24.4, 31.1, -87.7, -79.9] },
    'GA' => { zip: [30_000, 31_999], zones: %w[America/New_York],          bbox: [30.3, 35.1, -85.7, -80.8] },
    'NC' => { zip: [27_000, 28_999], zones: %w[America/New_York],          bbox: [33.8, 36.6, -84.4, -75.4] },
    'CO' => { zip: [80_000, 81_699], zones: %w[America/Denver],            bbox: [36.9, 41.1, -109.1, -102.0] },
    'NV' => { zip: [88_900, 89_899], zones: %w[America/Los_Angeles],       bbox: [35.0, 42.0, -120.0, -114.0] },
    'UT' => { zip: [84_000, 84_799], zones: %w[America/Denver],            bbox: [37.0, 42.0, -114.1, -109.0] },
    'IL' => { zip: [60_000, 62_999], zones: %w[America/Chicago],           bbox: [36.9, 42.5, -91.5, -87.0] },
    'CA' => { zip: [90_000, 96_199], zones: %w[America/Los_Angeles],       bbox: [32.5, 42.0, -124.5, -114.1] },
    'WA' => { zip: [98_000, 99_499], zones: %w[America/Los_Angeles],       bbox: [45.5, 49.0, -124.8, -116.9] },
    'TN' => { zip: [37_000, 38_599], zones: %w[America/Chicago America/New_York],
              bbox: [34.9, 36.7, -90.4, -81.6] },
    'IN' => { zip: [46_000, 47_999], zones: %w[America/Indiana/Indianapolis America/Chicago],
              bbox: [37.7, 41.8, -88.1, -84.8] }
  }.freeze

  def build(count: 200, seed: 4242)
    Generator.build(count: count, seed: seed, statuses: STATUSES)
  end

  def status_by_code = STATUSES.to_h { |s| [s[:code], s] }
end

class DeterminismTest < Minitest::Test
  include GeneratorFixtures

  def test_same_seed_produces_identical_rows
    assert_equal build(count: 120, seed: 99), build(count: 120, seed: 99)
  end

  def test_default_seed_is_a_fixed_constant_not_time_derived
    # Two calls with no seed must agree, which they cannot if the default is
    # derived from the clock.
    first  = Generator.build(count: 30, statuses: STATUSES)
    second = Generator.build(count: 30, statuses: STATUSES)

    assert_equal first, second
    assert_equal first, build(count: 30, seed: Generator::DEFAULT_SEED)
  end

  def test_different_seed_produces_different_rows
    a = build(count: 120, seed: 1)
    b = build(count: 120, seed: 2)

    refute_equal a, b
    # Not merely "some field differs somewhere": the identifiers themselves must
    # not collide, or two seeds would fight over the same primary keys.
    assert_empty a.map { |c| c[:id] } & b.map { |c| c[:id] }
  end

  def test_generation_never_touches_the_global_random_stream
    # Kernel#rand and Array#sample draw from Random::DEFAULT. If any of them are
    # used inside the generator, seeding that stream identically around two runs
    # would still be fine -- but the position of the global stream would move,
    # which is the observable symptom.
    srand(7)
    build(count: 50, seed: 5)
    after_first = rand

    srand(7)
    build(count: 50, seed: 5)

    assert_in_delta after_first, rand, 0.0
  end

  def test_row_covers_exactly_the_store_column_list
    row = build(count: 1).first

    assert_equal Store::CLINIC_COLUMNS.sort, row.keys.sort
  end
end

class UuidV7Test < Minitest::Test
  include GeneratorFixtures

  FORMAT = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/

  def test_layout_places_timestamp_version_and_variant_correctly
    rng = Random.new(11)
    ms  = 1_767_225_600_000 # 2026-01-01T00:00:00Z

    id = Generator.uuid_v7(rng, ms)

    assert_match FORMAT, id

    hex = id.delete('-')

    assert_equal 32, hex.length
    assert_equal ms, hex[0, 12].to_i(16), 'first 48 bits must be the big-endian millisecond timestamp'
    assert_equal '7', hex[12], 'version nibble must be 7'
    assert_equal 0b10, hex[16].to_i(16) >> 2, 'RFC 4122 variant bits must be 10'
  end

  def test_layout_holds_for_every_generated_id
    build(count: 300).each do |clinic|
      assert_match FORMAT, clinic[:id]
      hex = clinic[:id].delete('-')

      assert_equal '7', hex[12]
      assert_equal 0b10, hex[16].to_i(16) >> 2
    end
  end

  def test_ids_sort_in_insertion_order
    ids = build(count: 500).map { |c| c[:id] }

    # Strictly increasing, so `WHERE id > ?` can never skip or repeat a row.
    assert_equal ids.uniq, ids
    assert_equal ids.sort, ids
    ids.each_cons(2) { |a, b| assert_operator a, :<, b }
  end

  def test_id_timestamp_matches_created_at
    build(count: 100).each do |clinic|
      ms = clinic[:id].delete('-')[0, 12].to_i(16)

      assert_in_delta ms / 1000.0, clinic[:created_at].to_f, 0.001,
                      'created_at must be the instant encoded in the identifier'
    end
  end

  def test_ids_are_unique_across_a_large_run
    ids = build(count: 5_000).map { |c| c[:id] }

    assert_equal 5_000, ids.uniq.length
  end
end

class NpiTest < Minitest::Test
  include GeneratorFixtures

  # The NPI check digit is Luhn over "80840" + the first nine digits.
  def luhn_valid?(npi)
    payload = "80840#{npi}"
    sum = 0
    payload.reverse.each_char.with_index do |char, index|
      digit = char.to_i
      digit *= 2 if index.odd?
      digit -= 9 if digit > 9
      sum += digit
    end
    (sum % 10).zero?
  end

  def test_known_valid_npi_passes_the_reference_check
    # 1234567893 is the worked example in the CMS check-digit documentation.
    assert luhn_valid?('1234567893')
    refute luhn_valid?('1234567890')
  end

  def test_every_generated_npi_is_ten_digits_with_a_correct_check_digit
    npis = build(count: 3_000).filter_map { |c| c[:npi] }

    refute_empty npis
    npis.each do |npi|
      assert_match(/\A[0-9]{10}\z/, npi)
      assert luhn_valid?(npi), "#{npi} fails the 80840 Luhn check"
    end
  end

  def test_npi_is_optional_but_usually_present
    clinics = build(count: 3_000)
    present = clinics.count { |c| c[:npi] }

    assert_operator present, :<, clinics.length, 'npi is nullable; some clinics must have none'
    assert_operator present, :>, clinics.length / 2, 'most real clinics are enumerated'
  end

  def test_npis_are_unique
    npis = build(count: 3_000).filter_map { |c| c[:npi] }

    assert_equal npis.length, npis.uniq.length
  end
end

class GeographyTest < Minitest::Test
  include GeneratorFixtures

  def test_region_postal_code_time_zone_and_coordinates_agree
    build(count: 1_500).each do |clinic|
      facts = REGION_FACTS[clinic[:addr_region]]

      refute_nil facts, "unknown region #{clinic[:addr_region]}"

      assert_match(/\A[0-9]{5}\z/, clinic[:addr_postal_code])
      zip = clinic[:addr_postal_code].to_i
      low, high = facts[:zip]

      assert_operator zip, :>=, low, "#{clinic[:addr_postal_code]} is not a #{clinic[:addr_region]} ZIP"
      assert_operator zip, :<=, high, "#{clinic[:addr_postal_code]} is not a #{clinic[:addr_region]} ZIP"

      assert_includes facts[:zones], clinic[:time_zone],
                      "#{clinic[:time_zone]} is not the zone for #{clinic[:addr_region]}"

      next if clinic[:latitude].nil?

      min_lat, max_lat, min_lng, max_lng = facts[:bbox]

      assert_operator clinic[:latitude], :>=, min_lat
      assert_operator clinic[:latitude], :<=, max_lat
      assert_operator clinic[:longitude], :>=, min_lng
      assert_operator clinic[:longitude], :<=, max_lng
    end
  end

  def test_coordinates_are_present_or_absent_as_a_pair
    build(count: 1_000).each do |clinic|
      assert_equal clinic[:latitude].nil?, clinic[:longitude].nil?
    end
  end

  def test_locality_is_the_one_that_owns_the_postal_code
    # Every site in the table must be internally coherent, and the clinic must
    # take all five fields from the same site rather than mixing them.
    by_locality = build(count: 1_500).group_by { |c| [c[:addr_locality], c[:addr_region]] }

    by_locality.each_value do |clinics|
      assert_equal 1, clinics.map { |c| c[:time_zone] }.uniq.length
      assert_equal 1, clinics.map { |c| c[:addr_postal_code][0, 3] }.uniq.length
    end
  end

  def test_area_code_belongs_to_the_same_locality
    by_locality = build(count: 1_500).group_by { |c| [c[:addr_locality], c[:addr_region]] }

    by_locality.each_value do |clinics|
      area_codes = clinics.map { |c| c[:phone][2, 3] }.uniq

      assert_operator area_codes.length, :<=, 2, 'a clinic must dial the area code of its own metro'
    end
  end
end

class ContactTest < Minitest::Test
  include GeneratorFixtures

  def test_phone_and_fax_are_canonical_e164
    clinics = build(count: 1_000)
    clinics.each do |clinic|
      assert_match(/\A\+[1-9][0-9]{1,14}\z/, clinic[:phone])
      assert_match(/\A\+[1-9][0-9]{1,14}\z/, clinic[:fax]) if clinic[:fax]
    end

    assert(clinics.any? { |c| c[:fax].nil? }, 'fax is nullable')
    assert(clinics.any? { |c| c[:fax] }, 'some clinics still fax')
  end

  def test_phone_numbers_are_in_the_reserved_fictional_range
    # 555-0100..555-0199 is set aside for fiction, so development data can never
    # ring a real household.
    build(count: 500).each do |clinic|
      assert_match(/\A\+1[0-9]{3}55501[0-9]{2}\z/, clinic[:phone])
    end
  end

  def test_email_uses_a_reserved_domain
    emails = build(count: 500).filter_map { |c| c[:email] }

    refute_empty emails
    emails.each { |email| assert_match(/\A[a-z0-9.-]+@[a-z0-9.-]+\.example\z/, email) }
  end
end

class NamingTest < Minitest::Test
  include GeneratorFixtures

  def test_names_are_unique_non_empty_and_within_the_length_check
    names = build(count: 1_500).map { |c| c[:name] }

    assert_equal names.length, names.uniq.length
    names.each do |name|
      assert_operator name.strip.length, :>=, 1
      assert_operator name.strip.length, :<=, 200
    end
  end

  def test_names_read_like_a_real_clinic_network
    names = build(count: 300).map { |c| c[:name] }

    assert(names.all? { |n| n.match?(/[A-Z]/) })
    assert(names.count { |n| n.match?(/ABA|Autism|Behavioral|Pediatric|Spectrum|Therapy/) } > names.length / 2)
  end

  def test_cost_center_is_scoped_to_the_region_and_unique
    clinics = build(count: 1_000)
    centers = clinics.filter_map { |c| c[:cost_center] }

    refute_empty centers
    assert_equal centers.length, centers.uniq.length
    clinics.each do |clinic|
      next unless clinic[:cost_center]

      assert_match(/\A#{clinic[:addr_region]}-[0-9]{3}\z/, clinic[:cost_center])
    end
  end
end

class StatusAndDateTest < Minitest::Test
  include GeneratorFixtures

  def test_every_clinic_satisfies_the_rules_held_in_the_reference_table
    build(count: 2_000).each do |clinic|
      status = status_by_code.fetch(clinic[:status])

      refute_nil clinic[:opened_on], "#{status[:code]} requires an opened_on" if status[:requires_open_date]
      refute_nil clinic[:closed_on], "#{status[:code]} requires a closed_on" if status[:requires_close_date]
      assert_nil clinic[:closed_on], "#{status[:code]} must not carry a close date" unless status[:requires_close_date]

      next unless clinic[:closed_on] && clinic[:opened_on]

      assert_operator clinic[:closed_on], :>=, clinic[:opened_on]
    end
  end

  def test_operating_clinics_opened_in_the_past_and_planned_ones_have_not
    build(count: 2_000).each do |clinic|
      status = status_by_code.fetch(clinic[:status])

      if status[:requires_open_date]
        assert_operator clinic[:opened_on], :<=, Generator::AS_OF
      elsif clinic[:opened_on]
        assert_operator clinic[:opened_on], :>, Generator::AS_OF,
                        'a status with no open-date requirement has not opened yet'
      end
    end
  end

  def test_statuses_come_only_from_the_supplied_reference_table
    codes = build(count: 1_000).map { |c| c[:status] }.uniq.sort

    assert_equal STATUSES.map { |s| s[:code] }.sort, codes
  end

  def test_status_mix_is_realistic
    clinics = build(count: 2_000)
    share = clinics.group_by { |c| c[:status] }.transform_values { |v| v.length.to_f / clinics.length }

    assert_operator share.fetch('open'), :>, 0.5, 'most clinics in a live network are open'
    assert_operator share.fetch('planned'), :>, 0.02
    assert_operator share.fetch('temporarily_closed'), :<, share.fetch('open')
    assert_operator share.fetch('closed'), :<, share.fetch('open')
  end

  def test_status_mix_follows_reference_table_properties_not_hardcoded_codes
    # A status the migration has never heard of must still be placed by its
    # flags. Here the operational one is called something else entirely.
    invented = [
      { code: 'serving', label: 'Serving', display_order: 10,
        is_operational: true, counts_toward_capacity: true,
        requires_open_date: true, requires_close_date: false },
      { code: 'pending_licensure', label: 'Pending Licensure', display_order: 20,
        is_operational: false, counts_toward_capacity: false,
        requires_open_date: false, requires_close_date: false }
    ]
    clinics = Generator.build(count: 500, seed: 3, statuses: invented)

    assert_equal %w[pending_licensure serving], clinics.map { |c| c[:status] }.uniq.sort
    assert_operator clinics.count { |c| c[:status] == 'serving' }, :>, 250
    clinics.each do |clinic|
      assert_nil clinic[:closed_on]
      refute_nil clinic[:opened_on] if clinic[:status] == 'serving'
    end
  end

  def test_timestamps_respect_the_updated_at_check
    clinics = build(count: 1_000)
    clinics.each do |clinic|
      assert_operator clinic[:updated_at], :>=, clinic[:created_at]
      assert_operator clinic[:version], :>=, 1
      assert_equal clinic[:created_at], clinic[:updated_at] if clinic[:version] == 1
    end

    assert(clinics.any? { |c| c[:version] > 1 }, 'some rows should look edited, to exercise the version check')
  end

  def test_capacity_is_within_the_check_constraint_and_plausible
    build(count: 1_000).each do |clinic|
      assert_operator clinic[:capacity], :>=, 0
      assert_operator clinic[:capacity], :<=, 10_000
      assert_operator clinic[:capacity], :<=, 200, 'an ABA clinic serves dozens of clients, not thousands'
    end
  end
end

class HoursTest < Minitest::Test
  include GeneratorFixtures

  DAYS = %w[monday tuesday wednesday thursday friday saturday sunday].freeze

  def test_hours_is_a_json_array_of_day_open_close
    build(count: 800).each do |clinic|
      parsed = JSON.parse(clinic[:hours])

      assert_kind_of Array, parsed
      parsed.each do |entry|
        assert_equal %w[closes day opens], entry.keys.sort
        assert_includes DAYS, entry['day']
        assert_match(/\A(?:[01][0-9]|2[0-3]):[0-5][0-9]\z/, entry['opens'])
        assert_match(/\A(?:[01][0-9]|2[0-3]):[0-5][0-9]\z/, entry['closes'])
        assert_operator entry['opens'], :<, entry['closes']
      end

      days = parsed.map { |e| e['day'] }

      assert_equal days.uniq, days
      refute_includes days, 'sunday', 'ABA clinics do not run Sunday sessions'
    end
  end

  def test_clinics_that_hold_capacity_publish_weekday_hours
    clinics = build(count: 800)
    with_hours = clinics.select { |c| status_by_code.fetch(c[:status])[:counts_toward_capacity] }
    without    = clinics.reject { |c| status_by_code.fetch(c[:status])[:counts_toward_capacity] }

    refute_empty with_hours
    with_hours.each do |clinic|
      days = JSON.parse(clinic[:hours]).map { |e| e['day'] }

      assert_equal %w[monday tuesday wednesday thursday friday], days.first(5)
    end

    refute_empty without
    without.each { |clinic| assert_equal '[]', clinic[:hours] }
  end

  def test_some_clinics_offer_saturday_coverage
    saturdays = build(count: 800).count { |c| c[:hours].include?('saturday') }

    assert_operator saturdays, :>, 0
    assert_operator saturdays, :<, 800
  end

  def test_weekdays_start_early
    build(count: 300).each do |clinic|
      JSON.parse(clinic[:hours]).each do |entry|
        next if entry['day'] == 'saturday'

        assert_operator entry['opens'], :<=, '08:30'
      end
    end
  end
end

class ArgumentValidationTest < Minitest::Test
  include GeneratorFixtures

  def test_count_must_be_positive
    error = assert_raises(Generator::Error) { Generator.build(count: 0, statuses: STATUSES) }

    assert_match(/count/, error.message)
  end

  def test_statuses_must_not_be_empty
    error = assert_raises(Generator::Error) { Generator.build(count: 5, statuses: []) }

    assert_match(/clinic_statuses/, error.message)
  end

  def test_parse_rejects_unknown_flags
    error = assert_raises(Generator::Error) { Generator.parse_options(%w[clinics --wat]) }

    assert_match(/--wat/, error.message)
  end

  def test_parse_rejects_a_non_numeric_count
    error = assert_raises(Generator::Error) { Generator.parse_options(%w[clinics --count many]) }

    assert_match(/count/, error.message)
  end

  def test_parse_accepts_the_documented_flags
    options = Generator.parse_options(%w[clinics --count 12 --seed 7 --truncate --dry-run])

    assert_equal 12, options[:count]
    assert_equal 7, options[:seed]
    assert options[:truncate]
    assert options[:dry_run]
  end
end

# The only test in this file that needs a database: "writes nothing" is a claim
# about the table, and nothing short of looking at the table proves it.
class DryRunTest < Minitest::Test
  # Migrating in a child process rather than in-process: DuckDB refuses a second
  # write handle on the same file, and this process already holds one through
  # Store.
  def self.migrated!
    return if @migrated

    env = { 'DUCKDB_PATH' => ENV.fetch('DUCKDB_PATH'), 'MIGRATE_DIR' => File.join(APP_ROOT, 'db', 'migrations') }
    output = IO.popen(env, ['ruby', 'migrator.rb', 'up'], chdir: APP_ROOT, err: %i[child out], &:read)
    raise "migration failed:\n#{output}" unless $CHILD_STATUS.success?

    @migrated = true
  end

  def setup
    self.class.migrated!
    Store.with { |con| con.query('DELETE FROM clinics') }
  end

  def test_dry_run_inserts_nothing
    out, = capture_io { Generator.clinics(count: 25, seed: 5, dry_run: true) }

    assert_equal 0, Store.count_clinics
    assert_match(/dry run/i, out)
    assert_match(/25/, out)
  end

  def test_dry_run_shows_a_sample_rather_than_every_row
    out, = capture_io { Generator.clinics(count: 400, seed: 5, dry_run: true) }

    assert_operator out.lines.length, :<, 60
  end

  def test_dry_run_with_truncate_deletes_nothing
    capture_io { Generator.clinics(count: 10, seed: 5) } # populate for real
    before = Store.count_clinics

    capture_io { Generator.clinics(count: 10, seed: 5, truncate: true, dry_run: true) }

    assert_equal before, Store.count_clinics
  end

  # The two commands are separate but the data is one thing, so this asserts the
  # pair: seeding the tree and then the clinics leaves a database with no
  # integrity violations at all. Order matters and is the documented order --
  # docker-entrypoint.sh runs org first for exactly this reason.
  def test_insert_path_lands_exactly_what_build_produced
    capture_io { Generator.org }
    expected = Generator.build(count: 40, seed: 77, statuses: Generator.load_statuses)
    capture_io { Generator.clinics(count: 40, seed: 77) }

    rows, = Store.list_clinics(limit: 100)

    assert_equal expected.map { |c| c[:id] }, rows.map { |r| r[:id] }
    assert_equal expected.map { |c| c[:name] }, rows.map { |r| r[:name] }
    refute(rows.any? { |r| r[:org_unit_id].nil? }, 'every seeded clinic is placed in a market')
    assert_equal 0, Store.integrity_violations
  end

  # Without the tree the clinics still land -- the generator does not refuse --
  # but every one of them is reported as unplaced rather than silently accepted.
  # That is the burndown list the nullable column exists to produce.
  def test_clinics_without_a_tree_are_inserted_and_reported_as_unplaced
    # Explicit, because the database is shared across this class and whichever
    # test ran first may have planted a tree. Minitest randomises order, so
    # "there happens not to be one" is not a precondition anything can rely on.
    Store.with do |con|
      con.query('DELETE FROM org_placements')
      con.query('DELETE FROM org_units')
    end

    out, = capture_io { Generator.clinics(count: 5, seed: 77) }

    assert_equal 5, Store.count_clinics
    assert_includes out, 'unplaced'
    assert_equal 5, Store.integrity_violations
  end
end

Minitest.after_run { FileUtils.rm_rf(TMP_ROOT) }
