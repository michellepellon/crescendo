# ABOUTME: Tests Idempotency-Key claim, replay, conflict and mismatch against real Redis.
# ABOUTME: No fake Redis -- the atomicity being tested is a property of the real server.

# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../lib/idempotency'

# SET NX is the entire concurrency argument for this module. A fake would
# implement it correctly by construction and prove nothing, so this suite talks
# to a real Redis or skips.
class IdempotencyTest < Minitest::Test
  def setup
    super
    skip 'Redis is not reachable -- run with `bin/test integration`' unless TestSupport.redis_available?

    Idempotency.with_redis(&:flushdb)
    @method = 'POST'
    @path = '/v1/clinics'
    @key = 'key-abc-123'
    @digest = Idempotency.request_digest('{"name":"A"}', 'application/json')
  end

  def claim(key: @key, digest: @digest) = Idempotency.claim(@method, @path, key, digest)

  # ---------------------------------------------------------------------------
  # Claiming
  # ---------------------------------------------------------------------------

  def test_first_claim_returns_nil_meaning_execute
    assert_nil claim, 'the first caller owns the key and must execute the request'
  end

  def test_second_claim_while_in_flight_is_a_conflict
    claim
    assert_raises(Idempotency::Conflict) { claim }
  end

  def test_same_key_different_payload_is_a_mismatch
    claim
    Idempotency.complete(@method, @path, @key, @digest, 201, {}, '{}')

    other = Idempotency.request_digest('{"name":"B"}', 'application/json')
    assert_raises(Idempotency::Mismatch) { claim(digest: other) }
  end

  # A mismatch must win over a conflict: telling a client "still processing"
  # when the real problem is that they reused a key sends them into a retry loop
  # that can never succeed.
  def test_mismatch_is_reported_even_while_the_original_is_in_flight
    claim
    other = Idempotency.request_digest('{"name":"B"}', 'application/json')
    assert_raises(Idempotency::Mismatch) { claim(digest: other) }
  end

  def test_empty_and_oversized_keys_are_rejected
    assert_raises(Idempotency::Error) { claim(key: '') }
    assert_raises(Idempotency::Error) { claim(key: 'x' * (Idempotency::MAX_KEY_LENGTH + 1)) }
  end

  # ---------------------------------------------------------------------------
  # Replay
  # ---------------------------------------------------------------------------

  def test_completed_request_replays_the_stored_response
    claim
    Idempotency.complete(@method, @path, @key, @digest, 201,
                         { 'location' => '/v1/clinics/abc', 'etag' => '"1"' }, '{"id":"abc"}')

    replay = claim
    refute_nil replay
    assert_equal 201, replay.status
    assert_equal '/v1/clinics/abc', replay.headers['location']
    assert_equal '"1"', replay.headers['etag']
    assert_equal '{"id":"abc"}', replay.body
  end

  def test_replay_is_stable_across_repeats
    claim
    Idempotency.complete(@method, @path, @key, @digest, 201, { 'location' => '/x' }, '{}')

    3.times { assert_equal 201, claim.status }
  end

  # ---------------------------------------------------------------------------
  # Scoping
  # ---------------------------------------------------------------------------

  # Two endpoints receiving the same client-generated key are unrelated
  # requests. Replaying one as the other would hand a caller someone else's
  # response body.
  def test_keys_are_scoped_by_path
    claim
    Idempotency.complete(@method, @path, @key, @digest, 201, {}, '{"a":1}')

    assert_nil Idempotency.claim(@method, '/v1/other', @key, @digest)
  end

  def test_keys_are_scoped_by_method
    claim
    Idempotency.complete(@method, @path, @key, @digest, 201, {}, '{"a":1}')

    assert_nil Idempotency.claim('PUT', @path, @key, @digest)
  end

  # ---------------------------------------------------------------------------
  # Failure handling
  # ---------------------------------------------------------------------------

  # A failed request stored no response, so there is nothing to replay. Holding
  # the claim would turn one transient error into a day of 409s.
  def test_release_frees_the_key_for_a_genuine_retry
    claim
    Idempotency.release(@method, @path, @key)
    assert_nil claim
  end

  def test_claim_ttl_is_short_enough_to_survive_a_crash
    assert_operator Idempotency::CLAIM_TTL_SECONDS, :<=, 300,
                    'a crashed request must not wedge the key for long'
    assert_operator Idempotency::TTL_SECONDS, :>=, 60 * 60,
                    'the completed record must outlive a realistic client retry budget'
  end

  def test_claim_expiry_lets_a_new_caller_take_over
    claim
    # Simulate the original process dying: the claim record expires, and Redis
    # forgets it. Expiring the key directly is the honest equivalent of waiting
    # CLAIM_TTL_SECONDS without sleeping for a minute in a test.
    Idempotency.with_redis { |r| r.pexpire(Idempotency.storage_key(@method, @path, @key), 1) }
    sleep 0.05

    assert_nil claim, 'an abandoned claim must not block the key forever'
  end

  # ---------------------------------------------------------------------------
  # Digests
  # ---------------------------------------------------------------------------

  def test_digest_covers_the_body
    refute_equal Idempotency.request_digest('{"a":1}', 'application/json'),
                 Idempotency.request_digest('{"a":2}', 'application/json')
  end

  def test_digest_covers_the_content_type
    refute_equal Idempotency.request_digest('{}', 'application/json'),
                 Idempotency.request_digest('{}', 'application/merge-patch+json')
  end

  def test_storage_key_does_not_leak_the_client_key
    storage = Idempotency.storage_key(@method, @path, 'a-secret-looking-key')
    refute_includes storage, 'a-secret-looking-key'
  end
end
