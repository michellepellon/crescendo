# ABOUTME: Unit tests for Clinic — validation, coercion, rendering, merge patch.
# ABOUTME: Pure functions only, so no database and no fixtures beyond a status index.

# frozen_string_literal: true

$LOAD_PATH.unshift(File.expand_path('../..', __dir__))

require 'minitest/autorun'
require 'date'
require 'json'

require 'lib/clinic'
# Only to assert that Clinic::COLUMNS has not drifted from the column list the
# database layer actually writes. Store opens its handles lazily, so requiring
# it here costs nothing and touches no database.
require 'lib/store'

class ClinicTest < Minitest::Test
  # Mirrors the seed in 20260815001_create_clinics.sql, plus one retired row so
  # the retirement rule has something to catch. Booleans and the retired_at
  # timestamp match what Store#list_clinic_statuses hands back.
  STATUS_INDEX = {
    'planned' => {
      code: 'planned', label: 'Planned', display_order: 10,
      is_operational: false, counts_toward_capacity: false,
      requires_open_date: false, requires_close_date: false, retired_at: nil
    },
    'open' => {
      code: 'open', label: 'Open', display_order: 20,
      is_operational: true, counts_toward_capacity: true,
      requires_open_date: true, requires_close_date: false, retired_at: nil
    },
    'temporarily_closed' => {
      code: 'temporarily_closed', label: 'Temporarily Closed', display_order: 30,
      is_operational: false, counts_toward_capacity: true,
      requires_open_date: true, requires_close_date: false, retired_at: nil
    },
    'closed' => {
      code: 'closed', label: 'Closed', display_order: 40,
      is_operational: false, counts_toward_capacity: false,
      requires_open_date: true, requires_close_date: true, retired_at: nil
    },
    'mothballed' => {
      code: 'mothballed', label: 'Mothballed', display_order: 50,
      is_operational: false, counts_toward_capacity: false,
      requires_open_date: false, requires_close_date: false,
      retired_at: Time.utc(2026, 1, 1)
    }
  }.freeze

  # NPIs whose tenth digit is a correct Luhn check digit over "80840" + npi.
  VALID_NPIS = %w[1234567893 1245319599 1999999992 1000000004 9876543213].freeze
  # Same numbers with a wrong final digit.
  INVALID_NPIS = %w[1234567890 1245319598 1999999990 1000000000 9876543210].freeze

  def base
    {
      name: 'Cedar Park Clinic',
      status: 'planned',
      capacity: 40,
      time_zone: 'America/Chicago',
      addr_line1: '1200 Bell Blvd',
      addr_locality: 'Cedar Park',
      addr_region: 'TX',
      addr_postal_code: '78613',
      phone: '+15125550101'
    }
  end

  # Marks a key for removal from the base document. A sentinel rather than a
  # keyword argument so the helpers below can take a bare hash literal.
  DROP = Object.new

  def validate(overrides = {})
    Clinic.validate(base.merge(overrides).reject { |_, v| v.equal?(DROP) }, status_index: STATUS_INDEX)
  end

  def pointers(overrides = {})
    validate(overrides).map { |e| e[:pointer] }
  end

  def assert_valid(overrides = {})
    errors = validate(overrides)
    assert_empty errors, "expected no errors, got #{errors.inspect}"
  end

  def assert_error_at(pointer, overrides = {}, detail = nil)
    errors = validate(overrides)
    matching = errors.select { |e| e[:pointer] == pointer }
    refute_empty matching, "expected an error at #{pointer}, got #{errors.inspect}"
    assert_match detail, matching.first[:detail] if detail
    matching.first
  end

  # ---------------------------------------------------------------------------
  # Contract with the storage layer
  # ---------------------------------------------------------------------------

  def test_columns_match_the_store
    assert_equal Store::CLINIC_COLUMNS, Clinic::COLUMNS
  end

  # ---------------------------------------------------------------------------
  # Shape of the document and of the errors
  # ---------------------------------------------------------------------------

  def test_minimal_valid_document_produces_no_errors
    assert_valid
  end

  def test_non_object_body_is_reported_against_the_whole_document
    errors = Clinic.validate('nope', status_index: STATUS_INDEX)

    assert_equal [''], errors.map { |e| e[:pointer] }
  end

  def test_every_error_carries_a_pointer_and_a_detail
    errors = validate(name: '', capacity: -1)

    refute_empty errors
    errors.each do |error|
      assert_equal %i[pointer detail], error.keys
      assert_kind_of String, error[:pointer]
      assert_kind_of String, error[:detail]
    end
  end

  def test_all_errors_are_collected_rather_than_the_first
    errors = validate(name: '', capacity: 'lots', phone: '512-555-0101', time_zone: 'CST')

    assert_equal %w[/capacity /name /phone /time_zone], errors.map { |e| e[:pointer] }.sort
  end

  def test_unknown_keys_are_rejected_with_a_pointer_to_the_key
    assert_error_at '/nickname', { nickname: 'CP' }
  end

  def test_unknown_key_pointers_are_rfc6901_escaped
    assert_error_at '/a~1b~0c', { :'a/b~c' => 1 }
  end

  def test_server_controlled_keys_are_rejected
    %i[id created_at updated_at version].each do |key|
      assert_error_at "/#{key}", { key => 'x' }, /server/
    end
  end

  # ---------------------------------------------------------------------------
  # name
  # ---------------------------------------------------------------------------

  def test_name_is_required
    assert_error_at '/name', { name: DROP }, /required/
  end

  def test_name_rejects_non_strings
    assert_error_at '/name', { name: 42 }
  end

  def test_name_rejects_blank_and_whitespace_only
    assert_error_at '/name', { name: '' }, /1 to 200/
    assert_error_at '/name', { name: "   \t " }, /1 to 200/
  end

  def test_name_rejects_over_200_characters_after_trimming
    assert_valid(name: "  #{'a' * 200}  ")
    assert_error_at '/name', { name: 'a' * 201 }, /1 to 200/
  end

  # ---------------------------------------------------------------------------
  # status
  # ---------------------------------------------------------------------------

  def test_status_is_required
    assert_error_at '/status', { status: DROP }, /required/
  end

  def test_status_accepts_every_live_code
    assert_valid(status: 'planned')
    assert_valid(status: 'open', opened_on: '2026-03-01')
  end

  def test_status_rejects_unknown_codes
    assert_error_at '/status', { status: 'ajar' }, /not a known/
  end

  def test_status_rejects_a_retired_code_with_a_distinct_message
    error = assert_error_at '/status', { status: 'mothballed' }, /retired/

    refute_match(/not a known/, error[:detail])
  end

  # ---------------------------------------------------------------------------
  # capacity
  # ---------------------------------------------------------------------------

  def test_capacity_is_required
    assert_error_at '/capacity', { capacity: DROP }, /required/
  end

  def test_capacity_accepts_the_whole_range
    assert_valid(capacity: 0)
    assert_valid(capacity: 10_000)
  end

  def test_capacity_rejects_out_of_range
    assert_error_at '/capacity', { capacity: -1 }, /0 and 10000/
    assert_error_at '/capacity', { capacity: 10_001 }, /0 and 10000/
  end

  def test_capacity_rejects_floats_and_numeric_strings
    assert_error_at '/capacity', { capacity: 40.0 }, /whole number/
    assert_error_at '/capacity', { capacity: '40' }, /whole number/
    assert_error_at '/capacity', { capacity: true }, /whole number/
  end

  # ---------------------------------------------------------------------------
  # time_zone
  # ---------------------------------------------------------------------------

  def test_time_zone_is_required
    assert_error_at '/time_zone', { time_zone: DROP }, /required/
  end

  def test_time_zone_accepts_real_iana_names
    ['America/Chicago', 'America/New_York', 'America/Indiana/Indianapolis',
     'Europe/London', 'Pacific/Auckland', 'UTC'].each do |zone|
      assert_valid(time_zone: zone)
    end
  end

  def test_time_zone_rejects_utc_offsets
    ['-06:00', '+05:30', '-0600', '-6'].each do |offset|
      assert_error_at '/time_zone', { time_zone: offset }, /offset/
    end
  end

  def test_time_zone_rejects_abbreviations
    %w[CST EST PDT GMT CET].each do |abbreviation|
      assert_error_at '/time_zone', { time_zone: abbreviation }, /abbreviation/
    end
  end

  def test_time_zone_rejects_unknown_names_and_file_layout_artifacts
    ['Mars/Olympus_Mons', 'america/chicago', 'posix/America/Chicago',
     'right/America/Chicago', 'localtime', 'Factory'].each do |zone|
      assert_error_at '/time_zone', { time_zone: zone }
    end
  end

  def test_time_zone_rejects_path_traversal
    assert_error_at '/time_zone', { time_zone: '../../etc/passwd' }
  end

  # ---------------------------------------------------------------------------
  # address
  # ---------------------------------------------------------------------------

  def test_required_address_parts_are_required
    %i[addr_line1 addr_locality addr_region addr_postal_code].each do |key|
      assert_error_at "/#{key}", { key => DROP }, /required/
      assert_error_at "/#{key}", { key => '  ' }
      assert_error_at "/#{key}", { key => 7 }
    end
  end

  def test_optional_address_line2_accepts_a_string_and_rejects_blank
    assert_valid(addr_line2: 'Suite 210')
    assert_valid(addr_line2: nil)
    assert_error_at '/addr_line2', { addr_line2: '   ' }
  end

  def test_addr_country_defaults_to_us_and_may_be_supplied
    assert_valid
    assert_valid(addr_country: 'US')
    assert_valid(addr_country: 'CA', addr_postal_code: 'K1A 0B1')
  end

  def test_addr_country_must_be_two_upper_case_letters
    ['us', 'USA', 'U', '', 12].each do |country|
      assert_error_at '/addr_country', { addr_country: country }
    end
  end

  def test_us_postal_codes_must_be_zip_or_zip_plus_four
    assert_valid(addr_postal_code: '78613')
    assert_valid(addr_postal_code: '78613-1234')
    ['7861', '786134', '78613-123', 'K1A 0B1'].each do |zip|
      assert_error_at '/addr_postal_code', { addr_postal_code: zip }, /ZIP/
    end
  end

  def test_non_us_postal_codes_skip_the_zip_pattern
    assert_valid(addr_country: 'GB', addr_postal_code: 'SW1A 1AA')
  end

  # ---------------------------------------------------------------------------
  # phone, fax, email
  # ---------------------------------------------------------------------------

  def test_phone_is_required_and_must_be_e164
    assert_error_at '/phone', { phone: DROP }, /required/
    assert_valid(phone: '+15125550101')
    assert_valid(phone: '+442071838750')
    ['5125550101', '+05125550101', '+1 512 555 0101', '+1-512-555-0101',
     '+1512555010123456', '+', 15_125_550_101].each do |phone|
      assert_error_at '/phone', { phone: phone }
    end
  end

  def test_fax_is_optional_and_uses_the_same_rule
    assert_valid
    assert_valid(fax: nil)
    assert_valid(fax: '+15125550102')
    assert_error_at '/fax', { fax: '512-555-0102' }
  end

  def test_email_is_optional_and_only_loosely_checked
    assert_valid(email: 'front.desk+intake@example.co.uk')
    assert_valid(email: "#{'a' * 60}@example.com")
    ['no-at-sign', 'two@at@signs', '@example.com', 'nobody@', 'a b@example.com',
     "#{'a' * 250}@example.com", 42].each do |email|
      assert_error_at '/email', { email: email }
    end
  end

  # ---------------------------------------------------------------------------
  # npi
  # ---------------------------------------------------------------------------

  def test_npi_is_optional
    assert_valid
    assert_valid(npi: nil)
  end

  def test_npi_accepts_numbers_with_a_correct_luhn_check_digit
    VALID_NPIS.each { |npi| assert_valid(npi: npi) }
  end

  def test_npi_rejects_numbers_with_a_wrong_check_digit
    INVALID_NPIS.each do |npi|
      assert_error_at '/npi', { npi: npi }, /check digit/
    end
  end

  def test_npi_rejects_anything_that_is_not_ten_digits
    ['123456789', '12345678930', '123456789X', '', 1_234_567_893].each do |npi|
      assert_error_at '/npi', { npi: npi }, /10 digits/
    end
  end

  # ---------------------------------------------------------------------------
  # coordinates
  # ---------------------------------------------------------------------------

  def test_coordinates_are_optional_but_must_come_as_a_pair
    assert_valid
    assert_valid(latitude: 30.5052, longitude: -97.8203)
    assert_error_at '/longitude', { latitude: 30.5052 }, /both/
    assert_error_at '/latitude', { longitude: -97.8203 }, /both/
  end

  def test_coordinates_must_be_numbers_in_range
    assert_valid(latitude: 30, longitude: -97)
    assert_error_at '/latitude', { latitude: 90.1, longitude: 0 }
    assert_error_at '/latitude', { latitude: -90.1, longitude: 0 }
    assert_error_at '/longitude', { latitude: 0, longitude: 180.1 }
    assert_error_at '/longitude', { latitude: 0, longitude: -180.1 }
    assert_error_at '/latitude', { latitude: '30.5', longitude: -97.8 }
    assert_error_at '/longitude', { latitude: 30.5, longitude: true }
  end

  # ---------------------------------------------------------------------------
  # hours
  # ---------------------------------------------------------------------------

  def test_hours_is_optional_and_accepts_a_well_formed_week
    assert_valid
    assert_valid(hours: [])
    assert_valid(hours: [
                   { day: 'monday', opens: '08:00', closes: '17:30' },
                   { day: 'saturday', opens: '09:00', closes: '12:00' }
                 ])
  end

  # The wire form. Callers symbolize only the top level of a request body, so
  # every hash nested inside `hours` still carries the string keys JSON.parse
  # produced -- which is how these entries actually arrive in production, and
  # what every other test in this section does NOT exercise.
  def test_hours_accepts_the_string_keys_json_parse_produces
    assert_valid(hours: [
                   { 'day' => 'monday', 'opens' => '08:00', 'closes' => '17:30' },
                   { 'day' => 'saturday', 'opens' => '09:00', 'closes' => '12:00' }
                 ])
  end

  def test_hours_validates_string_keyed_entries_as_strictly
    assert_error_at '/hours/0/day', { hours: [{ 'day' => 'Montag', 'opens' => '08:00', 'closes' => '17:00' }] }
    assert_error_at '/hours/0/closes', { hours: [{ 'day' => 'monday', 'opens' => '17:00', 'closes' => '08:00' }] }
    assert_error_at '/hours/0/colour', { hours: [{ 'day' => 'monday', 'opens' => '08:00', 'closes' => '17:00', 'colour' => 'blue' }] }
  end

  def test_hours_must_be_an_array_of_objects
    assert_error_at '/hours', { hours: 'monday 8-5' }
    assert_error_at '/hours', { hours: { day: 'monday' } }
    assert_error_at '/hours/0', { hours: ['monday'] }
  end

  def test_hours_day_must_be_a_lower_case_english_day_name
    Clinic::DAYS.each_with_index do |day, index|
      assert_valid(hours: [{ day: day, opens: '08:00', closes: "1#{index}:00" }])
    end
    ['Monday', 'mon', 0, 7, nil].each do |day|
      assert_error_at '/hours/0/day', { hours: [{ day: day, opens: '08:00', closes: '17:00' }] }
    end
  end

  def test_hours_times_must_be_zero_padded_24_hour_clock
    assert_valid(hours: [{ day: 'monday', opens: '00:00', closes: '23:59' }])
    ['8:00', '08:0', '24:00', '08:60', '0800', '08:00:00', 800].each do |time|
      assert_error_at '/hours/0/opens', { hours: [{ day: 'monday', opens: time, closes: '23:00' }] }
      assert_error_at '/hours/0/closes', { hours: [{ day: 'monday', opens: '08:00', closes: time }] }
    end
  end

  def test_hours_closes_must_be_after_opens
    assert_error_at '/hours/0/closes',
                    { hours: [{ day: 'monday', opens: '17:00', closes: '08:00' }] }, /after/
    assert_error_at '/hours/0/closes',
                    { hours: [{ day: 'monday', opens: '08:00', closes: '08:00' }] }, /after/
  end

  def test_hours_may_carry_one_entry_for_every_day_of_the_week
    week = Clinic::DAYS.each_with_index.map { |day, index| { day: day, opens: '08:00', closes: "1#{index}:00" } }

    assert_valid(hours: week)
  end

  # SEC-3. A day may be listed once, so an array longer than the week cannot be
  # made valid however carefully it is built -- which means walking it to
  # produce an error per element buys the client nothing and costs a response
  # that grows with the input. One error, before the walk.
  def test_hours_longer_than_a_week_is_one_error_rather_than_one_per_entry
    entries = Array.new(500) { { day: 'notaday', opens: 'x', closes: 'y' } }
    errors = validate(hours: entries)

    assert_equal ['/hours'], errors.map { |e| e[:pointer] }
  end

  def test_hours_rejects_duplicate_days
    assert_error_at '/hours/1/day', { hours: [
      { day: 'monday', opens: '08:00', closes: '12:00' },
      { day: 'monday', opens: '13:00', closes: '17:00' }
    ] }, /more than once/
  end

  def test_hours_rejects_missing_and_unknown_members
    assert_error_at '/hours/0/closes', { hours: [{ day: 'monday', opens: '08:00' }] }
    assert_error_at '/hours/0/timezone',
                    { hours: [{ day: 'monday', opens: '08:00', closes: '17:00', timezone: 'CST' }] }
  end

  def test_hours_reports_the_offending_index
    assert_error_at '/hours/2/opens', { hours: [
      { day: 'monday', opens: '08:00', closes: '12:00' },
      { day: 'tuesday', opens: '08:00', closes: '12:00' },
      { day: 'wednesday', opens: 'noon', closes: '12:00' }
    ] }
  end

  # ---------------------------------------------------------------------------
  # dates and the status-driven rules
  # ---------------------------------------------------------------------------

  def test_dates_must_be_iso_8601_calendar_dates
    assert_valid(opened_on: '2026-03-01')
    ['03/01/2026', '2026-3-1', '2026-02-30', '2026-13-01', 'yesterday',
     '2026-03-01T00:00:00Z', 20_260_301].each do |date|
      assert_error_at '/opened_on', { opened_on: date }
    end
  end

  def test_closed_on_may_not_precede_opened_on
    assert_valid(status: 'closed', opened_on: '2026-03-01', closed_on: '2026-03-01')
    assert_error_at '/closed_on',
                    { status: 'closed', opened_on: '2026-03-02', closed_on: '2026-03-01' },
                    /on or after/
  end

  def test_a_status_that_requires_an_open_date_demands_one
    assert_error_at '/opened_on', { status: 'open' }, /open/
    assert_valid(status: 'open', opened_on: '2026-03-01')
    assert_error_at '/opened_on', { status: 'temporarily_closed' }
  end

  def test_a_status_that_requires_a_close_date_demands_one
    errors = validate(status: 'closed')

    assert_includes errors.map { |e| e[:pointer] }, '/opened_on'
    assert_includes errors.map { |e| e[:pointer] }, '/closed_on'
    assert_valid(status: 'closed', opened_on: '2026-03-01', closed_on: '2026-09-30')
  end

  def test_a_status_that_requires_no_dates_accepts_none
    assert_valid(status: 'planned')
    assert_empty pointers(status: 'planned')
  end

  def test_an_unknown_status_does_not_also_raise_date_errors
    assert_equal ['/status'], pointers(status: 'ajar')
  end

  # ---------------------------------------------------------------------------
  # coerce
  # ---------------------------------------------------------------------------

  NOW = Time.utc(2026, 8, 15, 19, 40, 56)

  def test_coerce_produces_a_key_for_every_column
    row = Clinic.coerce(base, now: NOW)

    assert_equal Clinic::COLUMNS.sort, row.keys.sort
  end

  def test_coerce_fills_server_controlled_fields
    row = Clinic.coerce(base, now: NOW, id: 'fixed-id')

    assert_equal 'fixed-id', row[:id]
    assert_equal NOW, row[:created_at]
    assert_equal NOW, row[:updated_at]
    assert_equal 1, row[:version]
  end

  def test_coerce_generates_a_uuid_v7_when_no_id_is_given
    row = Clinic.coerce(base, now: NOW)

    assert_match(/\A[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}\z/, row[:id])
  end

  def test_coerce_applies_defaults
    row = Clinic.coerce(base, now: NOW)

    assert_equal 'US', row[:addr_country]
    assert_equal '[]', row[:hours]
  end

  def test_coerce_leaves_absent_optionals_explicitly_nil
    row = Clinic.coerce(base, now: NOW)

    %i[npi cost_center addr_line2 latitude longitude fax email opened_on closed_on].each do |key|
      assert_nil row[key], "expected #{key} to be nil"
    end
  end

  def test_coerce_parses_dates_and_serialises_hours
    row = Clinic.coerce(
      base.merge(
        status: 'closed', opened_on: '2026-03-01', closed_on: '2026-09-30',
        hours: [{ day: 'monday', opens: '08:00', closes: '17:00' }]
      ), now: NOW
    )

    assert_equal Date.new(2026, 3, 1), row[:opened_on]
    assert_equal Date.new(2026, 9, 30), row[:closed_on]
    assert_equal '[{"day":"monday","opens":"08:00","closes":"17:00"}]', row[:hours]
  end

  def test_coerce_trims_free_text_and_widens_coordinates_to_floats
    row = Clinic.coerce(base.merge(name: '  Cedar Park Clinic  ', latitude: 30, longitude: -97), now: NOW)

    assert_equal 'Cedar Park Clinic', row[:name]
    assert_in_delta 30.0, row[:latitude]
    assert_in_delta(-97.0, row[:longitude])
    assert_kind_of Float, row[:latitude]
  end

  # ---------------------------------------------------------------------------
  # render
  # ---------------------------------------------------------------------------

  def stored_row
    Clinic.coerce(
      base.merge(
        status: 'closed', npi: VALID_NPIS.first, cost_center: 'CC-4400',
        addr_line2: 'Suite 210', latitude: 30.5052, longitude: -97.8203,
        fax: '+15125550102', email: 'desk@example.com',
        hours: [{ day: 'monday', opens: '08:00', closes: '17:00' }],
        opened_on: '2026-03-01', closed_on: '2026-09-30'
      ), now: NOW, id: '019203ff-0000-7000-8000-000000000001'
    )
  end

  def test_render_uses_string_keys_for_every_column
    rendered = Clinic.render(stored_row)

    assert_equal Clinic::COLUMNS.map(&:to_s).sort, rendered.keys.sort
  end

  def test_render_keeps_nulls_rather_than_dropping_them
    rendered = Clinic.render(Clinic.coerce(base, now: NOW))

    assert rendered.key?('npi')
    assert_nil rendered['npi']
    assert_nil rendered['opened_on']
  end

  def test_render_formats_dates_times_and_hours
    rendered = Clinic.render(stored_row)

    assert_equal '2026-03-01', rendered['opened_on']
    assert_equal '2026-09-30', rendered['closed_on']
    assert_equal '2026-08-15T19:40:56Z', rendered['created_at']
    assert_equal '2026-08-15T19:40:56Z', rendered['updated_at']
    assert_equal [{ 'day' => 'monday', 'opens' => '08:00', 'closes' => '17:00' }], rendered['hours']
    assert_equal 1, rendered['version']
  end

  def test_render_normalises_timestamps_to_utc
    row = stored_row.merge(created_at: Time.new(2026, 8, 15, 14, 40, 56, '-05:00'))

    assert_equal '2026-08-15T19:40:56Z', Clinic.render(row)['created_at']
  end

  def test_render_output_survives_json_generate
    rendered = Clinic.render(stored_row)
    round_tripped = JSON.parse(JSON.generate(rendered))

    assert_equal rendered, round_tripped
  end

  def test_render_of_a_coerced_document_revalidates
    rendered = Clinic.render(stored_row)
    resubmitted = rendered
                  .reject { |k, _| Clinic::SERVER_KEYS.map(&:to_s).include?(k) }
                  .compact
                  .transform_keys(&:to_sym)
    resubmitted[:hours] = resubmitted[:hours].map { |h| h.transform_keys(&:to_sym) }

    assert_empty Clinic.validate(resubmitted, status_index: STATUS_INDEX)
  end

  # ---------------------------------------------------------------------------
  # merge_patch — RFC 7396
  # ---------------------------------------------------------------------------

  # Verbatim from RFC 7396 Appendix A. Parsed rather than written as Ruby
  # literals so the table stays diffable against the RFC.
  RFC7396_APPENDIX_A = [
    ['{"a":"b"}',                     '{"a":"c"}',                    '{"a":"c"}'],
    ['{"a":"b"}',                     '{"b":"c"}',                    '{"a":"b","b":"c"}'],
    ['{"a":"b"}',                     '{"a":null}',                   '{}'],
    ['{"a":"b","b":"c"}',             '{"a":null}',                   '{"b":"c"}'],
    ['{"a":["b"]}',                   '{"a":"c"}',                    '{"a":"c"}'],
    ['{"a":"c"}',                     '{"a":["b"]}',                  '{"a":["b"]}'],
    ['{"a":{"b":"c"}}',               '{"a":{"b":"d","c":null}}',     '{"a":{"b":"d"}}'],
    ['{"a":[{"b":"c"}]}',             '{"a":[1]}',                    '{"a":[1]}'],
    ['["a","b"]',                     '["c","d"]',                    '["c","d"]'],
    ['{"a":"b"}',                     '["c"]',                        '["c"]'],
    ['{"a":"foo"}',                   'null',                         'null'],
    ['{"a":"foo"}',                   '"bar"',                        '"bar"'],
    ['{"e":null}',                    '{"a":1}',                      '{"e":null,"a":1}'],
    ['[1,2]',                         '{"a":"b","c":null}',           '{"a":"b"}'],
    ['{}',                            '{"a":{"bb":{"ccc":null}}}',    '{"a":{"bb":{}}}']
  ].freeze

  def parse(json)
    JSON.parse(json, symbolize_names: true, quirks_mode: true)
  end

  def test_merge_patch_matches_rfc_7396_appendix_a
    RFC7396_APPENDIX_A.each do |document, patch, expected|
      merged = Clinic.merge_patch(parse(document), parse(patch))
      message = "#{document} + #{patch}"

      if (want = parse(expected)).nil?
        assert_nil merged, message
      else
        assert_equal want, merged, message
      end
    end
  end

  def test_merge_patch_recurses_arbitrarily_deep
    document = { a: { b: { c: { d: 1, e: 2 } } } }
    patch    = { a: { b: { c: { d: nil, f: 3 } } } }

    assert_equal({ a: { b: { c: { e: 2, f: 3 } } } }, Clinic.merge_patch(document, patch))
  end

  def test_merge_patch_replaces_arrays_whole
    document = { hours: [{ day: 'monday', opens: '08:00', closes: '17:00' },
                         { day: 'tuesday', opens: '08:00', closes: '17:00' }] }
    patch    = { hours: [{ day: 'friday', opens: '09:00', closes: '15:00' }] }

    assert_equal patch, Clinic.merge_patch(document, patch)
  end

  def test_merge_patch_deletes_a_member_with_null
    assert_equal({ name: 'A' }, Clinic.merge_patch({ name: 'A', fax: '+15125550102' }, { fax: nil }))
  end

  def test_merge_patch_ignores_a_null_for_an_absent_member
    assert_equal({ name: 'A' }, Clinic.merge_patch({ name: 'A' }, { fax: nil }))
  end

  def test_merge_patch_does_not_mutate_its_arguments
    document = { a: { b: 1 }, c: [1, 2] }
    frozen   = Marshal.load(Marshal.dump(document))
    patch    = { a: { b: nil, d: 2 } }

    Clinic.merge_patch(document, patch)

    assert_equal frozen, document
  end

  def test_merge_patch_result_is_validatable
    merged = Clinic.merge_patch(base, { capacity: 55, status: 'open', opened_on: '2026-03-01' })

    assert_empty Clinic.validate(merged, status_index: STATUS_INDEX)
    assert_equal 55, merged[:capacity]
  end

  def test_merge_patch_can_produce_an_invalid_document_which_validation_then_catches
    merged = Clinic.merge_patch(base, { phone: nil })

    assert_equal ['/phone'], Clinic.validate(merged, status_index: STATUS_INDEX).map { |e| e[:pointer] }
  end
end
