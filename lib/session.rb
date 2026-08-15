# ABOUTME: Redis-backed opaque sessions for the browser app, with idle and absolute timeouts.
# ABOUTME: Tokens are stored hashed, so a Redis dump yields nothing a client could replay.

# frozen_string_literal: true

require 'digest'
require 'json'
require 'openssl'
require 'securerandom'
require_relative 'redis_pool'

# Server-side sessions keyed by an opaque token held in an httpOnly cookie.
#
# WHY A COOKIE AND NOT A BEARER TOKEN. The browser app is served from the same
# origin as the API, so a cookie needs no CORS and -- the part that matters --
# an httpOnly cookie is unreachable from JavaScript. A token in localStorage or
# a JS variable turns any cross-site scripting bug into credential theft. For
# software that will hold clinical records, that trade is not close.
#
# WHY OPAQUE AND NOT A JWT. A JWT cannot be revoked before it expires without a
# server-side denylist, at which point the server is doing a lookup per request
# anyway and the self-contained token has bought nothing but a larger cookie and
# a signature-verification footgun (RFC 8725 exists because that footgun fires
# often). An opaque token means sign-out, lockout and deactivation take effect
# on the next request.
#
# CSRF. Two independent defences, no token needed:
#   1. SameSite=Lax means the cookie is not sent on cross-site POST/PUT/PATCH/
#      DELETE at all. It IS sent on top-level GET navigation, which is safe
#      because no GET in this API mutates anything.
#   2. Every unsafe route requires application/json or merge-patch+json. An
#      HTML form can only produce urlencoded, multipart or text/plain, so a
#      cross-site form submission is rejected at the media type before it
#      reaches a handler.
module Session
  COOKIE_NAME = 'crescendo_session'

  # 256 bits from a CSPRNG. Guessing is not a threat model at this size; the
  # threats are theft and fixation, handled below.
  TOKEN_BYTES = 32

  # Clinical software gets a short idle timeout: shared workstations are normal
  # in a clinic, and an unattended signed-in browser is the realistic exposure.
  IDLE_TIMEOUT_SECONDS = 30 * 60

  # A hard ceiling regardless of activity, so a stolen cookie has a bounded
  # life even if the thief keeps it warm.
  ABSOLUTE_TIMEOUT_SECONDS = 12 * 60 * 60

  Record = Struct.new(:token, :user_id, :created_at, :last_seen_at, keyword_init: true)

  module_function

  # Pooled, not a single shared instance: redis-rb 5 removed the mutex that made
  # one connection safe across threads, and Puma serves five of them. Sharing
  # one socket lets two requests read each other's replies.
  def pool
    @pool ||= RedisPool.build
  end

  # Checks a connection out for the duration of the block. Named for the block it
  # requires: `redis.set(...)` reads like a plain accessor and would silently
  # hand back a connection nobody returns.
  def with_redis(&block) = pool.with(&block)

  def reset!
    @pool&.shutdown(&:close)
    @pool = nil
  end

  # The token is hashed before it becomes a key, for the same reason a password
  # is: whoever can read the datastore should not come away with credentials
  # they can replay. SHA-256 without a work factor is right here -- the input is
  # 256 bits of CSPRNG output, so there is no dictionary to run.
  def storage_key(token) = "session:v1:#{Digest::SHA256.hexdigest(token)}"

  # @param user_id [String]
  # @return [String] the token to place in the cookie
  def create(user_id, now: Time.now.utc)
    token = SecureRandom.urlsafe_base64(TOKEN_BYTES)
    write(token, { 'user_id' => user_id, 'created_at' => now.to_i, 'last_seen_at' => now.to_i })
    token
  end

  # Resolves a token to a live session, sliding the idle window as a side
  # effect. Returns nil for anything absent, expired or malformed -- callers
  # treat every nil identically, so a forged token and an expired one are
  # indistinguishable to the client.
  #
  # @return [Record, nil]
  def resolve(token, now: Time.now.utc)
    return nil if token.nil? || token.empty?

    raw = with_redis { |r| r.get(storage_key(token)) }
    return nil if raw.nil?

    record = JSON.parse(raw)
    return destroy(token) && nil if expired?(record, now)

    touch(token, record, now)
    Record.new(
      token: token,
      user_id: record['user_id'],
      created_at: Time.at(record['created_at']).utc,
      last_seen_at: Time.at(record['last_seen_at']).utc
    )
  rescue JSON::ParserError
    nil
  end

  # The absolute deadline is what Redis' own TTL cannot express, because the
  # TTL slides on every request to implement the idle window.
  def expired?(record, now)
    now.to_i - record['created_at'].to_i >= ABSOLUTE_TIMEOUT_SECONDS
  end

  def destroy(token)
    return true if token.nil? || token.empty?

    with_redis { |r| r.del(storage_key(token)) }
    true
  end

  # Session fixation defence: authenticating never keeps the identifier the
  # client arrived holding. The old record is destroyed and a fresh token is
  # issued, so a token planted before sign-in is worthless after it.
  #
  # @return [String] the new token
  def rotate(old_token, user_id, now: Time.now.utc)
    destroy(old_token)
    create(user_id, now: now)
  end

  # Ends every session belonging to one user. Needed for deactivation, a
  # password change, and a forced sign-out -- none of which mean anything if
  # the sessions opened before them keep working.
  #
  # Redis SCAN rather than KEYS: KEYS blocks the server for the whole keyspace,
  # which is exactly the wrong behaviour on the path an administrator uses when
  # they believe an account is compromised.
  def destroy_all_for(user_id)
    # One checkout for the whole sweep. Taking a connection per key would
    # return it between the read and the delete, so another thread could be
    # interleaved into a scan that is meant to be one administrative act.
    with_redis do |r|
      destroyed = 0
      cursor = '0'
      loop do
        cursor, keys = r.scan(cursor, match: 'session:v1:*', count: 500)
        keys.each do |key|
          raw = r.get(key)
          next if raw.nil?

          destroyed += r.del(key) if owner_of(raw) == user_id
        end
        break if cursor == '0'
      end
      destroyed
    end
  end

  def owner_of(raw)
    JSON.parse(raw)['user_id']
  rescue JSON::ParserError
    nil
  end

  # Cookie attributes, assembled in one place so no route can accidentally set
  # a weaker variant.
  #
  # Secure is unconditional: the stack terminates TLS in front of the API in
  # every environment including development, so there is no "but localhost"
  # exception to carve out -- and carving one out is how it reaches production.
  def cookie_attributes(max_age: ABSOLUTE_TIMEOUT_SECONDS)
    {
      path: '/',
      http_only: true,
      secure: true,
      same_site: :lax,
      max_age: max_age
    }
  end

  def write(token, record)
    with_redis { |r| r.set(storage_key(token), JSON.generate(record), ex: IDLE_TIMEOUT_SECONDS) }
  end

  # Sliding the window costs a write per request. Skipping the write when the
  # timestamp has not moved a whole second keeps that off the hot path for
  # clients that poll.
  def touch(token, record, now)
    return if record['last_seen_at'].to_i == now.to_i

    record['last_seen_at'] = now.to_i
    write(token, record)
  end
end
