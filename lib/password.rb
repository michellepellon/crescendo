# ABOUTME: Password hashing and constant-time verification over stdlib scrypt.
# ABOUTME: Hashes are self-describing, so the algorithm can change without a migration.

# frozen_string_literal: true

require 'openssl'
require 'securerandom'

# Password storage.
#
# ALGORITHM CHOICE. OWASP ranks argon2id first and scrypt second for password
# storage. We use scrypt because it is in the standard library
# (OpenSSL::KDF.scrypt) while argon2 is a native gem pulling ffi and a compile
# step, and the project rule is to justify a dependency against stdlib rather
# than reach for one by default. scrypt is memory-hard and OWASP-sanctioned;
# the gap to argon2id at comparable cost settings does not pay for the supply
# chain surface here.
#
# That decision is reversible without a migration, which is the point of the
# encoding below: every hash carries its own algorithm and parameters, so
# introducing argon2id later means new hashes are written in the new format,
# old ones still verify, and each is rewritten on its owner's next successful
# sign-in. See `needs_rehash?`.
#
# ENCODING. A modular-crypt-style string, `$`-delimited:
#
#   scrypt$N=65536,r=8,p=2$<salt base64>$<derived key base64>
#
# Thread-safe: every method is pure and holds no state.
module Password
  ALGORITHM = 'scrypt'

  # One of the parameter sets OWASP lists for scrypt (N=2^16, r=8, p=2).
  # Measured at roughly 200ms on the development container, which is the right
  # order of magnitude: slow enough to make offline guessing expensive, fast
  # enough that a sign-in does not feel broken.
  DEFAULT_PARAMS = { 'N' => 65_536, 'r' => 8, 'p' => 2 }.freeze

  KEY_LENGTH = 32
  SALT_BYTES = 16

  # scrypt's memory cost is roughly 128 * N * r bytes, so N is a loaded gun
  # pointed at this process. Hashes only ever come from our own database, but
  # a corrupted or tampered row must not be able to allocate gigabytes or hang
  # a request thread, so the parsed values are bounded before use.
  MAX_N = 1 << 20
  MAX_R = 32
  MAX_P = 16

  # Long enough to hold any real passphrase, short enough that submitting one
  # is not itself a denial of service -- scrypt's cost is dominated by N, but
  # there is no reason to hash a megabyte.
  MAX_LENGTH = 1024
  MIN_LENGTH = 12

  class Error < StandardError; end

  module_function

  # @param plaintext [String] the candidate password, already policy-checked
  # @return [String] the encoded hash, safe to store verbatim
  # @raise [Error] if the password is outside the accepted length bounds
  def create(plaintext, params: DEFAULT_PARAMS)
    raise Error, 'password is too short' if plaintext.to_s.length < MIN_LENGTH
    raise Error, 'password is too long' if plaintext.to_s.length > MAX_LENGTH

    salt = SecureRandom.bytes(SALT_BYTES)
    encode(params, salt, derive(plaintext, salt, params))
  end

  # Constant-time in the comparison, and deliberately NOT short-circuiting on a
  # malformed stored value in a way that would tell a caller anything useful.
  #
  # @param plaintext [String] the submitted password
  # @param encoded [String] the stored hash
  # @return [Boolean] whether the password matches
  def verify(plaintext, encoded)
    params, salt, expected = decode(encoded)
    return false if params.nil?
    # An over-long submission is rejected before hashing rather than after: the
    # cost of scrypt is the attack surface, and there is no legitimate password
    # of this size.
    return false if plaintext.to_s.length > MAX_LENGTH

    actual = derive(plaintext, salt, params)

    # Never ==. Two hashes that differ in the first byte compare faster than two
    # that differ in the last, and that difference is measurable over a network.
    OpenSSL.fixed_length_secure_compare(actual, expected)
  rescue OpenSSL::OpenSSLError, ArgumentError
    false
  end

  # Sign-in must take the same time whether or not the account exists.
  # Otherwise the response time is an oracle enumerating which addresses are
  # registered -- and for clinical software, "does this person work here" is
  # itself information worth not leaking.
  #
  # Call this on the not-found path with the submitted password.
  # @return [false] always
  def verify_absent(plaintext)
    derive(plaintext.to_s[0, MAX_LENGTH], ABSENT_SALT, DEFAULT_PARAMS)
    false
  end

  # A fixed salt is correct here precisely because the result is discarded --
  # this exists to burn the same CPU as a real verification, not to protect
  # anything.
  ABSENT_SALT = ("\x00" * SALT_BYTES).b.freeze

  # True when the stored hash was produced by an algorithm or cost we no longer
  # consider current. Callers rehash on the next successful sign-in, which is
  # the only moment the plaintext is available.
  #
  # @param encoded [String] the stored hash
  # @return [Boolean]
  def needs_rehash?(encoded)
    params, = decode(encoded)
    return true if params.nil?

    DEFAULT_PARAMS.any? { |key, value| params[key].to_i < value }
  end

  # ---------------------------------------------------------------------------

  def derive(plaintext, salt, params)
    OpenSSL::KDF.scrypt(
      plaintext.to_s,
      salt: salt,
      N: params.fetch('N'), r: params.fetch('r'), p: params.fetch('p'),
      length: KEY_LENGTH
    )
  end

  def encode(params, salt, key)
    settings = params.map { |name, value| "#{name}=#{value}" }.join(',')
    [ALGORITHM, settings, strict_encode(salt), strict_encode(key)].join('$')
  end

  # Returns [params, salt, key], or [nil, nil, nil] for anything it does not
  # recognise. A malformed row is a failed verification, never an exception
  # escaping into a 500 that tells an attacker they found something.
  def decode(encoded)
    algorithm, settings, salt, key = encoded.to_s.split('$', 4)
    return [nil, nil, nil] unless algorithm == ALGORITHM && settings && salt && key

    params = settings.split(',').to_h { |pair| pair.split('=', 2) }
                     .transform_values { |value| Integer(value, 10) }
    return [nil, nil, nil] unless sane?(params)

    [params, strict_decode(salt), strict_decode(key)]
  rescue ArgumentError, TypeError
    [nil, nil, nil]
  end

  def sane?(params)
    n = params['N']
    r = params['r']
    p = params['p']
    return false unless n && r && p

    n.positive? && (n & (n - 1)).zero? && n <= MAX_N &&
      r.between?(1, MAX_R) && p.between?(1, MAX_P)
  end

  # pack/unpack rather than the base64 library, which stopped being a default
  # gem in Ruby 3.4 and would otherwise be a dependency for two one-line calls.
  #
  # The `m0` directive is the strict form: no line breaks on the way out, and
  # an ArgumentError rather than silent truncation on invalid input coming back,
  # so a tampered value fails instead of decoding to something adjacent.
  def strict_encode(bytes) = [bytes].pack('m0')
  def strict_decode(text) = text.unpack1('m0')
end
