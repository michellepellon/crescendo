# ABOUTME: RFC 9457 problem+json error bodies, with one registry of problem types.
# ABOUTME: Every non-2xx the API emits is built here, so the shape cannot drift.

# frozen_string_literal: true

require 'json'

# RFC 9457 (July 2023), which obsoletes RFC 7807.
#
# The `type` URI is the stable identifier clients branch on -- `title` and
# `detail` are prose and may be reworded at any time. Keeping every type in one
# constant below is what makes that promise checkable.
module Problem
  MEDIA_TYPE = 'application/problem+json'

  # RFC 9457 3.1.1: type is a URI reference identifying the problem type, and
  # SHOULD dereference to human-readable documentation. Ours live under the API
  # host so they resolve to the published docs.
  def self.base_uri = "#{ENV.fetch('API_BASE_URL', 'http://localhost:1812').chomp('/')}/problems"

  # slug => [status, title]. The IANA HTTP Problem Types registry contains no
  # validation or idempotency types, so these are ours to mint and document.
  TYPES = {
    validation_error: [422, 'Your request is not valid.'],
    malformed_json: [400, 'The request body is not valid JSON.'],
    unsupported_media_type: [415, 'Unsupported media type.'],

    # RFC 9110 15.5.14. The status was called 'Payload Too Large' in RFC 7231
    # and renamed when 9110 obsoleted it; the number is what clients branch on,
    # so the current name is the one to carry.
    content_too_large: [413, 'Content Too Large'],

    # RFC 9110 15.5.2 calls 401 "Unauthorized", which has always been a
    # misnomer: it means unauthenticated. 401 and 403 are kept as separate
    # types because the client's correct response differs -- sign in, versus
    # stop asking -- and a client that cannot tell them apart retries forever.
    unauthenticated: [401, 'Authentication required.'],

    # Deliberately identical in shape for every cause. Identity distinguishes an
    # unknown account from a wrong password from a locked one and the server
    # logs which, but saying it out loud turns the sign-in form into a directory
    # of who works here.
    invalid_credentials: [401, 'Those credentials are not valid.'],

    # RFC 9110 15.5.4. "We know who you are and the answer is still no."
    forbidden: [403, 'You do not have permission to do that.'],

    # Two writers touched the same rows inside overlapping transactions. Unlike
    # a failed precondition, nobody predicted this and retrying is reasonable,
    # so it gets its own type rather than being folded into 412.
    conflict: [409, 'The request conflicted with a concurrent change.'],

    not_found: [404, 'Not Found'],
    method_not_allowed: [405, 'Method Not Allowed'],
    precondition_required: [428, 'If-Match required.'],
    precondition_failed: [412, 'The precondition in If-Match failed.'],
    invalid_cursor: [400, 'The pagination cursor is not valid.'],
    invalid_parameter: [400, 'A query parameter is not valid.'],

    # RFC 6585 section 4. The accompanying Retry-After is RFC 9110 section
    # 10.2.3; the RateLimit fields that go with it are an Internet-Draft and
    # are described as one wherever they appear.
    too_many_requests: [429, 'Too Many Requests'],

    # The Idempotency-Key draft (draft-ietf-httpapi-idempotency-key-header-07,
    # expired 2026-04-18) specifies these three codes in section 2.7. We follow
    # it because it is the only written convention, not because it is a
    # standard -- the OpenAPI description says as much.
    idempotency_key_reused: [422, 'Idempotency-Key is already used.'],
    idempotency_key_conflict: [409, 'A request is outstanding for this Idempotency-Key.'],
    idempotency_key_invalid: [400, 'Idempotency-Key is not valid.'],

    # No 503 type. /health/ready is the only thing that reports a dependency
    # outage, and it answers with a plain health body because the status code is
    # the whole contract there -- probes and load balancers never read the body.
    # Registering a type nothing emits would put a response in the OpenAPI
    # description that a client can never actually receive.
    internal_error: [500, 'Internal Server Error']
  }.freeze

  # Returns [status, body_json]. The caller sets the content type, because Roda
  # owns the response object.
  #
  # RFC 9457 3.1.2 requires the `status` member to equal the real HTTP status,
  # so it is derived here rather than passed in and trusted.
  def self.build(slug, detail: nil, instance: nil, **extensions)
    status, title = TYPES.fetch(slug) { raise ArgumentError, "unknown problem type: #{slug}" }

    body = { 'type' => "#{base_uri}/#{slug.to_s.tr('_', '-')}", 'title' => title, 'status' => status }
    body['detail'] = detail if detail
    body['instance'] = instance if instance

    # RFC 9457 3.2: consumers must ignore extensions they do not recognise, so
    # adding one is always backward compatible.
    extensions.each { |k, v| body[k.to_s] = v unless v.nil? }

    [status, JSON.generate(body)]
  end

  # How many errors a single response will carry. RFC 9457 section 3 says a
  # problem document should describe the problem most relevant to the client
  # rather than every one, and section 3.1 warns against putting more in a
  # document than the client needs -- an unbounded array does both wrongs at
  # once, and makes the response size a function of the request's contents.
  #
  # Twenty is more than the field count of the largest document this API
  # accepts, so a client filling in one form still sees every one of its own
  # mistakes; only an array-shaped attack reaches the cap.
  MAX_ERRORS = 20

  # The validation-errors extension. RFC 9457 section 3 uses exactly this shape
  # in its own example -- an `errors` array of {detail, pointer} -- but does not
  # register it, so it is documented in our OpenAPI description as ours.
  #
  # `error_count` and `truncated` are part of that extension. Reporting a
  # capped list without saying it is capped would let a client conclude it had
  # fixed everything when it had fixed the first twenty things.
  def self.validation(errors, instance: nil)
    reported = errors.first(MAX_ERRORS)

    build(:validation_error,
          detail: "#{errors.length} field#{'s' unless errors.length == 1} failed validation.",
          instance: instance,
          errors: reported.map { |e| { 'detail' => e[:detail], 'pointer' => e[:pointer] } },
          error_count: errors.length,
          truncated: errors.length > reported.length)
  end
end
