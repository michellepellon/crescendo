# ABOUTME: Tests Redis-backed session creation, expiry, rotation and revocation.
# ABOUTME: Real Redis -- the expiry semantics under test are Redis behavior, not ours.

# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../lib/session'

class SessionTest < Minitest::Test
  USER = '01a00000-0000-7000-8000-00000000user'

  def setup
    super
    skip 'Redis is not reachable -- run with `bin/test integration`' unless TestSupport.redis_available?

    Session.with_redis(&:flushdb)
  end

  def test_a_created_session_resolves_to_its_user
    token = Session.create(USER)
    record = Session.resolve(token)

    refute_nil record
    assert_equal USER, record.user_id
  end

  def test_tokens_are_unguessable_and_unique
    tokens = Array.new(20) { Session.create(USER) }

    assert_equal 20, tokens.uniq.length
    # 32 bytes base64url with no padding.
    tokens.each { |t| assert_operator t.length, :>=, 43 }
  end

  # Whoever can read Redis must not come away with something they can put in a
  # cookie. The key is a digest; the token itself is never written down.
  def test_the_raw_token_never_appears_in_redis
    token = Session.create(USER)

    keys = Session.with_redis { |r| r.keys('session:*') }
    assert_equal 1, keys.length
    refute_includes keys.first, token

    assert_nil Session.with_redis { |r| r.get("session:v1:#{token}") },
               'the token must not be usable as a key directly'
    refute_includes Session.with_redis { |r| r.get(keys.first) }.to_s, token
  end

  def test_an_unknown_token_resolves_to_nothing
    assert_nil Session.resolve('not-a-real-token')
  end

  def test_absent_and_empty_tokens_resolve_to_nothing
    assert_nil Session.resolve(nil)
    assert_nil Session.resolve('')
  end

  # A forged token and an expired one must be indistinguishable to the caller,
  # so neither reveals whether a session ever existed.
  def test_a_corrupted_record_resolves_to_nothing_rather_than_raising
    token = Session.create(USER)
    Session.with_redis { |r| r.set(Session.storage_key(token), 'not json') }

    assert_nil Session.resolve(token)
  end

  # ---------------------------------------------------------------------------
  # Timeouts
  # ---------------------------------------------------------------------------

  def test_the_idle_window_is_applied_as_a_redis_ttl
    token = Session.create(USER)
    ttl = Session.with_redis { |r| r.ttl(Session.storage_key(token)) }

    assert_operator ttl, :>, 0
    assert_operator ttl, :<=, Session::IDLE_TIMEOUT_SECONDS
  end

  # Resolving slides the window. Without this a session dies mid-shift while
  # the user is actively working.
  def test_resolving_slides_the_idle_window
    token = Session.create(USER)
    Session.with_redis { |r| r.expire(Session.storage_key(token), 60) }
    assert_operator Session.with_redis { |r| r.ttl(Session.storage_key(token)) }, :<=, 60

    Session.resolve(token, now: Time.now.utc + 2)

    assert_operator Session.with_redis { |r| r.ttl(Session.storage_key(token)) }, :>, 60,
                    'activity must extend the idle window'
  end

  # The absolute deadline is ours, not Redis', because the TTL slides. A session
  # kept warm forever must still die.
  def test_the_absolute_deadline_ends_a_continuously_active_session
    token = Session.create(USER)

    still_live = Session.resolve(token, now: Time.now.utc + Session::ABSOLUTE_TIMEOUT_SECONDS - 60)
    refute_nil still_live, 'just inside the ceiling'

    expired = Session.resolve(token, now: Time.now.utc + Session::ABSOLUTE_TIMEOUT_SECONDS + 1)
    assert_nil expired, 'past the ceiling, no amount of activity keeps it alive'
  end

  def test_an_expired_session_is_deleted_not_merely_hidden
    token = Session.create(USER)
    Session.resolve(token, now: Time.now.utc + Session::ABSOLUTE_TIMEOUT_SECONDS + 1)

    assert_nil Session.with_redis { |r| r.get(Session.storage_key(token)) }
  end

  def test_the_absolute_ceiling_is_shorter_than_a_working_day_plus_a_shift
    assert_operator Session::IDLE_TIMEOUT_SECONDS, :<=, 60 * 60,
                    'a shared clinic workstation needs a short idle window'
    assert_operator Session::ABSOLUTE_TIMEOUT_SECONDS, :<=, 24 * 60 * 60
  end

  # ---------------------------------------------------------------------------
  # Fixation and revocation
  # ---------------------------------------------------------------------------

  # A token planted before sign-in must not survive it.
  def test_rotate_invalidates_the_old_token_and_issues_a_new_one
    planted = Session.create(USER)
    fresh = Session.rotate(planted, USER)

    refute_equal planted, fresh
    assert_nil Session.resolve(planted), 'the pre-authentication token must be dead'
    refute_nil Session.resolve(fresh)
  end

  def test_rotate_works_when_there_was_no_prior_session
    fresh = Session.rotate(nil, USER)
    refute_nil Session.resolve(fresh)
  end

  def test_destroy_ends_the_session
    token = Session.create(USER)
    Session.destroy(token)

    assert_nil Session.resolve(token)
  end

  def test_destroy_is_idempotent_and_tolerates_junk
    assert Session.destroy('never-existed')
    assert Session.destroy(nil)
    assert Session.destroy('')
  end

  # Deactivation, a password change and a forced sign-out all mean nothing if
  # sessions opened beforehand keep working.
  def test_destroy_all_for_ends_every_session_of_one_user
    other = '01a00000-0000-7000-8000-0000000other'
    mine = Array.new(3) { Session.create(USER) }
    theirs = Session.create(other)

    assert_equal 3, Session.destroy_all_for(USER)

    mine.each { |t| assert_nil Session.resolve(t) }
    refute_nil Session.resolve(theirs), 'another user must be untouched'
  end

  def test_destroy_all_for_an_unknown_user_removes_nothing
    token = Session.create(USER)

    assert_equal 0, Session.destroy_all_for('nobody')
    refute_nil Session.resolve(token)
  end

  # ---------------------------------------------------------------------------
  # Cookie attributes
  # ---------------------------------------------------------------------------

  def test_cookie_attributes_are_locked_down
    attributes = Session.cookie_attributes

    assert attributes[:http_only], 'JavaScript must not be able to read the session'
    assert attributes[:secure], 'the cookie must never travel in cleartext'
    assert_equal :lax, attributes[:same_site], 'SameSite=Lax is half the CSRF defence'
    assert_equal '/', attributes[:path]
  end

  # Secure is unconditional on purpose: the stack terminates TLS in every
  # environment, so there is no localhost exception -- and an exception is how
  # a cleartext cookie reaches production.
  def test_secure_is_not_conditional_on_environment
    original = ENV['RACK_ENV']
    ENV['RACK_ENV'] = 'development'
    assert Session.cookie_attributes[:secure]
  ensure
    ENV['RACK_ENV'] = original
  end
end
