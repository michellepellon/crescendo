# ABOUTME: ETag generation and RFC 9110 precondition evaluation for If-Match/If-None-Match.
# ABOUTME: Emits strong ETags only, because If-Match is defined to compare strongly.

# frozen_string_literal: true

require 'digest'

# RFC 9110 section 13.
#
# The single most important rule here: If-Match uses the STRONG comparison
# function (13.1.1), under which `W/"1"` does not even match itself. An API that
# serves weak ETags and asks for If-Match has silently broken optimistic
# concurrency -- every write fails its precondition. So nothing in this module
# ever produces a weak validator.
module Conditional
  ANY = '*'

  module_function

  # The clinics table carries a version column incremented by every write, so
  # the version *is* the entity tag -- no hashing of the representation, no
  # chance of two different states sharing a tag.
  def clinic_etag(version) = %("#{version}")

  # A collection has no version column. Digesting the (id, version) pairs of the
  # page gives a tag that changes when any member on that page changes, which is
  # what a client revalidating the page cares about.
  def collection_etag(rows)
    material = rows.map { |r| "#{r[:id]}:#{r[:version]}" }.join("\n")
    %("#{Digest::SHA256.hexdigest(material)[0, 32]}")
  end

  def static_etag(content) = %("#{Digest::SHA256.hexdigest(content)[0, 32]}")

  # Splits a field value into entity tags. The list form is `"*" / #entity-tag`,
  # and RFC 9110 13.1.1/13.1.2 declare a list mixing `*` with real tags
  # syntactically invalid, so `*` anywhere is treated as `*`.
  def parse_tags(header)
    return nil if header.nil? || header.strip.empty?
    return [ANY] if header.strip == ANY

    header.split(',').map(&:strip).reject(&:empty?)
  end

  # RFC 9110 8.8.3.2: both opaque-tags match character-by-character AND neither
  # is weak. A weak tag can never satisfy a strong comparison, including against
  # an identical weak tag.
  def strong_match?(candidate, current)
    return false if candidate.start_with?('W/') || current.start_with?('W/')

    candidate == current
  end

  # RFC 9110 8.8.3.2: opaque-tags match, regardless of either being weak.
  def weak_match?(candidate, current)
    candidate.delete_prefix('W/') == current.delete_prefix('W/')
  end

  # Evaluates preconditions in the order RFC 9110 13.2.2 mandates, for the two
  # fields this API supports. The order is not cosmetic: If-Match is evaluated
  # first and, when it fails, If-None-Match is never reached.
  #
  # Returns one of:
  #   :proceed            -- run the method
  #   :not_modified       -- 304, GET/HEAD only
  #   :precondition_failed -- 412
  #   :precondition_required -- 428, our policy for an unsafe method with no If-Match
  #
  # `current_etag` is nil when the resource does not exist.
  def evaluate(if_match:, if_none_match:, current_etag:, safe_method:, require_if_match: false)
    match = parse_tags(if_match)
    none  = parse_tags(if_none_match)

    # RFC 9110 says nothing about a server *requiring* If-Match; 428 is RFC 6585
    # section 3, and demanding it is our policy. It is the right policy for a
    # resource whose whole point is that two coordinators edit it: an
    # unconditional PUT is a lost update waiting to happen.
    return :precondition_required if require_if_match && match.nil?

    # Step 1: If-Match, strong comparison.
    unless match.nil?
      satisfied =
        if match.include?(ANY)
          !current_etag.nil?
        else
          !current_etag.nil? && match.any? { |t| strong_match?(t, current_etag) }
        end
      return :precondition_failed unless satisfied
    end

    # Step 3: If-None-Match, weak comparison. Reached only when If-Match passed
    # or was absent.
    unless none.nil?
      matched =
        if none.include?(ANY)
          !current_etag.nil?
        else
          !current_etag.nil? && none.any? { |t| weak_match?(t, current_etag) }
        end
      # 13.1.2: false means 304 for GET/HEAD, 412 for everything else.
      return safe_method ? :not_modified : :precondition_failed if matched
    end

    :proceed
  end
end
