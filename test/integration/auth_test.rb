# ABOUTME: Tests sign-in, session cookies, authorization and enumeration resistance over HTTP.
# ABOUTME: Drives the real app with real DuckDB and real Redis; nothing is faked.

# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../lib/identity'
require_relative '../../lib/session'

module AuthFixtures
  PASSWORD = 'correct horse battery staple'

  # These tests ARE the authentication tests, so they start anonymous and open
  # every session they use explicitly.
  def authenticate_by_default? = false

  def provision!(role: 'coordinator', email: nil, password: PASSWORD, active: true)
    email ||= "#{role}@crescendoaba.example"
    user = Identity.create(email: email, full_name: "Test #{role.capitalize}",
                           role: role, password: password)
    Identity.deactivate(user[:id]) unless active
    user
  end

  def sign_in!(email:, password: PASSWORD)
    post_json '/v1/auth/session', { 'email' => email, 'password' => password }
  end

  def sign_in_as!(role)
    user = provision!(role: role)
    sign_in!(email: user[:email])
    raise "sign-in fixture failed: #{last_response.status} #{last_response.body}" unless last_response.status == 201

    user
  end

  def session_cookie
    # Rack::Test keeps the jar, so this is only for asserting on the Set-Cookie
    # itself rather than for making the next request work.
    last_response.headers['set-cookie'].to_s
  end
end

class SignInTest < APITest
  include AuthFixtures

  def setup
    super
    Session.with_redis(&:flushdb) if TestSupport.redis_available?
  end

  def test_valid_credentials_start_a_session
    require_redis!
    provision!(role: 'coordinator')

    sign_in!(email: 'coordinator@crescendoaba.example')

    assert_equal 201, last_response.status
    assert_equal 'coordinator@crescendoaba.example', json_body['email']
    assert_equal 'coordinator', json_body['role']
  end

  # The whole point of the httpOnly cookie is that script cannot reach it. If
  # any of these attributes goes missing the credential becomes stealable.
  def test_the_session_cookie_is_locked_down
    require_redis!
    provision!

    sign_in!(email: 'coordinator@crescendoaba.example')
    cookie = session_cookie

    assert_includes cookie, Session::COOKIE_NAME
    assert_match(/httponly/i, cookie, 'JavaScript must not be able to read the session')
    assert_match(/secure/i, cookie, 'the cookie must never travel in cleartext')
    assert_match(/samesite=lax/i, cookie, 'SameSite=Lax is half the CSRF defence')
    assert_match(%r{path=/}i, cookie)
  end

  def test_the_raw_session_token_is_not_the_redis_key
    require_redis!
    provision!
    sign_in!(email: 'coordinator@crescendoaba.example')

    token = session_cookie[/#{Session::COOKIE_NAME}=([^;]+)/, 1]
    refute_nil token
    assert_nil Session.with_redis { |r| r.get("session:v1:#{token}") },
               'the token must be hashed before it becomes a key'
  end

  # `must_change_password` is a legitimate member, so this looks for the hash
  # itself rather than for the word.
  def test_the_response_never_carries_the_password_hash
    require_redis!
    provision!
    sign_in!(email: 'coordinator@crescendoaba.example')

    refute_includes last_response.body, 'scrypt'
    refute_includes last_response.body, 'password_hash'
    refute_includes last_response.body, PASSWORD
  end

  # The other half of the contract the web client reads. A client that had to
  # guess whether the user arrives flat or wrapped guessed wrong once, and the
  # only reason that was survivable is that the shape is pinned on both sides.
  def test_the_user_is_sent_flat_not_wrapped_in_an_envelope
    require_redis!
    provision!

    sign_in!(email: 'coordinator@crescendoaba.example')

    refute json_body.key?('user'), 'a member resource is not enveloped; only collections carry `data`'
    assert_equal %w[capabilities email full_name id last_sign_in_at must_change_password role role_label],
                 json_body.keys.sort
  end

  def test_capabilities_travel_with_the_user
    require_redis!
    provision!(role: 'viewer')
    sign_in!(email: 'viewer@crescendoaba.example')

    capabilities = json_body['capabilities']
    assert_equal true, capabilities['can_read_clinics']
    assert_equal false, capabilities['can_write_clinics']
    assert_equal false, capabilities['can_manage_users']
  end

  # ---------------------------------------------------------------------------
  # Failure paths
  # ---------------------------------------------------------------------------

  def test_a_wrong_password_is_refused
    require_redis!
    provision!

    sign_in!(email: 'coordinator@crescendoaba.example', password: 'wrong')

    assert_equal 401, last_response.status
    assert_equal 'application/problem+json', last_response.headers['content-type']
  end

  # An error that distinguishes "no such account" from "wrong password" turns
  # the sign-in form into a directory of who works at this organisation.
  def test_every_failure_reads_identically
    require_redis!
    provision!

    sign_in!(email: 'coordinator@crescendoaba.example', password: 'wrong')
    wrong_password = json_body

    sign_in!(email: 'nobody@crescendoaba.example', password: 'wrong')
    unknown_account = json_body

    assert_equal wrong_password['type'], unknown_account['type']
    assert_equal wrong_password['detail'], unknown_account['detail']
    assert_equal wrong_password['status'], unknown_account['status']
  end

  def test_a_deactivated_account_is_refused_identically
    require_redis!
    provision!(active: false)

    sign_in!(email: 'coordinator@crescendoaba.example')

    assert_equal 401, last_response.status
    refute_match(/deactivat|disabled|inactive/i, last_response.body,
                 'the reason must not leak; it belongs in the log, not the response')
  end

  def test_a_failed_sign_in_sets_no_cookie
    require_redis!
    provision!

    sign_in!(email: 'coordinator@crescendoaba.example', password: 'wrong')
    refute_match(/#{Session::COOKIE_NAME}=\S/, session_cookie)
  end

  def test_a_malformed_body_is_rejected
    require_redis!
    post '/v1/auth/session', 'not json', 'CONTENT_TYPE' => 'application/json'
    assert_equal 400, last_response.status
  end

  def test_missing_fields_are_rejected
    require_redis!
    post_json '/v1/auth/session', { 'email' => 'someone@crescendoaba.example' }
    assert_includes [400, 401, 422], last_response.status
  end

  # A cross-site HTML form cannot set this content type, which is half of why
  # the API needs no CSRF token.
  def test_a_form_encoded_sign_in_is_rejected
    require_redis!
    provision!

    post '/v1/auth/session',
         'email=coordinator@crescendoaba.example&password=x',
         'CONTENT_TYPE' => 'application/x-www-form-urlencoded'

    assert_equal 415, last_response.status
  end
end

class SessionLifecycleTest < APITest
  include AuthFixtures

  def setup
    super
    Session.with_redis(&:flushdb) if TestSupport.redis_available?
  end

  def test_me_returns_the_signed_in_user
    require_redis!
    sign_in_as!('clinician')

    get '/v1/me'
    assert_equal 200, last_response.status
    assert_equal 'clinician', json_body['role']
    assert_equal true, json_body['capabilities']['can_read_phi']
  end

  def test_me_is_401_without_a_session
    get '/v1/me'
    assert_equal 401, last_response.status
    assert_equal 'application/problem+json', last_response.headers['content-type']
  end

  def test_me_is_never_cached
    require_redis!
    sign_in_as!('viewer')

    get '/v1/me'
    assert_equal 'no-store', last_response.headers['cache-control'],
                 'a shared cache must never hold one user profile for another'
  end

  def test_sign_out_ends_the_session
    require_redis!
    sign_in_as!('coordinator')

    delete '/v1/auth/session'
    assert_equal 204, last_response.status

    get '/v1/me'
    assert_equal 401, last_response.status, 'the session must be dead server-side, not just cleared client-side'
  end

  def test_sign_out_is_safe_without_a_session
    delete '/v1/auth/session'
    assert_equal 204, last_response.status
  end

  # A token planted before authentication must not survive it.
  def test_signing_in_rotates_the_session_identifier
    require_redis!
    user = provision!

    sign_in!(email: user[:email])
    first = session_cookie[/#{Session::COOKIE_NAME}=([^;]+)/, 1]

    sign_in!(email: user[:email])
    second = session_cookie[/#{Session::COOKIE_NAME}=([^;]+)/, 1]

    refute_equal first, second
    assert_nil Session.resolve(first), 'the previous token must be revoked, not merely replaced'
  end

  def test_a_forged_cookie_is_not_a_session
    require_redis!
    set_cookie "#{Session::COOKIE_NAME}=completely-made-up"

    get '/v1/me'
    assert_equal 401, last_response.status
  end

  # Deactivation has to bite immediately. This is the reason the session is an
  # opaque server-side record rather than a self-contained token.
  def test_deactivating_an_account_ends_its_live_session
    require_redis!
    user = sign_in_as!('coordinator')

    get '/v1/me'
    assert_equal 200, last_response.status

    Identity.deactivate(user[:id])

    get '/v1/me'
    assert_equal 401, last_response.status, 'a deactivated user must lose access on the next request'
  end
end

class AuthorizationTest < APITest
  include AuthFixtures

  def setup
    super
    Session.with_redis(&:flushdb) if TestSupport.redis_available?
  end

  # ---------------------------------------------------------------------------
  # Nothing is readable without a session. This is SEC-1.
  # ---------------------------------------------------------------------------

  def test_clinic_routes_require_authentication
    [
      [:get,    '/v1/clinics'],
      [:get,    '/v1/clinics/01a00000-0000-7000-8000-00000000dead'],
      [:get,    '/v1/clinic-statuses']
    ].each do |method, path|
      send(method, path)
      assert_equal 401, last_response.status, "#{method.upcase} #{path} must require a session"
    end
  end

  def test_write_routes_require_authentication
    post_json '/v1/clinics', valid_clinic
    assert_equal 401, last_response.status

    header 'If-Match', '"1"'
    delete '/v1/clinics/01a00000-0000-7000-8000-00000000dead'
    assert_equal 401, last_response.status
  end

  # Health and discovery stay open: a probe cannot authenticate, and a service
  # description that requires credentials to read cannot be discovered.
  def test_health_and_discovery_remain_public
    ['/health/live', '/health/ready', '/openapi.json', '/.well-known/api-catalog'].each do |path|
      get path
      refute_equal 401, last_response.status, "#{path} must stay reachable without a session"
    end
  end

  # ---------------------------------------------------------------------------
  # Capability gating
  # ---------------------------------------------------------------------------

  def test_a_viewer_can_read_but_not_write
    require_redis!
    sign_in_as!('viewer')

    get '/v1/clinics'
    assert_equal 200, last_response.status

    post_json '/v1/clinics', valid_clinic
    assert_equal 403, last_response.status
    assert_equal 'application/problem+json', last_response.headers['content-type']
  end

  def test_a_coordinator_can_write_but_not_delete
    require_redis!
    sign_in_as!('coordinator')

    post_json '/v1/clinics', valid_clinic
    assert_equal 201, last_response.status
    id = json_body['id']
    etag = last_response.headers['etag']

    header 'If-Match', etag
    patch_merge "/v1/clinics/#{id}", { 'capacity' => 30 }
    assert_equal 200, last_response.status

    header 'If-Match', last_response.headers['etag']
    delete "/v1/clinics/#{id}"
    assert_equal 403, last_response.status, 'deleting a clinic is an administrator action'
  end

  def test_an_administrator_can_delete
    require_redis!
    sign_in_as!('administrator')

    post_json '/v1/clinics', valid_clinic
    assert_equal 201, last_response.status

    header 'If-Match', last_response.headers['etag']
    delete "/v1/clinics/#{json_body['id']}"
    assert_equal 204, last_response.status
  end

  # 403 is not 401. Retrying with different credentials fixes one and not the
  # other, and a client that cannot tell them apart loops.
  def test_forbidden_is_distinct_from_unauthenticated
    require_redis!
    sign_in_as!('viewer')

    post_json '/v1/clinics', valid_clinic
    assert_equal 403, last_response.status
    assert_includes json_body['type'], 'forbidden'
  end

  # Authorization is checked before the body is validated. Otherwise the error
  # messages tell an unauthorised caller about the schema they cannot use.
  def test_authorization_precedes_validation
    require_redis!
    sign_in_as!('viewer')

    post_json '/v1/clinics', { 'name' => '' }
    assert_equal 403, last_response.status, 'a viewer must not receive validation feedback'
  end
end

class AuthenticatedCachingTest < APITest
  include AuthFixtures

  def setup
    super
    Session.with_redis(&:flushdb) if TestSupport.redis_available?
  end

  # SEC-6. Responses that vary by credentials must never be stored by a shared
  # cache. `public, max-age` on a per-user response is a cross-tenant leak
  # through any intermediary.
  def test_no_authenticated_response_is_publicly_cacheable
    require_redis!
    sign_in_as!('coordinator')

    ['/v1/me', '/v1/clinics', '/v1/clinic-statuses'].each do |path|
      get path
      cache_control = last_response.headers['cache-control'].to_s
      refute_includes cache_control, 'public', "#{path} must not be publicly cacheable once it requires a session"
    end
  end
end
