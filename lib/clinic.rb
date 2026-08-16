# ABOUTME: Validation, coercion, rendering and RFC 7396 merge patch for clinic documents.
# ABOUTME: Pure functions -- value in, value out -- so nothing here touches the database.

# frozen_string_literal: true

require 'date'
require 'json'
require 'securerandom'

# The whole domain layer for a clinic, expressed as transforms.
#
# The split is deliberate: the database's CHECK constraints are a backstop that
# reports only "CHECK constraint failed on table clinics", so the rules live
# here in a form that can say *which* field is wrong and *why*. Everything this
# module enforces is a superset of the schema -- plus the two rules the schema
# deliberately gave up when the status-to-date constraints moved into
# clinic_statuses as data (requires_open_date, requires_close_date).
module Clinic
  # Mirrors Store::CLINIC_COLUMNS. Repeated rather than referenced because this
  # module must stay free of the database layer -- requiring Store would drag in
  # duckdb and connection_pool to validate a hash. The unit test asserts the two
  # lists are identical, which is what keeps the duplication honest.
  COLUMNS = %i[
    id name status npi cost_center capacity time_zone
    addr_line1 addr_line2 addr_locality addr_region addr_postal_code addr_country
    latitude longitude phone fax email hours
    opened_on closed_on org_unit_id created_at updated_at version
  ].freeze

  # The server owns these. A client that sends one is confused about who
  # assigns identity, timestamps and the concurrency token, and silently
  # dropping the value would leave it believing it succeeded.
  # org_unit_id sits here with the timestamps and the concurrency token because
  # it is likewise not the client's to set on a create or an update: a clinic is
  # placed in the tree by its own route, which records the placement that makes
  # the assignment true rather than merely cached.
  SERVER_KEYS = %i[id created_at updated_at version org_unit_id].freeze

  WRITABLE_KEYS = (COLUMNS - SERVER_KEYS).freeze

  # Day names rather than integers. The wire format is a stored JSON document a
  # human reads in a response body and in the database column; "0" is ambiguous
  # twice over -- Sunday or Monday, and zero- or one-based -- while "monday"
  # cannot be misread. Ordering, when it matters, comes from this array's index.
  DAYS = %w[monday tuesday wednesday thursday friday saturday sunday].freeze

  HOURS_MEMBERS = %i[day opens closes].freeze

  # One entry per day is the most an hours array can carry, because a repeated
  # day is already rejected. Every entry past the seventh is therefore invalid
  # whatever it contains, and the bound is a property of the week rather than a
  # number somebody picked -- so it is derived from DAYS, not written down.
  HOURS_MAX = DAYS.length

  DEFAULT_COUNTRY = 'US'

  NAME_MAX = 200
  CAPACITY_RANGE = (0..10_000).freeze

  # Aligned with the schema's regexp_matches CHECKs so the two cannot disagree.
  COUNTRY_RE = /\A[A-Z]{2}\z/
  US_POSTAL_RE = /\A[0-9]{5}(-[0-9]{4})?\z/
  E164_RE = /\A\+[1-9][0-9]{1,14}\z/
  NPI_RE = /\A[0-9]{10}\z/
  ISO_DATE_RE = /\A\d{4}-\d{2}-\d{2}\z/
  CLOCK_RE = /\A([01][0-9]|2[0-3]):[0-5][0-9]\z/

  # Deliberately loose. A conforming RFC 5322 address regex is famously ~6KB and
  # still accepts addresses no mail server will route, while every short "strict"
  # regex on the internet rejects real, deliverable addresses (plus-tags, new
  # gTLDs, quoted local parts, IDN). The only check that proves an address works
  # is sending to it. So: cap the length at the SMTP path limit and require the
  # one structural fact an address cannot lack.
  EMAIL_MAX = 254
  EMAIL_RE = /\A[^@\s]+@[^@\s]+\z/

  # An offset is a snapshot of a zone at one instant; storing one turns every
  # DST transition into wrong data. An abbreviation is worse -- ambiguous across
  # countries and, for the American ones, wrong two-thirds of the year. Both are
  # the plausible wrong inputs, so they get their own message rather than a bare
  # "not a time zone".
  UTC_OFFSET_RE = /\A[+-]?\d{1,2}(:?\d{2})?\z/
  ABBREVIATION_RE = /\A[A-Z]{2,5}\z/
  # UTC is both an abbreviation and a genuine zone name; it is the one input
  # that means exactly what it says.
  ABBREVIATION_EXCEPTIONS = %w[UTC].freeze

  # TZDIR is glibc's own override, so honouring it costs nothing and makes the
  # zone set follow whatever tz database the container was built with.
  TZ_DIR = ENV.fetch('TZDIR', '/usr/share/zoneinfo')

  # posix/ and right/ are alternate compilations of the same zones, not zone
  # names; localtime and posixrules are host configuration; Factory is the
  # placeholder tzdata ships for unconfigured systems. None is a valid answer to
  # "where is this clinic".
  TZ_EXCLUDED_PREFIXES = %w[posix/ right/].freeze
  TZ_EXCLUDED_NAMES = %w[localtime posixrules Factory].freeze

  module_function

  # ---------------------------------------------------------------------------
  # validate
  # ---------------------------------------------------------------------------

  # Returns an array of {pointer:, detail:} hashes; empty means valid.
  #
  # There is no `partial` mode. PATCH applies its merge patch first and hands
  # the merged -- therefore complete -- document here, so the rules are the same
  # on POST, PUT and PATCH. A second, weaker rule set would be a second place
  # for the rules to be wrong.
  #
  # `status_index` maps code => status row (symbol keys), including retired
  # ones, because a retired status must still resolve for the clinics that
  # already reference it even though it may not be newly assigned.
  #
  # Every error is collected. Bailing on the first turns a ten-field form into
  # ten round trips.
  def validate(attrs, status_index:)
    return [error('', 'must be a JSON object')] unless attrs.is_a?(Hash)

    errors = []

    validate_keys(attrs, errors)
    validate_name(attrs, errors)
    status = validate_status(attrs, status_index, errors)
    validate_capacity(attrs, errors)
    validate_time_zone(attrs, errors)
    validate_address(attrs, errors)
    validate_contact(attrs, errors)
    validate_npi(attrs, errors)
    validate_coordinates(attrs, errors)
    validate_hours(attrs, errors)
    validate_dates(attrs, status, errors)

    errors
  end

  # The server-owned keys a client actually supplied, as validation errors.
  #
  # PUT and POST get this from validate_keys, because their body IS the client's
  # document. A merge patch cannot: it is merged over `render`, which emits every
  # column, so by the time there is something to validate the server's own keys
  # are indistinguishable from the client's. The caller therefore asks this of
  # the raw patch, and the wording stays identical to validate_keys' because it
  # is the same mistake.
  def server_key_errors(document)
    document.keys.filter_map do |key|
      next unless SERVER_KEYS.include?(key.to_sym)

      error(pointer(key), 'is assigned by the server and cannot be supplied')
    end
  end

  # A silently ignored field is a bug report six months later: the client
  # believes it set `timezone`, the server stored nothing, and nobody notices
  # until a clinic shows the wrong hours.
  def validate_keys(attrs, errors)
    attrs.each_key do |key|
      next if WRITABLE_KEYS.include?(key)

      detail = SERVER_KEYS.include?(key) ? 'is assigned by the server and cannot be supplied' : 'is not a known field'
      errors << error(pointer(key), detail)
    end
  end

  def validate_name(attrs, errors)
    value = attrs[:name]
    return errors << error(pointer(:name), 'is required') if value.nil?
    return errors << error(pointer(:name), 'must be a string') unless value.is_a?(String)

    length = value.strip.length
    return if length.between?(1, NAME_MAX)

    errors << error(pointer(:name), "must be 1 to 200 characters after trimming whitespace, got #{length}")
  end

  # Returns the resolved status row so the date rules below can read
  # requires_open_date / requires_close_date off it, or nil when the status did
  # not resolve -- in which case the date rules stay quiet rather than piling
  # derived errors on top of the real one.
  def validate_status(attrs, status_index, errors)
    value = attrs[:status]
    if value.nil?
      errors << error(pointer(:status), 'is required')
      return nil
    end
    unless value.is_a?(String)
      errors << error(pointer(:status), 'must be a string')
      return nil
    end

    row = status_index[value]
    if row.nil?
      known = status_index.reject { |_, s| s[:retired_at] }.keys.sort.join(', ')
      errors << error(pointer(:status), "is not a known status (expected one of: #{known})")
      return nil
    end

    if row[:retired_at]
      errors << error(pointer(:status), 'refers to a retired status, which may not be newly assigned')
      return nil
    end

    row
  end

  def validate_capacity(attrs, errors)
    value = attrs[:capacity]
    return errors << error(pointer(:capacity), 'is required') if value.nil?

    # true.is_a?(Integer) is false, so booleans fall out here along with floats
    # and numeric strings. 40.0 is rejected rather than truncated: a client that
    # sends a float has a different mental model of the field, and rounding it
    # silently hides that.
    unless value.is_a?(Integer)
      return errors << error(pointer(:capacity), 'must be a whole number, not a decimal or a string')
    end

    return if CAPACITY_RANGE.cover?(value)

    errors << error(pointer(:capacity), 'must be between 0 and 10000')
  end

  def validate_time_zone(attrs, errors)
    value = attrs[:time_zone]
    return errors << error(pointer(:time_zone), 'is required') if value.nil?
    return errors << error(pointer(:time_zone), 'must be a string') unless value.is_a?(String)

    if value.match?(UTC_OFFSET_RE)
      return errors << error(pointer(:time_zone),
                             'must be an IANA time zone name such as America/Chicago, not a UTC offset')
    end

    if value.match?(ABBREVIATION_RE) && !ABBREVIATION_EXCEPTIONS.include?(value)
      return errors << error(pointer(:time_zone),
                             'must be an IANA time zone name such as America/Chicago, not a time zone abbreviation')
    end

    return if time_zones.key?(value)

    errors << error(pointer(:time_zone), 'is not a time zone in the system tz database')
  end

  def validate_address(attrs, errors)
    %i[addr_line1 addr_locality addr_region addr_postal_code].each do |key|
      required_text(attrs, key, errors)
    end
    optional_text(attrs, :addr_line2, errors)
    optional_text(attrs, :cost_center, errors)

    country = attrs[:addr_country]
    if !country.nil? && !(country.is_a?(String) && country.match?(COUNTRY_RE))
      errors << error(pointer(:addr_country), 'must be a two-letter upper-case ISO 3166-1 alpha-2 country code')
    end

    # Mirrors the schema's `addr_country <> 'US' OR regexp_matches(...)`. Only
    # US postal codes have a shape worth asserting; every other country's rules
    # differ enough that a wrong pattern would reject valid addresses.
    postal = attrs[:addr_postal_code]
    return unless (country || DEFAULT_COUNTRY) == DEFAULT_COUNTRY
    return unless postal.is_a?(String) && !postal.strip.empty?
    return if postal.match?(US_POSTAL_RE)

    errors << error(pointer(:addr_postal_code), 'must be a US ZIP code, either 12345 or 12345-6789')
  end

  def validate_contact(attrs, errors)
    phone = attrs[:phone]
    if phone.nil?
      errors << error(pointer(:phone), 'is required')
    elsif !(phone.is_a?(String) && phone.match?(E164_RE))
      errors << error(pointer(:phone), 'must be an E.164 number such as +15125550101, with no spaces or punctuation')
    end

    fax = attrs[:fax]
    unless fax.nil? || (fax.is_a?(String) && fax.match?(E164_RE))
      errors << error(pointer(:fax), 'must be an E.164 number such as +15125550101, with no spaces or punctuation')
    end

    email = attrs[:email]
    return if email.nil?
    return if email.is_a?(String) && email.length <= EMAIL_MAX && email.match?(EMAIL_RE)

    errors << error(pointer(:email), "must be an address of the form local@domain, at most #{EMAIL_MAX} characters")
  end

  def validate_npi(attrs, errors)
    value = attrs[:npi]
    return if value.nil?

    unless value.is_a?(String) && value.match?(NPI_RE)
      return errors << error(pointer(:npi), 'must be exactly 10 digits')
    end

    return if luhn_valid?("80840#{value}")

    errors << error(pointer(:npi), 'failed its check digit: the tenth digit is not the Luhn check digit for this NPI')
  end

  def validate_coordinates(attrs, errors)
    latitude = attrs[:latitude]
    longitude = attrs[:longitude]

    latitude_ok = coordinate(attrs, :latitude, -90.0, 90.0, errors)
    longitude_ok = coordinate(attrs, :longitude, -180.0, 180.0, errors)

    # Mirrors the schema's `(latitude IS NULL) = (longitude IS NULL)`. Half a
    # coordinate is worse than none, because it still renders on a map -- in the
    # Gulf of Guinea.
    return unless latitude_ok && longitude_ok
    return if latitude.nil? == longitude.nil?

    missing = latitude.nil? ? :latitude : :longitude
    errors << error(pointer(missing), 'must be given: latitude and longitude are both required or both omitted')
  end

  # Returns false when the value itself was wrong, so the pairing rule above can
  # stay quiet rather than adding a second error about the same field.
  def coordinate(attrs, key, low, high, errors)
    value = attrs[key]
    return true if value.nil?

    # Numeric excludes true/false and strings; Rational and BigDecimal would
    # pass, which is harmless since coerce widens to Float.
    unless value.is_a?(Numeric) && !value.is_a?(Complex)
      errors << error(pointer(key), 'must be a number')
      return false
    end

    return true if value.to_f.between?(low, high)

    errors << error(pointer(key), "must be between #{low.to_i} and #{high.to_i}")
    false
  end

  def validate_hours(attrs, errors)
    value = attrs[:hours]
    return if value.nil?
    return errors << error(pointer(:hours), 'must be an array of {day, opens, closes} objects') unless value.is_a?(Array)

    # Bounded before the walk, not during it. An over-long array is invalid as
    # an array, so describing each of its elements would answer a large request
    # with a larger response and tell the client nothing it can act on.
    if value.length > HOURS_MAX
      return errors << error(pointer(:hours), "must contain at most #{HOURS_MAX} entries, one per day of the week")
    end

    seen_days = {}
    value.each_with_index do |raw_entry, index|
      unless raw_entry.is_a?(Hash)
        errors << error(pointer(:hours, index), 'must be an object with day, opens and closes')
        next
      end

      # Callers symbolize only the top level of the request body, so everything
      # nested inside `hours` still carries the string keys JSON.parse produced.
      # Normalizing here is what lets the rest of this method index by symbol
      # without caring which side of that boundary the hash came from.
      entry = raw_entry.to_h { |k, v| [k.to_sym, v] }

      entry.each_key do |key|
        errors << error(pointer(:hours, index, key), 'is not a known field') unless HOURS_MEMBERS.include?(key)
      end

      validate_hours_day(entry, index, seen_days, errors)
      opens = validate_clock(entry, index, :opens, errors)
      closes = validate_clock(entry, index, :closes, errors)

      # Zero-padded HH:MM compares correctly as a string, so no parsing is
      # needed. The consequence is that a shift crossing midnight cannot be
      # expressed; a clinic open past midnight needs a second representation,
      # and inventing one before anybody asks would be guessing.
      next unless opens && closes && closes <= opens

      errors << error(pointer(:hours, index, :closes), 'must be after opens')
    end
  end

  def validate_hours_day(entry, index, seen_days, errors)
    day = entry[:day]
    unless DAYS.include?(day)
      errors << error(pointer(:hours, index, :day), "must be one of: #{DAYS.join(', ')}")
      return
    end

    if seen_days.key?(day)
      errors << error(pointer(:hours, index, :day), 'appears more than once; each day may be listed only once')
      return
    end

    seen_days[day] = index
  end

  def validate_clock(entry, index, key, errors)
    value = entry[key]
    if value.nil?
      errors << error(pointer(:hours, index, key), 'is required')
      return nil
    end

    return value if value.is_a?(String) && value.match?(CLOCK_RE)

    errors << error(pointer(:hours, index, key), 'must be a 24-hour local wall-clock time, zero padded, as in 08:00')
    nil
  end

  def validate_dates(attrs, status, errors)
    opened_on = iso_date(attrs, :opened_on, errors)
    closed_on = iso_date(attrs, :closed_on, errors)

    if opened_on && closed_on && closed_on < opened_on
      errors << error(pointer(:closed_on), 'must be on or after opened_on')
    end

    # The rules the schema gave up when it moved them into clinic_statuses as
    # data. v_clinic_integrity catches violations after the fact; this is what
    # stops them being written in the first place.
    return if status.nil?

    if status[:requires_open_date] && attrs[:opened_on].nil?
      errors << error(pointer(:opened_on), "is required when status is #{status[:code]}")
    end

    return unless status[:requires_close_date] && attrs[:closed_on].nil?

    errors << error(pointer(:closed_on), "is required when status is #{status[:code]}")
  end

  # Returns a Date, or nil when absent or malformed. Date.strptime alone would
  # accept '2026-3-1'; the regex pins the width, and strptime then rejects
  # 2026-02-30, which no regex can.
  def iso_date(attrs, key, errors)
    value = attrs[key]
    return nil if value.nil?

    if value.is_a?(String) && value.match?(ISO_DATE_RE)
      begin
        return Date.strptime(value, '%Y-%m-%d')
      rescue Date::Error
        # Falls through to the shared message: a well-shaped non-date such as
        # 2026-02-30 is the same client mistake as a badly shaped one.
      end
    end

    errors << error(pointer(key), 'must be an ISO 8601 calendar date, as in 2026-03-01')
    nil
  end

  def required_text(attrs, key, errors)
    value = attrs[key]
    return errors << error(pointer(key), 'is required') if value.nil?
    return errors << error(pointer(key), 'must be a string') unless value.is_a?(String)
    return unless value.strip.empty?

    errors << error(pointer(key), 'must not be blank')
  end

  # Absent and explicitly null mean the same thing: no value. A blank string
  # does not -- it is a client sending whitespace where it meant nothing, and
  # storing it would make "" and NULL two spellings of the same state.
  def optional_text(attrs, key, errors)
    value = attrs[key]
    return if value.nil?
    return errors << error(pointer(key), 'must be a string') unless value.is_a?(String)
    return unless value.strip.empty?

    errors << error(pointer(key), 'must not be blank; omit it or send null instead')
  end

  # ---------------------------------------------------------------------------
  # NPI check digit
  # ---------------------------------------------------------------------------

  # The NPI check digit is a standard Luhn computed over the number prefixed
  # with 80840 -- the ISO 7812 issuer identifier assigned to the NPPES. The
  # migration keeps this in Ruby because expressing Luhn as a DuckDB CHECK would
  # be unreadable, which means this is the only thing standing between a typo
  # and a claim rejected months later.
  def luhn_valid?(digits)
    sum = 0
    digits.reverse.each_char.with_index do |char, index|
      value = char.ord - 48
      if index.odd?
        value *= 2
        value -= 9 if value > 9
      end
      sum += value
    end
    (sum % 10).zero?
  end

  # ---------------------------------------------------------------------------
  # Time zones
  # ---------------------------------------------------------------------------

  # Read from the system tz database rather than matched against a pattern.
  # A regex can only say a string is shaped like a zone name, and
  # 'America/Chicaco' is shaped exactly like one. Ruby 4.0 has no bundled zone
  # lookup -- Time.new(in:) takes offsets and rejects names, and tzinfo is not a
  # dependency here -- so the compiled zone files are the authority. Reading the
  # TZif magic instead of filtering by filename means the set is exactly the
  # zones this container can actually resolve, and nothing else.
  def time_zones
    @time_zones ||= load_time_zones
  end

  def load_time_zones
    unless File.directory?(TZ_DIR)
      raise "no tz database at #{TZ_DIR}: install tzdata or set TZDIR"
    end

    zones = Dir.glob('**/*', base: TZ_DIR).reject do |name|
      TZ_EXCLUDED_NAMES.include?(name) || name.start_with?(*TZ_EXCLUDED_PREFIXES)
    end

    zones.each_with_object({}) do |name, index|
      path = File.join(TZ_DIR, name)
      index[name] = true if File.file?(path) && File.read(path, 4, mode: 'rb') == 'TZif'
    end.freeze
  end

  # ---------------------------------------------------------------------------
  # coerce
  # ---------------------------------------------------------------------------

  # Validated request body in, one key per Store::CLINIC_COLUMNS out.
  #
  # Every column gets an explicit key, including nil for absent optionals: the
  # store does no defaulting, so a missing key there would become a column the
  # INSERT never mentions and a database default Ruby never sees.
  #
  # `id` is a parameter with a generated default rather than an unconditional
  # SecureRandom call so this stays a pure function under test. UUIDv7 is
  # time-ordered, which is what makes `WHERE id > ?` a valid pagination cursor.
  def coerce(attrs, now:, id: SecureRandom.uuid_v7)
    {
      id: id,
      name: trim(attrs[:name]),
      status: attrs[:status],
      npi: attrs[:npi],
      cost_center: trim(attrs[:cost_center]),
      capacity: attrs[:capacity],
      time_zone: attrs[:time_zone],
      addr_line1: trim(attrs[:addr_line1]),
      addr_line2: trim(attrs[:addr_line2]),
      addr_locality: trim(attrs[:addr_locality]),
      addr_region: trim(attrs[:addr_region]),
      addr_postal_code: trim(attrs[:addr_postal_code]),
      addr_country: attrs[:addr_country] || DEFAULT_COUNTRY,
      # Widened to Float because the column is DOUBLE; an Integer 30 and a Float
      # 30.0 must not read back as different types depending on what was sent.
      latitude: attrs[:latitude]&.to_f,
      longitude: attrs[:longitude]&.to_f,
      phone: attrs[:phone],
      fax: attrs[:fax],
      email: attrs[:email],
      hours: JSON.generate(attrs[:hours] || []),
      # Never taken from the request. A create leaves the clinic unplaced, and
      # the move route is what puts it somewhere.
      org_unit_id: nil,
      opened_on: to_date(attrs[:opened_on]),
      closed_on: to_date(attrs[:closed_on]),
      created_at: now,
      updated_at: now,
      # replace_clinic increments the stored version and never assigns this, so
      # it only ever reaches the database on an INSERT.
      version: 1
    }
  end

  # Validation measures the trimmed value, so storing the untrimmed one would
  # mean the row that passed a 200-character rule is 204 characters long.
  def trim(value) = value.is_a?(String) ? value.strip : value

  def to_date(value) = value.nil? ? nil : Date.strptime(value, '%Y-%m-%d')

  # ---------------------------------------------------------------------------
  # render
  # ---------------------------------------------------------------------------

  # A stored row out, a hash ready for JSON.generate in.
  #
  # Nulls are kept rather than omitted. The key set is then the same on every
  # response, so a client can tell "this field has no value" from "this server
  # does not have this field", and a GET body can be edited and sent straight
  # back as a PUT without the absent keys silently changing meaning.
  def render(row)
    {
      'id' => row[:id],
      'name' => row[:name],
      'status' => row[:status],
      'npi' => row[:npi],
      'cost_center' => row[:cost_center],
      'capacity' => row[:capacity],
      'time_zone' => row[:time_zone],
      'addr_line1' => row[:addr_line1],
      'addr_line2' => row[:addr_line2],
      'addr_locality' => row[:addr_locality],
      'addr_region' => row[:addr_region],
      'addr_postal_code' => row[:addr_postal_code],
      'addr_country' => row[:addr_country],
      'latitude' => row[:latitude],
      'longitude' => row[:longitude],
      'phone' => row[:phone],
      'fax' => row[:fax],
      'email' => row[:email],
      'hours' => row[:hours].nil? ? [] : JSON.parse(row[:hours]),
      'opened_on' => render_date(row[:opened_on]),
      'closed_on' => render_date(row[:closed_on]),
      # Readable, never writable: a clinic is placed in the tree by its own
      # route, which records the placement the assignment is derived from.
      'org_unit_id' => row[:org_unit_id],
      'created_at' => render_time(row[:created_at]),
      'updated_at' => render_time(row[:updated_at]),
      # The concurrency token is part of the public contract: it is what a
      # client puts in If-Match on the next write.
      'version' => row[:version]
    }
  end

  def render_date(value) = value&.strftime('%Y-%m-%d')

  # RFC 3339 in UTC with a Z, seconds resolution. One spelling of an instant, so
  # nobody has to decide whether +00:00 and Z compare equal.
  def render_time(value) = value&.getutc&.strftime('%Y-%m-%dT%H:%M:%SZ')

  # ---------------------------------------------------------------------------
  # merge_patch
  # ---------------------------------------------------------------------------

  # RFC 7396 JSON Merge Patch, transcribed from the pseudocode in section 2.
  #
  # General and recursive on purpose: the alternative -- a per-field switch --
  # is a rule set that drifts from the RFC the first time a nested field is
  # added, and PATCH would then quietly mean something different from what the
  # media type promises.
  #
  # The consequence worth knowing: arrays are values, never merged. `hours` is
  # an array, so a patch touching it replaces the whole week. There is no way to
  # amend Tuesday alone, and that is the media type's semantics, not an
  # oversight.
  #
  # Returns new objects; the inputs are never mutated.
  def merge_patch(document, patch)
    return patch unless patch.is_a?(Hash)

    target = document.is_a?(Hash) ? document.dup : {}

    patch.each do |key, value|
      if value.nil?
        # Null deletes. This is why a merge patch cannot set a member to null,
        # and why the merged document handed to validate never contains one.
        target.delete(key)
      else
        target[key] = merge_patch(target[key], value)
      end
    end

    target
  end

  # ---------------------------------------------------------------------------

  def error(pointer, detail) = { pointer: pointer, detail: detail }

  # RFC 6901. The escaping matters because the segments include client-supplied
  # key names, and a key containing a slash would otherwise produce a pointer
  # naming a different -- possibly real -- field.
  def pointer(*segments)
    segments.map { |segment| "/#{segment.to_s.gsub('~', '~0').gsub('/', '~1')}" }.join
  end
end
