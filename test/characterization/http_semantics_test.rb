# ABOUTME: Records current HTTP edge behavior exactly as it is, right or wrong.
# ABOUTME: Temporary scaffolding -- Phase 4 changes these deliberately, one at a time.

# frozen_string_literal: true

require_relative '../test_helper'

# CHARACTERIZATION TESTS. These are not a statement of what the API should do.
# They are a statement of what it does today, so that a refactor which changes
# behavior fails loudly instead of drifting.
#
# Several assertions below record behavior that is WRONG. Each one names the RFC
# it violates and carries a CHANGES-IN-PHASE-4 marker. When that phase lands,
# the correct move is to edit the assertion in the same commit as the fix, so
# the diff shows the contract change on one screen.
#
# Delete this file once every marker is resolved and the behavior is covered by
# a better-placed test.
class HTTPMethodSemanticsCharacterization < APITest
  # RFC 9110 section 9.3.2: HEAD is identical to GET except that the server MUST
  # NOT send content. A server that supports GET is expected to support HEAD.
  #
  # CHANGES-IN-PHASE-4: should become 200 with headers and an empty body.
  def test_head_on_a_collection_is_currently_rejected
    head '/v1/clinics'

    assert_equal 405, last_response.status,
                 'recorded as-is: HEAD is unrouted and falls through to the method-not-allowed branch'
    assert_equal 'GET, POST', last_response.headers['allow']
  end

  def test_head_on_a_member_is_currently_rejected
    id, = create_clinic!
    head "/v1/clinics/#{id}"

    assert_equal 405, last_response.status
  end

  # Discovered while writing this file: the two branches disagree. Under /v1 an
  # unmatched method falls through to method_not_allowed! and yields 405, but
  # under /health it falls past the branch entirely and yields 404. Same cause,
  # two answers, depending on which subtree you are in.
  #
  # CHANGES-IN-PHASE-4: fixed as a side effect of supporting HEAD properly.
  def test_head_on_health_is_a_404_not_a_405
    head '/health/live'

    assert_equal 404, last_response.status,
                 'recorded as-is: the health subtree has no method-not-allowed fallthrough'
    assert_nil last_response.headers['allow']
  end

  # RFC 9110 section 9.3.7: OPTIONS requests the communication options for a
  # resource. A 405 carrying Allow is not conformant but is at least honest
  # about the method set.
  #
  # CHANGES-IN-PHASE-4: should become 204 with Allow.
  def test_options_is_currently_a_405_that_carries_allow
    options '/v1/clinics'

    assert_equal 405, last_response.status
    assert_equal 'GET, POST', last_response.headers['allow'],
                 'the Allow header is already correct even though the status is not'
  end

  def test_options_on_a_member_carries_the_member_method_set
    id, = create_clinic!
    options "/v1/clinics/#{id}"

    assert_equal 405, last_response.status
    assert_equal 'GET, PUT, PATCH, DELETE', last_response.headers['allow']
  end

  def test_unknown_methods_are_rejected_with_allow
    request '/v1/clinics', method: 'TRACE'

    assert_equal 405, last_response.status
    assert_equal 'GET, POST', last_response.headers['allow']
  end
end

class ContentNegotiationCharacterization < APITest
  # RFC 9110 section 12.5.1 permits a server to disregard Accept and respond
  # anyway, so this is a SHOULD-level gap rather than a violation -- but it is
  # dishonest negotiation, and section 4 of the engagement brief asks for 406
  # when we mean it.
  #
  # CHANGES-IN-PHASE-4: decide the house rule, then either 406 or document the
  # deliberate disregard.
  def test_accept_is_currently_ignored_entirely
    header 'Accept', 'application/xml'
    get '/v1/clinics'

    assert_equal 200, last_response.status,
                 'recorded as-is: the API sends JSON regardless of what the client will accept'
    assert_equal 'application/json', last_response.headers['content-type']
  end

  def test_a_completely_unsatisfiable_accept_still_gets_json
    header 'Accept', 'image/png'
    get '/v1/clinic-statuses'

    assert_equal 200, last_response.status
  end

  # Content-Type, unlike Accept, IS enforced. Recorded to make the asymmetry
  # explicit: we are strict about what we receive and lax about what we send.
  def test_content_type_is_enforced_on_writes
    post '/v1/clinics', JSON.generate(valid_clinic), 'CONTENT_TYPE' => 'text/plain'

    assert_equal 415, last_response.status
  end

  # RFC 5789 section 3.1: a server SHOULD send Accept-Patch on a 415 response to
  # a PATCH, so the client can discover the supported patch format.
  #
  # CHANGES-IN-PHASE-4: add Accept-Patch.
  def test_a_415_on_patch_does_not_currently_advertise_accept_patch
    id, etag = create_clinic!
    header 'If-Match', etag
    patch "/v1/clinics/#{id}", '{}', 'CONTENT_TYPE' => 'application/json'

    assert_equal 415, last_response.status
    assert_nil last_response.headers['accept-patch']
  end
end

class ProblemDocumentCharacterization < APITest
  # RFC 9457 section 3.1.1: the type URI SHOULD, when dereferenced, provide
  # human-readable documentation for the problem type. Ours resolve to 404.
  #
  # CHANGES-IN-PHASE-4: serve the problem namespace, or point type at a URI that
  # actually resolves.
  def test_problem_type_uris_do_not_currently_resolve
    post_json '/v1/clinics', valid_clinic(capacity: -1)
    assert_equal 422, last_response.status

    type = json_body['type']
    assert type.start_with?('https://api.crescendoaba.com/problems/')

    get URI.parse(type).path
    assert_equal 404, last_response.status,
                 'recorded as-is: every problem type URI is a dead link'
  end

  # SEC-3, resolved in Phase 2: both the input array and the errors array are
  # bounded, so the response no longer scales with the request. The 500-entry
  # array is rejected as an array, which is one error rather than the 1,500 its
  # members would have produced.
  def test_validation_errors_are_bounded_independently_of_the_input
    hours = Array.new(500) { { 'day' => 'notaday', 'opens' => 'x', 'closes' => 'y' } }
    post_json '/v1/clinics', valid_clinic(hours: hours)

    assert_equal 422, last_response.status
    assert_equal ['/hours'], json_body['errors'].map { |e| e['pointer'] }
    assert_operator json_body['errors'].length, :<=, Problem::MAX_ERRORS
    assert_equal false, json_body['truncated']
  end

  # And the ceiling itself, reached without any one array feeding it: every
  # unknown member is its own error, so a body of many unknown members is the
  # shape that exercises the cap in Problem.validation rather than the bound in
  # Clinic.
  def test_the_errors_array_is_capped_and_declares_it
    unknown = (1..200).to_h { |i| ["unknown_field_#{i}", 'x'] }
    post_json '/v1/clinics', valid_clinic.merge(unknown)

    assert_equal 422, last_response.status
    assert_equal Problem::MAX_ERRORS, json_body['errors'].length
    assert_equal true, json_body['truncated']
    assert_equal 200, json_body['error_count']
  end

  # SEC-7, resolved in Phase 2: `detail` is a fixed sentence plus the position
  # the parser reported. It no longer carries the parser's own wording or a
  # fragment of the body that provoked it.
  def test_malformed_json_detail_is_a_fixed_message_and_a_position
    post '/v1/clinics', '{"name": ', 'CONTENT_TYPE' => 'application/json'

    assert_equal 400, last_response.status
    assert_equal 'The request body is not valid JSON at line 1, column 10.', json_body['detail']
    refute_includes json_body['detail'], 'unexpected',
                    'the parser is not the one describing the failure any more'
  end
end

class CachingCharacterization < APITest
  # SEC-6, resolved. When these were first recorded the API was open and
  # /v1/clinic-statuses was `public, max-age=300`. Authentication landed, and a
  # `public` directive on a response that now requires a session is a
  # shared-cache poisoning bug, so it became `private`.
  #
  # The two genuinely public documents below stay public: the api-catalog and
  # the OpenAPI description require no session and are identical for everyone.
  def test_current_cache_control_by_route
    expected = {
      '/health/live' => 'no-store',
      '/health/ready' => 'no-store',
      '/v1/clinics' => 'no-store',
      '/v1/clinic-statuses' => 'private, max-age=300',
      '/.well-known/api-catalog' => 'public, max-age=86400',
      '/openapi.json' => 'public, max-age=86400'
    }

    expected.each do |path, directive|
      get path
      assert_equal directive, last_response.headers['cache-control'], "cache-control changed for #{path}"
    end
  end

  # No response declares Vary. Recorded so that adding authentication without
  # adding Vary fails here rather than in a proxy.
  def test_no_response_currently_declares_vary
    ['/v1/clinics', '/v1/clinic-statuses', '/.well-known/api-catalog'].each do |path|
      get path
      assert_nil last_response.headers['vary'], "#{path} unexpectedly declares Vary"
    end
  end

  def test_security_headers_are_uniform_across_every_route
    ['/health/live', '/v1/clinics', '/openapi.json'].each do |path|
      get path
      assert_equal 'nosniff', last_response.headers['x-content-type-options']
      assert_equal 'no-referrer', last_response.headers['referrer-policy']
      assert_equal "default-src 'none'; frame-ancestors 'none'",
                   last_response.headers['content-security-policy']
      assert_equal 'max-age=63072000; includeSubDomains',
                   last_response.headers['strict-transport-security']
    end
  end
end

class RequestBoundsCharacterization < APITest
  # SEC-2, resolved in Phase 2: the body is bounded before it is read. A 2 MB
  # request is now refused on its declared length, so the name-length rule that
  # used to catch it is never reached and the 2 MB is never buffered.
  def test_a_large_body_is_refused_on_size_before_it_is_read
    body = JSON.generate(valid_clinic(name: 'A' * 2_000_000))
    post '/v1/clinics', body, 'CONTENT_TYPE' => 'application/json'

    assert_equal 413, last_response.status,
                 'RFC 9110 15.5.14 -- refused on size, before any field-level rule runs'
    refute json_body.key?('errors'), 'a size refusal must not report field-level validation'
  end

  # Deep nesting is rejected by a limit this API states rather than by whatever
  # the stdlib happens to default to. 200 levels was over the old inherited
  # ceiling of 100 and is over the chosen one too, so the status is unchanged
  # and the reason for it is not.
  def test_deep_nesting_is_rejected_by_our_own_ceiling
    post '/v1/clinics', "#{'[' * 200}#{']' * 200}", 'CONTENT_TYPE' => 'application/json'

    assert_equal 400, last_response.status
  end

  def test_an_empty_body_is_rejected
    post '/v1/clinics', '', 'CONTENT_TYPE' => 'application/json'

    assert_equal 400, last_response.status
  end

  # No limit on how many rows a client can ask for beyond MAX_LIMIT, which is
  # enforced. Recorded as the one bound that IS present.
  def test_page_size_is_bounded
    get '/v1/clinics?limit=201'
    assert_equal 400, last_response.status

    get '/v1/clinics?limit=200'
    assert_equal 200, last_response.status
  end
end

class IdempotencyKeyCharacterization < APITest
  # draft-ietf-httpapi-idempotency-key-header-07 section 2.1 defines the field
  # as a Structured Field String (RFC 9651 section 3.3.3), which is quoted on
  # the wire. We compare the raw header value instead, so the quoted and bare
  # forms are two different keys.
  #
  # The draft expired 2026-04-18, so this is conformance with a dead document --
  # worth fixing for interoperability, not because it is binding.
  #
  # CHANGES-IN-PHASE-4: parse the field, then compare.
  def test_quoted_and_bare_keys_are_currently_distinct
    require_redis!

    post_json '/v1/clinics', valid_clinic, 'HTTP_IDEMPOTENCY_KEY' => 'shared-key'
    assert_equal 201, last_response.status
    first_id = json_body['id']

    post_json '/v1/clinics', valid_clinic, 'HTTP_IDEMPOTENCY_KEY' => '"shared-key"'
    assert_equal 201, last_response.status
    refute_equal first_id, json_body['id'],
                 'recorded as-is: the quoted sf-string form is treated as a different key entirely'

    assert_equal 2, Store.count_clinics
  end

  # The header is optional. Recorded because making it mandatory on POST would
  # be a breaking change for every existing caller.
  def test_the_header_remains_optional
    post_json '/v1/clinics', valid_clinic
    assert_equal 201, last_response.status
  end

  # No response header tells a client its request was replayed rather than
  # executed. The draft defines none, so this is a deliberate absence.
  def test_a_replay_is_indistinguishable_from_the_original_response
    require_redis!

    post_json '/v1/clinics', valid_clinic, 'HTTP_IDEMPOTENCY_KEY' => 'replay-probe'
    original = last_response.headers.to_h

    post_json '/v1/clinics', valid_clinic, 'HTTP_IDEMPOTENCY_KEY' => 'replay-probe'
    replayed = last_response.headers.to_h

    assert_equal original['location'], replayed['location']
    assert_equal original['etag'], replayed['etag']
    assert_nil replayed['idempotency-replayed']
  end
end

class ErrorSurfaceCharacterization < APITest
  # An unhandled exception must not leak internals.
  #
  # The storage layer is broken for real -- pointed at an unopenable path --
  # rather than stubbed. Mocking our own internals would freeze the design this
  # engagement exists to change, and would test the stub rather than the error
  # handler. The exception this produces is a genuine DuckDB::Error carrying a
  # filesystem path, which is exactly the kind of detail that must not escape.
  def test_an_internal_error_leaks_nothing
    original = ENV.fetch('DUCKDB_PATH')
    begin
      Store.reset!
      ENV['DUCKDB_PATH'] = '/nonexistent/directory/leaky.duckdb'
      get '/v1/clinics'
    ensure
      ENV['DUCKDB_PATH'] = original
      Store.reset!
    end

    assert_equal 500, last_response.status
    assert_equal 'application/problem+json', last_response.headers['content-type']

    body = last_response.body
    refute_includes body, 'nonexistent', 'the filesystem path must not reach the client'
    refute_includes body, 'leaky.duckdb'
    refute_includes body, 'DuckDB'
    refute_includes body, 'api.rb'
    refute_includes body, 'lib/store'
    assert_equal 'Internal Server Error', json_body['title']
    assert_equal 500, json_body['status']
  end

  def test_unknown_paths_produce_problem_documents_not_html
    ['/nope', '/v1/nope', '/v1/clinics/does-not-exist'].each do |path|
      get path
      assert_equal 404, last_response.status, path
      assert_equal 'application/problem+json', last_response.headers['content-type'], path
    end
  end

  # BUG-1, found writing this file and fixed in Phase 2. `r.on String` consumes
  # one segment as the id, then no verb matcher can match because segments
  # remain -- so the request used to land in method_not_allowed! and be told
  # "GET is not allowed here" by a response whose Allow header listed GET.
  #
  # A path with unconsumed segments names a resource that does not exist, which
  # is RFC 9110 15.5.5, not 15.5.6. The method was never the problem.
  def test_a_deep_nonsense_path_is_a_missing_resource_not_a_wrong_method
    get '/v1/clinics/x/y/z'

    assert_equal 404, last_response.status
    assert_nil last_response.headers['allow'],
               'a 404 makes no claim about methods, so it advertises no method set'
  end
end
