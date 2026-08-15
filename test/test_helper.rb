# ABOUTME: Shared test setup -- a real migrated DuckDB per run and a Rack test client.
# ABOUTME: There is no mock layer here; every test drives the real app and real storage.

# frozen_string_literal: true

require 'fileutils'
require 'tmpdir'

# The database path has to be decided before anything requires lib/store.rb,
# because Store memoizes its handle on first use. Setting it here, at the top of
# the only file every test requires, is what keeps a test run from touching the
# development database.
ENV['RACK_ENV'] ||= 'test'
ENV['DUCKDB_PATH'] ||= File.join(Dir.mktmpdir('crescendo-test'), 'test.duckdb')
# Set unconditionally: the container image ships an API_BASE_URL default, and
# tests assert on the absolute URLs in Location and Link headers, so they have
# to own that input rather than inherit whatever the environment says.
ENV['API_BASE_URL'] = 'https://api.crescendoaba.com'
ENV['MIGRATE_DIR'] ||= File.expand_path('../db/migrations', __dir__)

require 'minitest/autorun'

module TestSupport
  ROOT = File.expand_path('..', __dir__)

  module_function

  # Builds the schema by running the real migrator against the scratch database,
  # rather than by executing the SQL directly. A test suite that builds its
  # schema a second way stops being evidence that migrations work.
  def migrate!
    return if @migrated

    require File.join(ROOT, 'migrator.rb')
    silence_output { Migrator.up }
    @migrated = true
  end

  # Between tests, not between runs: the schema is expensive to rebuild and the
  # rows are not. Order matters -- clinics holds the foreign key.
  def truncate_clinics!
    require File.join(ROOT, 'lib', 'store.rb')
    Store.with { |con| con.query('DELETE FROM clinics') }
  end

  def truncate_users!
    require File.join(ROOT, 'lib', 'store.rb')
    Store.with { |con| con.query('DELETE FROM users') }
  end

  def redis_available?
    return @redis_available unless @redis_available.nil?

    require File.join(ROOT, 'lib', 'idempotency.rb')
    @redis_available = Idempotency.healthy?
  end

  def silence_output
    original = $stdout
    $stdout = StringIO.new
    yield
  ensure
    $stdout = original
  end
end

require 'stringio'
TestSupport.migrate!

# Base class for tests that exercise storage but not HTTP.
class StorageTest < Minitest::Test
  def setup
    super
    TestSupport.truncate_clinics!
  end
end

# Base class for tests that drive the real Rack application in-process.
class APITest < Minitest::Test
  require 'rack/test'
  include Rack::Test::Methods

  # Required eagerly: setup provisions a user before the first request, which is
  # what would otherwise load the app and these along with it.
  require File.join(TestSupport::ROOT, 'lib', 'identity.rb')
  require File.join(TestSupport::ROOT, 'lib', 'session.rb')

  def setup
    super
    TestSupport.truncate_clinics!
    TestSupport.truncate_users!
    if TestSupport.redis_available?
      Idempotency.with_redis(&:flushdb)
      Session.reset!
    end
    sign_in_default! if authenticate_by_default? && TestSupport.redis_available?
  end

  # Every route under /v1 requires a session. The overwhelming majority of these
  # tests are about clinic semantics rather than about authentication, so they
  # start signed in and go on testing their actual subject. A class whose
  # subject IS authentication overrides this and manages its own sessions.
  def authenticate_by_default? = true

  # An administrator, because these tests exercise every verb including DELETE.
  # Capability gating has its own tests; it is not what the rest of the suite is
  # trying to demonstrate.
  def sign_in_default!
    Identity.create(email: 'suite@crescendoaba.example', full_name: 'Suite Runner',
                    role: 'administrator', password: SUITE_PASSWORD)
    post_json '/v1/auth/session',
              { 'email' => 'suite@crescendoaba.example', 'password' => SUITE_PASSWORD }
    return if last_response.status == 201

    raise "suite sign-in failed: #{last_response.status} #{last_response.body}"
  end

  SUITE_PASSWORD = 'suite runner password'

  def app
    @app ||= begin
      require File.join(TestSupport::ROOT, 'api.rb')
      API.freeze.app
    end
  end

  # Redis is real infrastructure, not something to fake. A suite that quietly
  # passed without it would be reporting a green build for untested code, so
  # these tests skip loudly instead.
  def require_redis!
    skip 'Redis is not reachable -- run this suite with `bin/test` or `docker compose run`' unless TestSupport.redis_available?
  end

  # Every request is made over https.
  #
  # This is not cosmetic. The session cookie is marked Secure, and rack-test
  # models a real browser faithfully enough to silently refuse to send a Secure
  # cookie over http -- so without this, every authenticated test would fail
  # with a 401 that has nothing to do with the code under test. Verified: the
  # same request without HTTPS=on sends no Cookie header at all.
  %i[get post put patch delete head options].each do |verb|
    define_method(verb) do |uri, params = {}, env = {}, &block|
      super(uri, params, { 'HTTPS' => 'on' }.merge(env), &block)
    end
  end

  # `request` takes (uri, env) rather than (uri, params, env), and is how a test
  # reaches a verb Rack::Test has no helper for. It needs the same treatment or
  # those tests silently run anonymous.
  def request(uri, env = {}, &block)
    super(uri, { 'HTTPS' => 'on' }.merge(env), &block)
  end

  def json_body = JSON.parse(last_response.body)

  def post_json(path, payload, headers = {})
    post path, JSON.generate(payload), { 'CONTENT_TYPE' => 'application/json' }.merge(headers)
  end

  def put_json(path, payload, headers = {})
    put path, JSON.generate(payload), { 'CONTENT_TYPE' => 'application/json' }.merge(headers)
  end

  def patch_merge(path, payload, headers = {})
    patch path, JSON.generate(payload), { 'CONTENT_TYPE' => 'application/merge-patch+json' }.merge(headers)
  end

  # A valid clinic body, for tests whose subject is something other than
  # validation. Overrides are merged so a test can make exactly one field wrong.
  def valid_clinic(**overrides)
    {
      'name' => 'Cedar Park ABA Center',
      'status' => 'open',
      'capacity' => 48,
      'time_zone' => 'America/Chicago',
      'addr_line1' => '1400 Toro Grande Blvd',
      'addr_locality' => 'Cedar Park',
      'addr_region' => 'TX',
      'addr_postal_code' => '78613',
      'phone' => '+15125550142',
      'opened_on' => '2023-04-17'
    }.merge(overrides.transform_keys(&:to_s))
  end

  # Creates a clinic through the API and returns [id, etag]. Going through HTTP
  # rather than inserting directly keeps the fixture honest: if POST breaks,
  # every test that depends on a clinic existing breaks too, which is correct.
  def create_clinic!(**overrides)
    post_json('/v1/clinics', valid_clinic(**overrides))
    raise "fixture creation failed: #{last_response.status} #{last_response.body}" unless last_response.status == 201

    [JSON.parse(last_response.body)['id'], last_response.headers['etag']]
  end
end
