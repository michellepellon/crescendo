# ABOUTME: Tests for scrypt password hashing, verification and rehash detection.
# ABOUTME: Covers the tampering and malformed-input paths, not just the happy one.

# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../../lib/password'

# Real hashing, no stubs -- the cost parameters are part of what is under test,
# and a faked KDF would prove nothing about the thing standing between a
# database leak and account takeover.
class PasswordTest < Minitest::Test
  GOOD = 'correct horse battery staple'

  def test_create_produces_a_self_describing_hash
    encoded = Password.create(GOOD)
    algorithm, settings, salt, key = encoded.split('$', 4)

    assert_equal 'scrypt', algorithm
    assert_equal 'N=65536,r=8,p=2', settings
    assert_equal 16, b64d(salt).bytesize
    assert_equal 32, b64d(key).bytesize
  end

  def test_verify_accepts_the_right_password
    assert Password.verify(GOOD, Password.create(GOOD))
  end

  def test_verify_rejects_the_wrong_password
    encoded = Password.create(GOOD)

    refute Password.verify('wrong horse battery staple', encoded)
    refute Password.verify(GOOD.upcase, encoded)
    refute Password.verify("#{GOOD} ", encoded), 'a trailing space is a different password'
    refute Password.verify('', encoded)
  end

  # Each hash carries its own random salt, so the same password stored twice
  # produces two different rows. Without this, a leaked table tells an attacker
  # which accounts share a password before any cracking starts.
  def test_the_same_password_hashes_differently_every_time
    hashes = Array.new(5) { Password.create(GOOD) }

    assert_equal 5, hashes.uniq.length
    hashes.each { |h| assert Password.verify(GOOD, h) }
  end

  # ---------------------------------------------------------------------------
  # Length bounds
  # ---------------------------------------------------------------------------

  def test_create_rejects_a_short_password
    error = assert_raises(Password::Error) { Password.create('a' * (Password::MIN_LENGTH - 1)) }
    assert_match(/too short/, error.message)
  end

  def test_create_accepts_exactly_the_minimum
    assert Password.verify('a' * Password::MIN_LENGTH, Password.create('a' * Password::MIN_LENGTH))
  end

  # scrypt's cost is the attack surface. An unbounded submission would let a
  # client choose how much CPU each sign-in attempt burns.
  def test_create_rejects_an_oversized_password
    assert_raises(Password::Error) { Password.create('a' * (Password::MAX_LENGTH + 1)) }
  end

  def test_verify_rejects_an_oversized_submission_without_hashing_it
    encoded = Password.create(GOOD)
    refute Password.verify('a' * (Password::MAX_LENGTH + 1), encoded)
  end

  # ---------------------------------------------------------------------------
  # Malformed and tampered stored values
  #
  # A corrupted row must fail closed and must not raise -- an exception here
  # becomes a 500, and a 500 that only happens for some accounts is an oracle.
  # ---------------------------------------------------------------------------

  def test_verify_fails_closed_on_malformed_input
    [
      nil, '', 'not-a-hash', '$$$', 'scrypt$$$',
      'scrypt$N=65536,r=8,p=2$notbase64!$alsonot!',
      'scrypt$N=65536,r=8,p=2$onlythreefields',
      'bcrypt$N=65536,r=8,p=2$AAAA$AAAA',
      'scrypt$N=abc,r=8,p=2$AAAA$AAAA'
    ].each do |bad|
      refute Password.verify(GOOD, bad), "expected #{bad.inspect} to fail closed"
    end
  end

  def test_verify_rejects_an_unknown_algorithm
    encoded = Password.create(GOOD)
    refute Password.verify(GOOD, encoded.sub('scrypt', 'argon2id')),
           'an algorithm we cannot compute must never verify as true'
  end

  # N is read from the stored value and drives a 128*N*r byte allocation. A
  # tampered row must not be able to hang a request thread or exhaust memory.
  def test_verify_rejects_absurd_cost_parameters
    salt = b64e('x' * 16)
    key = b64e('y' * 32)

    refute Password.verify(GOOD, "scrypt$N=1073741824,r=8,p=2$#{salt}$#{key}")
    refute Password.verify(GOOD, "scrypt$N=65536,r=99999,p=2$#{salt}$#{key}")
    refute Password.verify(GOOD, "scrypt$N=65536,r=8,p=99999$#{salt}$#{key}")
  end

  # scrypt requires N to be a power of two; a non-power-of-two would raise from
  # OpenSSL rather than return false if it reached the KDF.
  def test_verify_rejects_a_non_power_of_two_cost
    salt = b64e('x' * 16)
    key = b64e('y' * 32)

    refute Password.verify(GOOD, "scrypt$N=65535,r=8,p=2$#{salt}$#{key}")
  end

  def test_flipping_one_byte_of_the_stored_key_fails_verification
    encoded = Password.create(GOOD)
    algorithm, settings, salt, key = encoded.split('$', 4)

    raw = b64d(key).dup
    raw.setbyte(0, raw.getbyte(0) ^ 0x01)
    tampered = [algorithm, settings, salt, b64e(raw)].join('$')

    refute Password.verify(GOOD, tampered)
  end

  def test_swapping_the_salt_fails_verification
    a = Password.create(GOOD)
    b = Password.create(GOOD)
    _, settings, _, key_a = a.split('$', 4)
    _, _, salt_b, = b.split('$', 4)

    refute Password.verify(GOOD, ['scrypt', settings, salt_b, key_a].join('$'))
  end

  # ---------------------------------------------------------------------------
  # Upgrade path
  # ---------------------------------------------------------------------------

  def test_a_current_hash_does_not_need_rehashing
    refute Password.needs_rehash?(Password.create(GOOD))
  end

  def test_a_weaker_cost_needs_rehashing
    weak = Password.create(GOOD, params: { 'N' => 16_384, 'r' => 8, 'p' => 1 })

    assert Password.needs_rehash?(weak)
    assert Password.verify(GOOD, weak), 'a weak hash must still verify, or nobody can sign in to be upgraded'
  end

  def test_an_unreadable_hash_needs_rehashing
    assert Password.needs_rehash?('garbage')
    assert Password.needs_rehash?(nil)
  end

  # ---------------------------------------------------------------------------
  # Enumeration resistance
  # ---------------------------------------------------------------------------

  # The not-found path must cost about what the found path costs, or response
  # time tells an attacker which addresses have accounts. Wide bounds: this
  # asserts the work actually happens, not a precise timing guarantee, which no
  # single-sample test could honestly make.
  def test_verify_absent_burns_comparable_time_to_a_real_verification
    encoded = Password.create(GOOD)

    real = elapsed { Password.verify(GOOD, encoded) }
    absent = elapsed { Password.verify_absent(GOOD) }

    refute Password.verify_absent(GOOD), 'it must always report failure'
    assert_operator absent, :>, real * 0.5,
                    'the absent path is too cheap -- response time would enumerate accounts'
    assert_operator absent, :<, real * 2.0, 'the absent path is disproportionately expensive'
  end

  def test_verify_absent_tolerates_junk_input
    refute Password.verify_absent(nil)
    refute Password.verify_absent('a' * 10_000)
  end

  private

  # The base64 library stopped being a default gem in Ruby 3.4; lib/password.rb
  # uses pack/unpack for the same reason, so the test speaks the same dialect.
  def b64e(bytes) = [bytes].pack('m0')
  def b64d(text) = text.unpack1('m0')

  def elapsed
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end
end
