# ABOUTME: One pooled Redis connection factory for every module that needs Redis.
# ABOUTME: Exists because redis-rb 5 made a shared connection unsafe across threads.

# frozen_string_literal: true

require 'connection_pool'
require 'redis'

# Redis connections, pooled.
#
# redis-rb 5 removed the mutex that used to make a single `Redis` instance safe
# to share between threads. Puma serves five threads from one process, so a
# shared instance means two requests can write commands onto the same socket and
# read each other's replies -- a session resolving to the wrong user, an
# idempotency record answering the wrong request. It is rare, load-dependent,
# and would be extremely unpleasant to diagnose from a bug report.
#
# One module rather than a copy of these six lines in each caller: there are
# three, they all want the same thing, and a pool that is right in two places
# and wrong in the third is the failure this prevents.
#
# Each caller gets its OWN pool rather than sharing one, because a slow
# operation in one area should not starve another of connections. What is shared
# is the definition, not the connections.
module RedisPool
  # Sized to Puma's thread count, so a request never queues for a connection
  # that could have existed. The timeout is short: waiting a long time for a
  # connection is not meaningfully better than failing.
  DEFAULT_SIZE = 5
  DEFAULT_TIMEOUT = 2

  module_function

  def url = ENV.fetch('REDIS_URL', 'redis://localhost:6379/0')

  def build(size: nil, timeout: DEFAULT_TIMEOUT)
    ConnectionPool.new(size: Integer(size || ENV.fetch('REDIS_POOL', DEFAULT_SIZE)), timeout: timeout) do
      Redis.new(url: url, timeout: timeout)
    end
  end
end
