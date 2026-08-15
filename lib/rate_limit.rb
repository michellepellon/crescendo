# ABOUTME: Per-client request rate limiting -- a fixed window counter held in Redis.
# ABOUTME: Decides which hop of a forwarded chain identifies the client, and what quota is left.

# frozen_string_literal: true

require 'connection_pool'
require 'digest'
require 'ipaddr'
require 'redis'

# WHY THIS AND NOT A GEM
#
# The state a limiter needs is one integer with an expiry. Redis holds that in a
# single atomic round trip, and this stack already runs Redis and already fails
# when it is gone, so the counter adds no dependency and no new failure mode.
# rack-attack would bring a configuration DSL, a matcher engine, a
# throttle/blocklist/safelist model and its own notification system to hold that
# integer, and would still leave the two decisions that are actually hard here
# -- which hop of the forwarded chain to believe, and which response fields to
# emit -- to be made in this file anyway.
#
# The standard library offers no shared counter at all. A process-local one
# would be correct only while there is exactly one process, and would forget
# every client's spend on each deploy.
#
# WHY A FIXED WINDOW
#
# A sliding log costs one Redis entry per request and a trim on every read, to
# buy precision at the window edge. The cost of not buying it is bounded and
# known: a client that spends its whole quota at the end of one window and again
# at the start of the next gets twice the nominal rate across that boundary, and
# never more than that. For a bound whose job is to stop one caller occupying
# every thread, twice the rate for one window is not a meaningful miss.
module RateLimit
  # 600 requests a minute is ten a second sustained, which is far above any
  # interactive client and far below what five Puma threads can be made to
  # struggle with. It is a ceiling on abuse, not a quality-of-service tier.
  DEFAULT_MAX_REQUESTS = 600
  DEFAULT_WINDOW_SECONDS = 60

  # The policy name in the RateLimit fields. One policy, so one name; the draft
  # allows several, and a second would be added here rather than by overloading
  # this one.
  POLICY_NAME = 'default'

  # Loopback, the three private IPv4 ranges and the IPv6 unique-local block. The
  # API listens on a container network whose only ingress is Caddy, so a peer
  # inside one of these is infrastructure and a peer outside one did not reach
  # us through a proxy at all.
  #
  # Narrow this to Caddy's own address in any deployment where something else
  # can open a connection to the port -- docker-compose publishes 1812 on the
  # host for debugging, and anything reaching the API that way is trusted by
  # this default when it should not be. TRUSTED_PROXY_CIDRS is that switch.
  DEFAULT_TRUSTED_CIDRS = '127.0.0.0/8,::1/128,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16,fc00::/7'

  # What one call to `consume` decided. `remaining` and `reset_after` are nil
  # when nothing could be counted.
  Decision = Struct.new(:allowed, :remaining, :reset_after, keyword_init: true) do
    def allowed? = allowed

    # draft-ietf-httpapi-ratelimit-headers-11 section 4. An RFC 9651 structured
    # field list whose members are quoted policy names: `r` is the quota left
    # and `t` the seconds until it resets.
    #
    # Nil when nothing was counted. A RateLimit field stating a number we did
    # not measure would be worse than no field at all, because a client cannot
    # tell the two apart.
    def field
      return nil if remaining.nil?

      format('"%s";r=%d;t=%d', POLICY_NAME, remaining, reset_after)
    end
  end

  module_function

  # Read on each request rather than frozen into a constant, so that changing
  # the limit is a restart with a different value and nothing else -- and so a
  # test can drive the refusal without issuing six hundred requests to reach it.
  def max_requests = Integer(ENV.fetch('RATE_LIMIT_MAX', DEFAULT_MAX_REQUESTS.to_s))
  def window_seconds = Integer(ENV.fetch('RATE_LIMIT_WINDOW', DEFAULT_WINDOW_SECONDS.to_s))

  # A pool rather than one shared client: redis-rb 5 removed the mutex that used
  # to make a single instance safe to share between threads, and Puma serves
  # five of them from one process. Sized to match, so a request never waits for
  # a connection that could have existed.
  def pool
    @pool ||= ConnectionPool.new(size: Integer(ENV.fetch('REDIS_POOL', 5)), timeout: 2) do
      Redis.new(url: ENV.fetch('REDIS_URL', 'redis://localhost:6379/0'), timeout: 2)
    end
  end

  # Drops the memoized pool and the parsed proxy list so a test can change the
  # environment mid-process. The running server fixes both at boot.
  def reset!
    @pool&.shutdown(&:close)
    @pool = nil
    @trusted_networks = nil
  end

  # ---------------------------------------------------------------------------
  # Who the client is
  # ---------------------------------------------------------------------------

  # The identity a quota belongs to, as an opaque string.
  #
  # THE SEAM FOR AUTHENTICATION. There is no identity yet, so the only thing
  # separating one client from another is where it connected from. When a
  # subject exists it becomes the partition and the address stays as the
  # fallback for anonymous traffic -- a change confined to this method, because
  # callers hand over an env and get back a string they never inspect.
  def partition(env) = "ip:#{client_ip(env)}"

  # RFC 7239 section 5.2 defines the standard `Forwarded` field. What Caddy
  # actually sends is the older X-Forwarded-For that RFC set out to replace, so
  # that is what is read here; adding a parser for a field nothing in this stack
  # emits would be a second source of truth for no gain.
  #
  # Section 8.1 of that RFC is the part that decides the algorithm: the chain is
  # client-supplied text and a client can put anything in it. Only the peer that
  # opened the connection is a fact. Each proxy appends the address it saw, so
  # the chain is believable from the right up to the first entry no proxy of
  # ours wrote. Walking right to left past our own proxies and stopping at the
  # first address that is not one gives the closest hop we did not write -- the
  # real client behind one trusted proxy, and still correct if a second is put
  # in front of it.
  def client_ip(env)
    peer = env['REMOTE_ADDR'].to_s
    return peer unless trusted?(peer)

    forwarded_chain(env).reverse.find { |address| !trusted?(address) } || peer
  end

  def forwarded_chain(env)
    env['HTTP_X_FORWARDED_FOR'].to_s.split(',').map(&:strip).reject(&:empty?)
  end

  def trusted?(address)
    ip = ip_address(address)
    return false if ip.nil?

    trusted_networks.any? { |network| network.include?(ip) }
  end

  def trusted_networks
    @trusted_networks ||= ENV.fetch('TRUSTED_PROXY_CIDRS', DEFAULT_TRUSTED_CIDRS)
                             .split(',').map(&:strip).reject(&:empty?)
                             .map { |cidr| IPAddr.new(cidr) }
  end

  # An IPv4-mapped IPv6 address (::ffff:10.0.0.1) is how a dual-stack listener
  # reports an IPv4 peer. Compared as-is it fails to match an IPv4 network on
  # address family alone, so it is unmapped first.
  #
  # An entry that is not an address at all is not trusted, which is the safe
  # answer: it stops the walk and becomes the partition, rather than letting the
  # walk continue into text a client wrote.
  def ip_address(value)
    ip = IPAddr.new(value.to_s)
    ip.ipv4_mapped? ? ip.native : ip
  rescue IPAddr::InvalidAddressError, IPAddr::AddressFamilyError
    nil
  end

  # ---------------------------------------------------------------------------
  # Counting
  # ---------------------------------------------------------------------------

  # Spends one request from the partition's quota and reports what is left.
  def consume(partition)
    limit = max_requests
    count, _expire_set, ttl = tally(partition)

    Decision.new(allowed: count <= limit,
                 remaining: [limit - count, 0].max,
                 reset_after: [ttl, 1].max)
  rescue Redis::BaseError, ConnectionPool::TimeoutError => e
    # Fail open, loudly. The limiter exists so that one client cannot deny the
    # service to the rest; refusing every client because the counter is
    # unreachable would cause exactly the outage it is there to prevent. The
    # missing RateLimit field on the response is the honest signal that nothing
    # was counted.
    warn "rate limit unavailable, allowing request: #{e.class}: #{e.message}"
    Decision.new(allowed: true, remaining: nil, reset_after: nil)
  end

  # INCR creates the counter at 1 when it is absent, and EXPIRE NX sets the
  # window only on that first request -- so the window is anchored to a client's
  # first request and a client cannot extend its own window by continuing to
  # spend it. All three commands are one round trip and one atomic step, so two
  # threads cannot both read the same count.
  def tally(partition)
    key = counter_key(partition)
    window = window_seconds

    pool.with do |redis|
      redis.multi do |tx|
        tx.incr(key)
        tx.expire(key, window, nx: true)
        tx.ttl(key)
      end
    end
  end

  # Hashed for the reason Idempotency hashes its key: the partition is
  # client-influenced text, so a digest bounds the key length and keeps a
  # delimiter in the input from being read as one in the key.
  def counter_key(partition) = "ratelimit:v1:#{Digest::SHA256.hexdigest(partition)}"

  # draft-ietf-httpapi-ratelimit-headers-11 section 3: `q` is the quota and `w`
  # the window in seconds. It does not vary by client, so it does not take one.
  def policy_field = format('"%s";q=%d;w=%d', POLICY_NAME, max_requests, window_seconds)
end
