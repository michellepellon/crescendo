# ABOUTME: Integration tests for the bounds on an inbound request body.
# ABOUTME: Drives the real app, so the declared-length check and the bounded read are both exercised.

# frozen_string_literal: true

require_relative '../test_helper'

# The limits under test are constants on the application, so it has to be
# loaded before the class body below reads one -- APITest#app would otherwise
# not require it until the first request.
require File.join(TestSupport::ROOT, 'api.rb')

# SEC-2. Puma serves five threads from one heap, so the memory a request can
# claim before it is judged is the memory five concurrent unauthenticated
# clients can claim between them. These assertions are about the size of the
# body, never about what is in it -- a body that is refused must be refused
# before anything looks at its contents.
class RequestBodyBoundsTest < APITest
  LIMIT = API::MAX_BODY_BYTES

  # Valid JSON of an exact byte length. JSON tolerates trailing whitespace, so
  # padding changes the size without changing the document -- which is what
  # makes a size assertion a size assertion.
  def body_of(bytes)
    json = JSON.generate(valid_clinic)
    raise ArgumentError, "#{bytes} is smaller than the smallest valid clinic" if bytes < json.bytesize

    json + (' ' * (bytes - json.bytesize))
  end

  def test_a_body_at_the_limit_is_accepted
    post '/v1/clinics', body_of(LIMIT), 'CONTENT_TYPE' => 'application/json'

    assert_equal 201, last_response.status
  end

  def test_a_body_one_byte_over_the_limit_is_refused
    post '/v1/clinics', body_of(LIMIT + 1), 'CONTENT_TYPE' => 'application/json'

    assert_equal 413, last_response.status
    assert_equal 'application/problem+json', last_response.headers['content-type']
    assert_equal "#{API::BASE_URL}/problems/content-too-large", json_body['type']
  end

  # The whole point of SEC-2 is that the refusal happens before the read. A
  # declared length over the limit and a body under it can only produce a 413
  # if the decision was made from CONTENT_LENGTH alone.
  def test_an_oversized_declared_length_is_refused_without_reading_the_body
    post '/v1/clinics', '{}', 'CONTENT_TYPE' => 'application/json',
                              'CONTENT_LENGTH' => (LIMIT + 1).to_s

    assert_equal 413, last_response.status
  end

  # And the mirror image: a request that understates its length, which is also
  # what a chunked request with no CONTENT_LENGTH at all looks like to the
  # declared-length check. The read itself has to be bounded or nothing is.
  def test_an_understated_declared_length_does_not_buy_an_unbounded_read
    post '/v1/clinics', body_of(LIMIT * 2), 'CONTENT_TYPE' => 'application/json',
                                            'CONTENT_LENGTH' => '2'

    assert_equal 413, last_response.status
  end

  def test_the_bound_applies_to_every_method_that_takes_a_body
    id, etag = create_clinic!

    header 'If-Match', etag
    put "/v1/clinics/#{id}", body_of(LIMIT + 1), 'CONTENT_TYPE' => 'application/json'
    assert_equal 413, last_response.status

    header 'If-Match', etag
    patch "/v1/clinics/#{id}", body_of(LIMIT + 1), 'CONTENT_TYPE' => 'application/merge-patch+json'
    assert_equal 413, last_response.status
  end

  # The stdlib default is 100. Asserting against a document nested deeper than
  # our own ceiling but far shallower than the stdlib's is what distinguishes a
  # bound we chose from one we inherited.
  def test_nesting_is_bounded_by_our_own_ceiling_not_the_stdlib_default
    depth = API::MAX_JSON_NESTING + 4
    post '/v1/clinics', ('[' * depth) + (']' * depth), 'CONTENT_TYPE' => 'application/json'

    assert_equal 400, last_response.status
    assert_equal "#{API::BASE_URL}/problems/malformed-json", json_body['type']
  end

  def test_a_document_nested_as_deep_as_a_real_clinic_still_parses
    post_json '/v1/clinics', valid_clinic(hours: [{ 'day' => 'monday', 'opens' => '08:00', 'closes' => '17:00' }])

    assert_equal 201, last_response.status
  end
end
