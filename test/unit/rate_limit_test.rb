# ABOUTME: Unit tests for the rate limiter's client identification and its response fields.
# ABOUTME: Pure logic only -- the counting itself is exercised against real Redis in integration.

# frozen_string_literal: true

$LOAD_PATH.unshift(File.expand_path('../..', __dir__))

require 'minitest/autorun'

require 'lib/rate_limit'

# Which hop of a forwarded chain identifies the client is the one decision in
# the limiter that an attacker gets to influence. Getting it wrong in one
# direction gives every client behind the proxy a shared quota; getting it wrong
# in the other lets any client mint itself a fresh one by inventing a header.
class RateLimitClientTest < Minitest::Test
  # 10.0.0.2 stands in for Caddy on the container network; 198.51.100.x and
  # 203.0.113.x are the RFC 5737 documentation ranges, so nothing here can
  # accidentally match a private network.
  PROXY = '10.0.0.2'

  def env(remote:, forwarded: nil)
    { 'REMOTE_ADDR' => remote }.tap do |e|
      e['HTTP_X_FORWARDED_FOR'] = forwarded if forwarded
    end
  end

  def teardown
    RateLimit.reset!
    super
  end

  # The peer is the only fact in the request. When it is not one of ours, the
  # chain it sent is decoration.
  def test_an_untrusted_peer_is_the_client_however_it_labels_itself
    assert_equal '198.51.100.7',
                 RateLimit.client_ip(env(remote: '198.51.100.7', forwarded: '203.0.113.1, 203.0.113.2'))
  end

  def test_a_trusted_peer_with_no_chain_is_the_client
    assert_equal PROXY, RateLimit.client_ip(env(remote: PROXY))
  end

  # One trusted hop: the rightmost entry is the address that hop saw.
  def test_behind_one_trusted_proxy_the_rightmost_entry_is_the_client
    assert_equal '198.51.100.7', RateLimit.client_ip(env(remote: PROXY, forwarded: '198.51.100.7'))
  end

  # RFC 7239 section 8.1. Everything left of what our proxy appended was written
  # by somebody we have no reason to believe.
  def test_a_forged_chain_is_ignored_because_our_proxy_appends_after_it
    forged = '203.0.113.99, 203.0.113.98, 198.51.100.7'

    assert_equal '198.51.100.7', RateLimit.client_ip(env(remote: PROXY, forwarded: forged))
  end

  # Two proxies of ours in front means two entries we wrote, so the walk has to
  # pass both. Nothing configures the hop count: an address that is itself a
  # trusted proxy is one we wrote.
  def test_the_walk_passes_every_hop_that_is_itself_a_trusted_proxy
    chain = '198.51.100.7, 10.0.0.9, 10.0.0.2'

    assert_equal '198.51.100.7', RateLimit.client_ip(env(remote: PROXY, forwarded: chain))
  end

  # A chain of nothing but our own addresses means the request never came from
  # outside; the peer is as far as the evidence goes.
  def test_a_chain_of_only_trusted_hops_falls_back_to_the_peer
    assert_equal PROXY, RateLimit.client_ip(env(remote: PROXY, forwarded: '10.0.0.9, 10.0.0.8'))
  end

  # A dual-stack listener reports an IPv4 peer in mapped form. It has to be
  # recognised as the private address it is, or the proxy stops being trusted
  # and every client shares one quota.
  def test_an_ipv4_mapped_peer_is_matched_against_ipv4_networks
    assert RateLimit.trusted?('::ffff:10.0.0.2')
    assert_equal '198.51.100.7',
                 RateLimit.client_ip(env(remote: '::ffff:10.0.0.2', forwarded: '198.51.100.7'))
  end

  # Text that is not an address is not trusted, so it stops the walk rather than
  # letting it continue into entries a client wrote.
  def test_a_chain_entry_that_is_not_an_address_stops_the_walk
    assert_equal 'not-an-address',
                 RateLimit.client_ip(env(remote: PROXY, forwarded: '198.51.100.7, not-an-address'))
  end

  def test_the_trusted_set_is_configurable
    ENV['TRUSTED_PROXY_CIDRS'] = '192.0.2.0/24'
    RateLimit.reset!

    refute RateLimit.trusted?(PROXY), 'the default private ranges must not survive an explicit override'
    assert RateLimit.trusted?('192.0.2.1')
  ensure
    ENV.delete('TRUSTED_PROXY_CIDRS')
  end

  def test_the_partition_is_derived_from_the_client_not_the_peer
    assert_equal 'ip:198.51.100.7',
                 RateLimit.partition(env(remote: PROXY, forwarded: '198.51.100.7'))
  end
end

# draft-ietf-httpapi-ratelimit-headers-11 sections 3 and 4. These are RFC 9651
# structured fields, so the quoting and the parameter names are the part a
# client's parser depends on.
class RateLimitFieldTest < Minitest::Test
  def teardown
    ENV.delete('RATE_LIMIT_MAX')
    ENV.delete('RATE_LIMIT_WINDOW')
    super
  end

  def test_the_policy_field_states_the_quota_and_the_window
    ENV['RATE_LIMIT_MAX'] = '100'
    ENV['RATE_LIMIT_WINDOW'] = '60'

    assert_equal '"default";q=100;w=60', RateLimit.policy_field
  end

  def test_the_ratelimit_field_states_what_is_left_and_when_it_returns
    decision = RateLimit::Decision.new(allowed: true, remaining: 42, reset_after: 17)

    assert_equal '"default";r=42;t=17', decision.field
  end

  # Nothing counted, nothing claimed. A client cannot distinguish an invented
  # number from a measured one, so an unmeasured window emits no field.
  def test_an_uncounted_request_emits_no_ratelimit_field
    decision = RateLimit::Decision.new(allowed: true, remaining: nil, reset_after: nil)

    assert_nil decision.field
    assert decision.allowed?
  end

  def test_the_defaults_are_the_ones_documented_in_the_module
    assert_equal RateLimit::DEFAULT_MAX_REQUESTS, RateLimit.max_requests
    assert_equal RateLimit::DEFAULT_WINDOW_SECONDS, RateLimit.window_seconds
  end
end
