# ABOUTME: Integration tests for per-client rate limiting over the real app and real Redis.
# ABOUTME: Covers the refusal, the advisory response fields, the keying, and the health exemption.

# frozen_string_literal: true

require_relative '../test_helper'

# The problem namespace is built from a constant on the application, so it has
# to be loaded before the assertions below read one.
require File.join(TestSupport::ROOT, 'api.rb')

# SEC-4. Nothing bounded how fast one unauthenticated client could ask, so a
# single caller could occupy all five Puma threads indefinitely.
#
# The limit is read from the environment on every request, which is what lets
# these tests drive the refusal in four requests rather than six hundred. That
# is the production code path, not a test hook: the same variable is how an
# operator changes the limit.
class RateLimitTest < APITest
  LIMIT = 3

  def setup
    super
    require_redis!
    @original = ENV['RATE_LIMIT_MAX']
    ENV['RATE_LIMIT_MAX'] = LIMIT.to_s
  end

  def teardown
    @original ? ENV['RATE_LIMIT_MAX'] = @original : ENV.delete('RATE_LIMIT_MAX')
    super
  end

  # A public address, so the request looks like one arriving through Caddy
  # rather than one from inside the container network.
  def get_as(address, path = '/v1/clinics')
    get path, {}, 'REMOTE_ADDR' => '10.0.0.2', 'HTTP_X_FORWARDED_FOR' => address
  end

  def test_requests_within_the_quota_are_served
    LIMIT.times do |i|
      get_as('198.51.100.7')

      assert_equal 200, last_response.status, "request #{i + 1} of #{LIMIT}"
    end
  end

  # RFC 6585 section 4.
  def test_the_request_after_the_quota_is_refused_with_429
    (LIMIT + 1).times { get_as('198.51.100.8') }

    assert_equal 429, last_response.status
    assert_equal 'application/problem+json', last_response.headers['content-type']
    assert_equal "#{API::BASE_URL}/problems/too-many-requests", json_body['type']
    assert_equal 429, json_body['status']
  end

  # RFC 9110 section 10.2.3. delay-seconds, not a date: a date form makes the
  # answer depend on whose clock is right.
  def test_the_refusal_carries_retry_after_in_seconds
    (LIMIT + 1).times { get_as('198.51.100.9') }

    assert_equal 429, last_response.status
    assert_match(/\A[0-9]+\z/, last_response.headers['retry-after'].to_s)
    assert_operator Integer(last_response.headers['retry-after']), :>, 0
  end

  # draft-ietf-httpapi-ratelimit-headers-11 sections 3 and 4. Advisory fields
  # from an Internet-Draft, so they are asserted for shape, not treated as a
  # contract a client may rely on.
  def test_every_response_advertises_the_policy_and_the_remaining_quota
    get_as('198.51.100.10')

    assert_equal 200, last_response.status
    assert_equal %("default";q=#{LIMIT};w=60), last_response.headers['ratelimit-policy']
    assert_match(/\A"default";r=#{LIMIT - 1};t=[0-9]+\z/, last_response.headers['ratelimit'].to_s)
  end

  def test_the_remaining_quota_counts_down_and_stops_at_zero
    remaining = (LIMIT + 1).times.map do
      get_as('198.51.100.11')
      last_response.headers['ratelimit'][/r=(\d+)/, 1].to_i
    end

    # Two left, then one, then none -- and the refused fourth request reports
    # none rather than a negative number, because a client cannot owe quota.
    assert_equal [2, 1, 0, 0], remaining
  end

  # A probe that gets a 429 is read as an unhealthy container and the
  # orchestrator kills it, so a burst of client traffic would take the service
  # down by exactly the route the limiter exists to prevent.
  def test_health_endpoints_are_never_refused
    (LIMIT * 5).times { get_as('198.51.100.12', '/health/live') }

    assert_equal 200, last_response.status

    (LIMIT * 5).times { get_as('198.51.100.12', '/health/ready') }

    assert_equal 200, last_response.status
  end

  # Exhausting one client's quota must not spend anybody else's.
  def test_the_quota_is_per_client_not_global
    (LIMIT + 1).times { get_as('198.51.100.13') }
    assert_equal 429, last_response.status

    get_as('198.51.100.14')
    assert_equal 200, last_response.status
  end

  # RFC 7239 section 8.1: the forwarded chain is client-supplied text. A client
  # that invents entries must not be able to mint itself a fresh quota, so the
  # only entry that counts is the one our own proxy appended -- the rightmost.
  def test_a_client_supplied_forwarded_chain_does_not_buy_a_fresh_quota
    (LIMIT + 1).times do |i|
      get '/v1/clinics', {}, 'REMOTE_ADDR' => '10.0.0.2',
                             'HTTP_X_FORWARDED_FOR' => "203.0.113.#{i}, 198.51.100.15"
    end

    assert_equal 429, last_response.status
  end
end
