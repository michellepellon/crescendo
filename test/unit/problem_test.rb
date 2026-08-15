# ABOUTME: Tests for RFC 9457 problem+json bodies and the problem type registry.
# ABOUTME: Guards the invariants clients are entitled to rely on.

# frozen_string_literal: true

require 'minitest/autorun'
require 'json'

# Set unconditionally, not with ||=: the container image ships an API_BASE_URL
# default, and a test asserting on the problem namespace has to own the input
# rather than inherit whatever the environment happens to say.
ENV['API_BASE_URL'] = 'https://api.crescendoaba.com'
require_relative '../../lib/problem'

class ProblemTest < Minitest::Test
  def build(slug, **kwargs)
    status, body = Problem.build(slug, **kwargs)
    [status, JSON.parse(body)]
  end

  def test_media_type_is_the_registered_one
    assert_equal 'application/problem+json', Problem::MEDIA_TYPE
  end

  # RFC 9457 3.1.2: the status member MUST equal the real HTTP status. Deriving
  # it from the registry rather than accepting it from the caller is what makes
  # that impossible to get wrong, so assert the two never diverge.
  def test_status_member_always_matches_the_http_status
    Problem::TYPES.each_key do |slug|
      status, body = build(slug)
      assert_equal status, body['status'], "#{slug} reports a status that disagrees with its HTTP status"
    end
  end

  def test_every_type_has_a_dereferenceable_uri
    Problem::TYPES.each_key do |slug|
      _status, body = build(slug)
      assert body['type'].start_with?('https://api.crescendoaba.com/problems/'),
             "#{slug} does not resolve under the documented problem namespace"
      refute_includes body['type'], '_', 'type URIs use hyphens, not underscores'
    end
  end

  def test_every_type_has_a_title
    Problem::TYPES.each_key do |slug|
      _status, body = build(slug)
      refute_nil body['title']
      refute_empty body['title']
    end
  end

  def test_unknown_type_raises_rather_than_inventing_one
    assert_raises(ArgumentError) { Problem.build(:no_such_problem) }
  end

  def test_detail_and_instance_are_optional
    _status, body = build(:not_found)
    refute body.key?('detail')
    refute body.key?('instance')

    _status, with_extras = build(:not_found, detail: 'No clinic with that id.', instance: '/v1/clinics/x')
    assert_equal 'No clinic with that id.', with_extras['detail']
    assert_equal '/v1/clinics/x', with_extras['instance']
  end

  def test_extensions_are_merged_and_nils_dropped
    _status, body = build(:not_found, retry_after: 30, ignored: nil)
    assert_equal 30, body['retry_after']
    refute body.key?('ignored')
  end

  # ---------------------------------------------------------------------------
  # The validation extension
  # ---------------------------------------------------------------------------

  def test_validation_uses_the_errors_extension_shape
    errors = [
      { pointer: '/name', detail: 'must be 1 to 200 characters' },
      { pointer: '/capacity', detail: 'must be between 0 and 10000' }
    ]
    status, body = Problem.validation(errors)
    parsed = JSON.parse(body)

    assert_equal 422, status
    assert_equal 422, parsed['status']
    assert_equal 2, parsed['errors'].length
    assert_equal '/name', parsed['errors'][0]['pointer']
    assert_equal 'must be 1 to 200 characters', parsed['errors'][0]['detail']
  end

  def test_validation_detail_counts_fields_grammatically
    _s, one = Problem.validation([{ pointer: '/name', detail: 'x' }])
    assert_includes JSON.parse(one)['detail'], '1 field failed'

    _s, two = Problem.validation([{ pointer: '/a', detail: 'x' }, { pointer: '/b', detail: 'y' }])
    assert_includes JSON.parse(two)['detail'], '2 fields failed'
  end

  # SEC-3. `errors` is the one member of a problem document that grows with the
  # input rather than with the number of distinct faults, so without a ceiling
  # the answer to an invalid array is bigger than the array. RFC 9457 section 3
  # asks for the problem most relevant to the client, not for every one.
  def test_the_errors_array_is_capped_and_declares_that_it_truncated
    errors = Array.new(5_000) { |i| { pointer: "/hours/#{i}/day", detail: 'must be a day name' } }
    _status, body = Problem.validation(errors)
    parsed = JSON.parse(body)

    assert_equal Problem::MAX_ERRORS, parsed['errors'].length
    assert_equal true, parsed['truncated']
    assert_equal 5_000, parsed['error_count']
  end

  # The indicator has to be present on both sides of the cap, or a client can
  # only tell truncation from a complete list by counting -- which is exactly
  # the reasoning that produced an unbounded array in the first place.
  def test_a_short_error_list_says_so_rather_than_staying_silent
    _status, body = Problem.validation([{ pointer: '/name', detail: 'x' }])
    parsed = JSON.parse(body)

    assert_equal false, parsed['truncated']
    assert_equal 1, parsed['error_count']
    assert_equal 1, parsed['errors'].length
  end

  # The bound is on the response, not on the diagnosis.
  def test_the_detail_still_counts_every_failure_not_the_reported_ones
    errors = Array.new(100) { |i| { pointer: "/f#{i}", detail: 'x' } }
    _status, body = Problem.validation(errors)

    assert_includes JSON.parse(body)['detail'], '100 fields failed'
  end

  # The idempotency codes come from an expired draft, so pin them: if someone
  # "modernizes" these to 409/409 the behavior silently stops matching the
  # documented convention.
  def test_idempotency_codes_follow_the_draft
    assert_equal 422, Problem::TYPES[:idempotency_key_reused].first,
                 'draft-ietf-httpapi-idempotency-key-header-07 section 2.7: reuse with a different payload is 422'
    assert_equal 409, Problem::TYPES[:idempotency_key_conflict].first,
                 'section 2.7: a request still in flight is 409'
  end

  def test_precondition_codes
    assert_equal 428, Problem::TYPES[:precondition_required].first, 'RFC 6585 section 3'
    assert_equal 412, Problem::TYPES[:precondition_failed].first, 'RFC 9110 section 15.5.13'
  end
end
