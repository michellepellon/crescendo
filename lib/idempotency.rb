# ABOUTME: Redis-backed Idempotency-Key handling for unsafe requests.
# ABOUTME: Claims a key atomically, replays the stored response on a repeat.

# frozen_string_literal: true

require 'digest'
require 'json'
require_relative 'redis_pool'

# A client that retries POST after a timeout cannot know whether the first
# attempt landed. An Idempotency-Key lets it ask for the same answer twice
# instead of creating the clinic twice.
#
# The record lives in Redis rather than DuckDB on purpose: it is small, hot,
# write-heavy and expires on its own. DuckDB is a single-writer analytical
# store and would be the wrong shape for all four of those.
module Idempotency
  # Long enough to cover a client's whole retry budget, short enough that the
  # keyspace does not grow without bound. The draft recommends the server
  # publish this; it appears in the OpenAPI description.
  TTL_SECONDS = 24 * 60 * 60

  # Held while the original request is still in flight. Deliberately short: it
  # only has to outlive one request, and a crashed process must not wedge the
  # key for a full day.
  CLAIM_TTL_SECONDS = 60

  CLAIMED   = 'claimed'
  COMPLETED = 'completed'

  # A key may be any opaque client string, but an unbounded one is a denial of
  # service against Redis memory.
  MAX_KEY_LENGTH = 255

  class Error < StandardError; end

  # The original request is still running. The client should retry later rather
  # than assume either outcome.
  class Conflict < Error; end

  # Same key, different request. This is a client bug -- reusing a key for a
  # different payload -- and answering with the first response would be worse
  # than refusing.
  class Mismatch < Error; end

  Replay = Struct.new(:status, :headers, :body, keyword_init: true)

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

  def healthy?
    with_redis { |r| r.ping } == 'PONG'
  rescue StandardError
    false
  end

  # Scoped by method and path as well as the key itself. Two endpoints that
  # happen to receive the same client-generated key are unrelated requests, and
  # replaying one as the other would be a security bug, not just a wrong answer.
  def storage_key(method, path, key)
    "idem:v1:#{Digest::SHA256.hexdigest("#{method}\n#{path}\n#{key}")}"
  end

  # Covers what the client asked for, so that a retry carrying a different body
  # is detected rather than silently answered from the first attempt.
  def request_digest(body, content_type)
    Digest::SHA256.hexdigest("#{content_type}\n#{body}")
  end

  # Atomically claims the key, or reports what the existing record says.
  #
  # Returns nil when this caller now owns the key and should execute the
  # request. Returns a Replay when the original already completed. Raises
  # Conflict or Mismatch otherwise.
  #
  # SET NX is the whole concurrency story: exactly one caller can create the
  # record, so exactly one executes. There is no check-then-act window.
  def claim(method, path, key, digest)
    raise Error, 'key is empty' if key.to_s.empty?
    raise Error, "key exceeds #{MAX_KEY_LENGTH} characters" if key.length > MAX_KEY_LENGTH

    storage = storage_key(method, path, key)
    record = { 'state' => CLAIMED, 'digest' => digest }

    return nil if with_redis { |r| r.set(storage, JSON.generate(record), nx: true, ex: CLAIM_TTL_SECONDS) }

    existing = read(storage)

    # The claim expired between the SET failing and this read -- the original
    # request died. Take the key over rather than reporting a conflict forever.
    return nil if existing.nil? && with_redis { |r| r.set(storage, JSON.generate(record), nx: true, ex: CLAIM_TTL_SECONDS) }
    raise Conflict if existing.nil?

    raise Mismatch if existing['digest'] != digest
    raise Conflict if existing['state'] == CLAIMED

    Replay.new(
      status: existing['status'],
      headers: existing['headers'],
      body: existing['body']
    )
  end

  # Records the outcome so a later retry can be answered without re-executing.
  # Only the headers that identify the created resource are stored; replaying a
  # Date or a request id from yesterday would be misleading.
  def complete(method, path, key, digest, status, headers, body)
    record = {
      'state' => COMPLETED,
      'digest' => digest,
      'status' => status,
      'headers' => headers,
      'body' => body
    }
    with_redis { |r| r.set(storage_key(method, path, key), JSON.generate(record), ex: TTL_SECONDS) }
  end

  # Releases a claim whose request failed, so the client's retry gets a real
  # attempt instead of a day of conflicts. A failed request stored no response,
  # so there is nothing to replay and nothing lost by forgetting it.
  def release(method, path, key)
    with_redis { |r| r.del(storage_key(method, path, key)) }
  end

  def read(storage)
    raw = with_redis { |r| r.get(storage) }
    raw && JSON.parse(raw)
  rescue JSON::ParserError
    nil
  end
end
