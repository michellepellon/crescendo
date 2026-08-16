# ABOUTME: The Crescendo HTTP API -- health, discovery, and the clinics resource.
# ABOUTME: Roda routing plus the conditional-request and idempotency semantics.

# frozen_string_literal: true

require 'date'
require 'json'
require 'roda'
require 'securerandom'
require 'uri'

require_relative 'lib/store'
require_relative 'lib/clinic'
require_relative 'lib/problem'
require_relative 'lib/conditional'
require_relative 'lib/idempotency'
require_relative 'lib/openapi'
require_relative 'lib/rate_limit'
require_relative 'lib/auth'
require_relative 'lib/org'

class API < Roda
  API_VERSION = 'v1'
  BASE_URL    = ENV.fetch('API_BASE_URL', 'http://localhost:1812').chomp('/')
  JSON_TYPE   = 'application/json'
  PATCH_TYPE  = 'application/merge-patch+json'
  LINKSET_TYPE = 'application/linkset+json'

  # A page a client did not ask to size. The maximum is a memory bound, not a
  # nicety: without it one request can ask for the whole table.
  DEFAULT_LIMIT = 25
  MAX_LIMIT     = 200

  # The largest request body this API will look at. A clinic document is two
  # dozen members: scalars whose longest is capped at 200 characters, and one
  # `hours` array of at most seven {day, opens, closes} entries. A generous
  # real body is under 2 KB, so 64 KiB is thirty times the worst legitimate
  # case and still small enough that five Puma threads each holding one costs
  # 320 KiB rather than whatever the client felt like sending.
  MAX_BODY_BYTES = 64 * 1024

  # JSON.parse's own default is 100 and was never chosen -- it was inherited,
  # which means a stdlib change could remove the only bound on how much stack
  # a request can consume. The deepest legitimate document is three levels
  # (object -> hours -> entry), so 16 is generous and explicit.
  MAX_JSON_NESTING = 16

  # Paths exempt from rate limiting. A liveness or readiness probe that gets a
  # 429 is read as an unhealthy container and the orchestrator kills it, so
  # limiting the probes would convert a burst of client traffic into the outage
  # the limiter exists to prevent. Neither endpoint touches anything a burst can
  # exhaust: /health/live touches nothing at all.
  #
  # The trailing slash is load-bearing: the exemption covers the endpoints under
  # the health subtree, not every path that happens to begin with those six
  # letters.
  UNLIMITED_PREFIX = '/health/'

  # Reading the system tz database is a one-off cost that would otherwise be
  # paid by whichever request happens to validate a time zone first -- and paid
  # twice if two arrive together under Puma's threads.
  Clinic.time_zones

  plugin :all_verbs
  plugin :halt
  plugin :hooks
  plugin :error_handler

  # response.set_cookie, for the session. Roda leaves this out of core, so
  # without the plugin the sign-in handler raises rather than failing to set a
  # cookie -- which is at least the loud kind of broken.
  plugin :cookies

  # current_user, require_capability! and the session lifecycle. Kept in its own
  # module so that "what protects this endpoint" is one greppable call rather
  # than a pattern each handler is trusted to remember.
  include Auth

  plugin :default_headers,
         'content-type' => JSON_TYPE,
         'x-content-type-options' => 'nosniff',
         'strict-transport-security' => 'max-age=63072000; includeSubDomains',
         'referrer-policy' => 'no-referrer',

         # An API serves no markup; lock the browser down entirely.
         'content-security-policy' => "default-src 'none'; frame-ancestors 'none'",

         # Safe default -- cacheable routes opt back in explicitly.
         'cache-control' => 'no-store'

  # An unhandled exception must not leak a backtrace or a SQL fragment to a
  # client. It is still logged in full, because a 500 nobody can diagnose is
  # worse than no 500 at all.
  error do |e|
    raise e if ENV['RACK_ENV'] == 'test' && ENV['RAISE_ERRORS'] == 'true'

    env['rack.errors'].write("#{e.class}: #{e.message}\n#{Array(e.backtrace).first(20).join("\n")}\n")
    env['rack.errors'].flush
    status, body = Problem.build(:internal_error, instance: request.path)
    response.status = status
    response['content-type'] = Problem::MEDIA_TYPE
    body
  end

  # ---------------------------------------------------------------------------
  # Response helpers
  # ---------------------------------------------------------------------------

  # Every non-2xx goes through here, so the content type and the body shape are
  # decided in exactly one place.
  def problem!(slug, detail: nil, **extra)
    status, body = Problem.build(slug, detail: detail, instance: request.path, **extra)
    respond_problem(status, body)
  end

  # Roda's verb matchers only match when the path is fully consumed, so a
  # request carrying extra segments reaches the end of a branch having matched
  # nothing -- and used to be answered "this method is not allowed here", with
  # an Allow header that listed the very method being refused.
  #
  # RFC 9110 15.5.6 against 15.5.5: a 405 asserts that the target resource
  # exists and does not support the method. Nothing exists below a clinic or
  # below the collection, so the method was never the problem and 404 is the
  # only honest answer. Called at the point where a branch runs out of
  # matchers, before any statement about methods is made.
  def not_found_if_deeper!(r)
    return if r.remaining_path.empty?

    problem!(:not_found, detail: 'No such resource.')
  end

  # RFC 9110 15.5.6: the origin server MUST generate an Allow header field in a
  # 405 response. A client that has to guess the supported methods is being made
  # to probe.
  def method_not_allowed!(allowed)
    response['allow'] = allowed.join(', ')
    problem!(:method_not_allowed,
             detail: "#{request.request_method} is not supported here. Allowed: #{allowed.join(', ')}.")
  end

  # Spends one request from this client's quota, reports the result in the
  # response fields, and refuses the request if the quota is gone.
  #
  # The fields come from draft-ietf-httpapi-ratelimit-headers-11 (23 May 2026,
  # expires 24 November 2026). That is an Internet-Draft, not an RFC: the field
  # names and their parameters can still change, so a client may use them to
  # pace itself but must not depend on them the way it depends on the status
  # code. They are emitted on every answer rather than only on a refusal,
  # because the only useful time to slow down is before being refused.
  def enforce_rate_limit!
    decision = RateLimit.consume(RateLimit.partition(request.env))
    response['ratelimit-policy'] = RateLimit.policy_field
    response['ratelimit'] = decision.field if decision.field
    return if decision.allowed?

    # RFC 6585 section 4 defines 429 and says the response ought to say how long
    # to wait; RFC 9110 section 10.2.3 defines Retry-After. The delay-seconds
    # form is used rather than a date, so the answer does not depend on whose
    # clock is right.
    response['retry-after'] = decision.reset_after.to_s
    problem!(:too_many_requests,
             detail: "Rate limit exceeded. Retry in #{decision.reset_after} seconds.")
  end

  def validation_problem!(errors)
    status, body = Problem.validation(errors, instance: request.path)
    respond_problem(status, body)
  end

  def respond_problem(status, body)
    response.status = status
    response['content-type'] = Problem::MEDIA_TYPE
    request.halt([status, response.headers.to_h, [body]])
  end

  def json!(status, payload, headers = {})
    response.status = status
    headers.each { |k, v| response[k] = v }
    JSON.generate(payload)
  end

  # ---------------------------------------------------------------------------
  # Request helpers
  # ---------------------------------------------------------------------------

  # Parses and type-checks the body in one place. A body that is valid JSON but
  # not an object is a client error we can describe precisely, rather than a
  # NoMethodError three layers down.
  def parse_body!(expected_type)
    declared = request.env['CONTENT_TYPE'].to_s.split(';').first.to_s.strip
    unless declared == expected_type
      problem!(:unsupported_media_type,
               detail: "This endpoint requires Content-Type: #{expected_type}. Received #{declared.empty? ? 'none' : declared}.")
    end

    raw = read_bounded_body!
    problem!(:malformed_json, detail: 'The request body is empty.') if raw.strip.empty?

    parsed = begin
      JSON.parse(raw, max_nesting: MAX_JSON_NESTING)
    rescue JSON::ParserError => e
      problem!(:malformed_json, detail: malformed_json_detail(e))
    end

    problem!(:validation_error, detail: 'The request body must be a JSON object.') unless parsed.is_a?(Hash)

    [raw, parsed]
  end

  # JSON::ParserError#message quotes a fragment of the offending input back at
  # the caller and names the parser's own expectations, which makes `detail` a
  # string the caller controls the contents of and a fingerprint of the parser
  # version. Neither is something a response should carry.
  #
  # The position is kept because it is the only part a client can act on -- it
  # already has the body, so a coordinate into it locates the fault without the
  # response repeating any of it -- and because two integers cannot carry
  # anything else. A parse failure without a position (the nesting limit is
  # one) simply says less.
  def malformed_json_detail(error)
    return 'The request body is not valid JSON.' if error.line.nil? || error.column.nil?

    "The request body is not valid JSON at line #{error.line}, column #{error.column}."
  end

  # Two bounds, because either one alone is bypassable.
  #
  # The declared length is checked first so that an oversized body is refused
  # without a byte of it being buffered -- that is the whole point, since the
  # cost being defended against is memory, not CPU.
  #
  # The read is then bounded too, because Content-Length is optional: a chunked
  # request (RFC 9112 7.1) carries none, and a request may simply lie. Reading
  # one byte past the limit is what distinguishes "exactly at the limit" from
  # "more than we will look at" without reading the rest of it.
  def read_bounded_body!
    declared = request.env['CONTENT_LENGTH'].to_s
    content_too_large! if declared.match?(/\A\d+\z/) && Integer(declared) > MAX_BODY_BYTES

    raw = request.body.read(MAX_BODY_BYTES + 1).to_s
    content_too_large! if raw.bytesize > MAX_BODY_BYTES

    raw
  end

  # RFC 9110 15.5.14: 413 Content Too Large, for a request whose content is
  # larger than the server is willing to process. The limit is stated because a
  # client that has to bisect its way to it is being made to probe.
  def content_too_large!
    problem!(:content_too_large,
             detail: "The request body may be at most #{MAX_BODY_BYTES} bytes.")
  end

  def symbolize(hash) = hash.to_h { |k, v| [k.to_sym, v] }

  # ---------------------------------------------------------------------------
  # The organization tree
  # ---------------------------------------------------------------------------

  # Org raises for the structural rules the database cannot hold. Translating
  # them here keeps every route from repeating the same three rescues, and keeps
  # the distinction the caller cares about: a wrong parent is the client's
  # mistake to fix, a lost race is not.
  # `destination` names the member the caller actually sent. A unit moves to a
  # parent_id and a clinic moves to an org_unit_id -- the same rule, the same
  # code, a different name on the wire -- and a pointer naming a member the
  # request never carried is worse than no pointer at all, because a client will
  # render the error against a field that does not exist and show nothing.
  def with_org_errors(destination: '/parent_id')
    yield
  rescue Org::WrongDepth, Org::Cycle, Org::BadDestination => e
    validation_problem!([{ pointer: destination, detail: e.message }])
  rescue Org::NotAMove => e
    validation_problem!([{ pointer: '/effective_from', detail: e.message }])
  rescue Org::Error => e
    # Deliberately pointerless: what is left covers failures that are about no
    # single member, such as an unknown unit type or a correction with no reason.
    problem!(:validation_error, detail: e.message)
  rescue Store::Conflict => e
    problem!(:conflict, detail: e.message)
  end

  def render_org_unit(unit)
    {
      'id' => unit[:id],
      'unit_type' => unit[:unit_type],
      'name' => unit[:name],
      'code' => unit[:code],
      'parent_id' => unit[:parent_id],
      # The path is ids, not names, so a client rendering a breadcrumb resolves
      # them against the collection rather than reading them out of the string.
      'path' => unit[:path],
      'depth' => unit[:depth],
      'is_root' => unit[:is_root] == true,
      'retired_at' => render_time(unit[:retired_at]),
      'created_at' => render_time(unit[:created_at]),
      'updated_at' => render_time(unit[:updated_at]),
      'version' => unit[:version]
    }
  end

  def render_org_type(type)
    {
      'code' => type[:code],
      'label' => type[:label],
      'description' => type[:description],
      'display_order' => type[:display_order],
      'depth' => type[:depth],
      'is_root' => type[:is_root],
      'requires_parent' => type[:requires_parent],
      'can_contain_units' => type[:can_contain_units],
      'can_contain_clinics' => type[:can_contain_clinics],
      'allows_leader' => type[:allows_leader],
      'counts_toward_rollup' => type[:counts_toward_rollup],
      'is_scope_assignable' => type[:is_scope_assignable],
      'retired_at' => render_time(type[:retired_at])
    }
  end

  def render_placement(placement)
    {
      'id' => placement[:id],
      'subject_kind' => placement[:subject_kind],
      'subject_id' => placement[:subject_id],
      'parent_id' => placement[:parent_id],
      'effective_from' => placement[:effective_from]&.strftime('%Y-%m-%d'),
      'effective_to' => placement[:effective_to]&.strftime('%Y-%m-%d'),
      'recorded_at' => render_time(placement[:recorded_at]),
      'recorded_by' => placement[:recorded_by],
      'superseded_at' => render_time(placement[:superseded_at]),
      'superseded_by' => placement[:superseded_by],
      'note' => placement[:note]
    }
  end

  def render_time(value) = value&.getutc&.strftime('%Y-%m-%dT%H:%M:%SZ')

  ORG_UNIT_WRITABLE = %w[unit_type name code parent_id effective_from].freeze
  ORG_UNIT_PATCHABLE = %w[name code].freeze

  def validate_org_unit(attrs)
    errors = []
    return [{ pointer: '', detail: 'must be a JSON object' }] unless attrs.is_a?(Hash)

    attrs.each_key do |key|
      next if ORG_UNIT_WRITABLE.include?(key)

      errors << { pointer: "/#{key}", detail: 'is not a known field' }
    end

    errors.concat(org_name_errors(attrs['name']))
    errors << { pointer: '/unit_type', detail: 'is required' } if attrs['unit_type'].to_s.empty?
    errors
  end

  # A patch may rename and nothing else.
  #
  # Compared against the ORIGINAL rendering rather than by key presence: render
  # emits every member including parent_id, so a merged document always has the
  # key and only a changed VALUE means the client tried to write it. Getting
  # this wrong let a parent_id through, which would have made PATCH a second
  # writer of the cache the whole design depends on being single-writer.
  def validate_org_unit_patch(merged, unit)
    original = render_org_unit(unit)
    errors = []

    merged.each do |key, value|
      next if ORG_UNIT_PATCHABLE.include?(key)
      next if original.key?(key) && original[key] == value

      detail = original.key?(key) ? 'is not writable; structure changes go through the move route' : 'is not a known field'
      errors << { pointer: "/#{key}", detail: detail }
    end

    errors.concat(org_name_errors(merged['name']))
    errors
  end

  def org_name_errors(name)
    return [{ pointer: '/name', detail: 'is required' }] if name.nil?
    return [{ pointer: '/name', detail: 'must be a string' }] unless name.is_a?(String)
    return [] if name.strip.length.between?(1, 200)

    [{ pointer: '/name', detail: 'must be 1 to 200 characters after trimming whitespace' }]
  end

  def parse_date!(value, pointer)
    return nil if value.nil?

    Date.iso8601(value.to_s)
  rescue ArgumentError, TypeError
    validation_problem!([{ pointer: pointer, detail: 'must be a date as YYYY-MM-DD' }])
  end

  def status_index
    Store.list_clinic_statuses(include_retired: true).to_h { |s| [s[:code], s] }
  end

  # Absolute, built from the configured base URL rather than from request
  # headers, so a spoofed Host cannot make the API advertise someone else's URL.
  def url_for(path, query = {})
    uri = URI.parse("#{BASE_URL}#{path}")
    uri.query = URI.encode_www_form(query) unless query.empty?
    uri.to_s
  end

  # RFC 8288. The URI goes in angle brackets and the whole field is a
  # comma-delimited list, so a URI containing a comma would corrupt it --
  # encode_www_form above percent-encodes those, which is what makes this safe.
  def link_header(links)
    links.map { |rel, href| %(<#{href}>; rel="#{rel}") }.join(', ')
  end

  def clinic_url(id) = url_for("/#{API_VERSION}/clinics/#{id}")

  # Evaluates preconditions and halts with the right status, or returns.
  def enforce_preconditions!(current_etag:, safe_method: false, require_if_match: false)
    outcome = Conditional.evaluate(
      if_match: request.env['HTTP_IF_MATCH'],
      if_none_match: request.env['HTTP_IF_NONE_MATCH'],
      current_etag: current_etag,
      safe_method: safe_method,
      require_if_match: require_if_match
    )

    case outcome
    when :proceed then nil
    when :not_modified
      # RFC 9110 15.4.5: a 304 carries the validators and no body.
      response['etag'] = current_etag if current_etag
      request.halt([304, response.headers.to_h, []])
    when :precondition_required
      problem!(:precondition_required,
               detail: 'This request must be conditional. Retry with If-Match set to the ETag from a GET of this resource.')
    when :precondition_failed
      problem!(:precondition_failed,
               detail: 'The resource has changed since the ETag you supplied. Re-read it and retry.')
    end
  end

  # Wraps an unsafe request in its Idempotency-Key record when the client sent
  # one. Without a key the block simply runs -- the header is optional, and
  # requiring it would break every ordinary client.
  def with_idempotency(raw_body)
    key = request.env['HTTP_IDEMPOTENCY_KEY']
    return yield if key.nil? || key.empty?

    digest = Idempotency.request_digest(raw_body, request.env['CONTENT_TYPE'].to_s)
    path = request.path
    method = request.request_method

    begin
      replay = Idempotency.claim(method, path, key, digest)
    rescue Idempotency::Mismatch
      problem!(:idempotency_key_reused,
               detail: 'This Idempotency-Key was used for a request with a different payload. Use a new key.')
    rescue Idempotency::Conflict
      problem!(:idempotency_key_conflict,
               detail: 'A request with this Idempotency-Key is still being processed. Retry shortly.')
    rescue Idempotency::Error => e
      problem!(:idempotency_key_invalid, detail: e.message)
    end

    if replay
      replay.headers.each { |k, v| response[k] = v }
      return request.halt([replay.status, response.headers.to_h, [replay.body]])
    end

    # `ensure` with a flag rather than `rescue`, because the common failure here
    # is not an exception: a rejected request halts, and Roda halts by throwing.
    # A throw walks straight past `rescue StandardError`, which would leave the
    # claim held and turn one 422 into a day of them.
    stored = false
    begin
      body = yield

      # Only the headers that identify the result are replayed. Replaying a Date
      # from yesterday would be worse than omitting it.
      replayable = response.headers.to_h.slice('location', 'etag', 'content-type')
      Idempotency.complete(method, path, key, digest, response.status, replayable, body)
      stored = true
      body
    ensure
      # Nothing was stored, so there is nothing to replay and nothing lost by
      # forgetting the claim. The client's retry gets a real attempt.
      Idempotency.release(method, path, key) unless stored
    end
  end

  # ---------------------------------------------------------------------------

  route do |r|
    enforce_rate_limit! unless r.path.start_with?(UNLIMITED_PREFIX)

    # -------------------------------------------------------------------------
    # Health
    #
    # The contract is the status code -- that is what Kubernetes, ALB and Envoy
    # read, and the only part anything automated looks at. The body is for
    # humans. It deliberately does NOT claim application/health+json: that media
    # type is unregistered and comes from a draft that expired in 2022.
    # -------------------------------------------------------------------------
    r.on 'health' do
      # Liveness answers one question: is this process able to serve? It must
      # not touch a dependency. A liveness probe that fails when Redis blinks
      # gets the container killed for someone else's outage.
      r.get 'live' do
        json!(200, { 'status' => 'pass' })
      end

      # Readiness answers a different question: should traffic be routed here?
      # That does depend on every backing service.
      r.get 'ready' do
        checks = {
          'duckdb' => Store.healthy?,
          'redis' => Idempotency.healthy?
        }
        passing = checks.values.all?

        json!(passing ? 200 : 503, {
                'status' => passing ? 'pass' : 'fail',
                'checks' => checks.transform_values { |ok| { 'status' => ok ? 'pass' : 'fail' } }
              })
      end
    end

    # -------------------------------------------------------------------------
    # Discovery -- RFC 9727 api-catalog, served as an RFC 9264 linkset
    # -------------------------------------------------------------------------
    r.on '.well-known' do
      r.get 'api-catalog' do
        body = JSON.generate(OpenAPI.catalog(BASE_URL, API_VERSION))
        etag = Conditional.static_etag(body)

        enforce_preconditions!(current_etag: etag, safe_method: true)

        response['content-type'] = %(#{LINKSET_TYPE}; profile="https://www.rfc-editor.org/info/rfc9727")
        response['etag'] = etag
        # The catalog changes only when the API's shape does, which is a deploy.
        response['cache-control'] = 'public, max-age=86400'
        body
      end
    end

    r.get 'openapi.json' do
      body = JSON.generate(OpenAPI.document(BASE_URL, API_VERSION))
      etag = Conditional.static_etag(body)

      enforce_preconditions!(current_etag: etag, safe_method: true)

      response['etag'] = etag
      response['cache-control'] = 'public, max-age=86400'
      body
    end

    # -------------------------------------------------------------------------
    # v1
    # -------------------------------------------------------------------------
    r.on API_VERSION do
      # -----------------------------------------------------------------------
      # Sessions
      #
      # The only unauthenticated routes under /v1, for the obvious reason. Both
      # are answered before the capability gates below.
      # -----------------------------------------------------------------------
      r.on 'auth' do
        r.is 'session' do
          # Sign in. Requiring application/json is half the CSRF defence: an
          # HTML form can only produce urlencoded, multipart or text/plain, so a
          # cross-site form submission never reaches this handler.
          r.post do
            _raw, parsed = parse_body!(JSON_TYPE)

            result = Identity.authenticate(email: parsed['email'].to_s, password: parsed['password'].to_s)

            unless result.success?
              # The reason is logged and never sent. Distinguishing "no such
              # account" from "wrong password" turns the sign-in form into a
              # directory of who works here.
              env['rack.errors'].write("sign-in refused (#{result.reason}) for #{parsed['email'].to_s[0, 120].inspect}\n")
              problem!(:invalid_credentials, detail: Auth::GENERIC_FAILURE)
            end

            start_session!(result.user)
            json!(201, render_user(result.user))
          end

          # Sign out. Idempotent on purpose: a client whose session already
          # lapsed still wants the cookie cleared, and telling it the session
          # was already gone helps nobody.
          r.delete do
            end_session!
            response.status = 204
            response.headers.delete('content-type')
            ''
          end

          method_not_allowed!(%w[POST DELETE])
        end

        not_found_if_deeper!(r)
        problem!(:not_found, detail: 'No such resource.')
      end

      # Who am I. The client uses this on load to decide whether to show the
      # app or the sign-in screen, and to learn what this role may do.
      r.get 'me' do
        require_authentication!
        json!(200, render_user(current_user))
      end

      # -----------------------------------------------------------------------
      # Reference data. This is what lets a client render a status picker
      # without hardcoding the four codes we happen to ship today.
      # -----------------------------------------------------------------------
      r.get 'clinic-statuses' do
        require_capability!(:can_read_clinics)

        include_retired = r.params['include_retired'] == 'true'
        statuses = Store.list_clinic_statuses(include_retired: include_retired)

        payload = {
          'data' => statuses.map do |s|
            {
              'code' => s[:code],
              'label' => s[:label],
              'description' => s[:description],
              'display_order' => s[:display_order],
              'is_operational' => s[:is_operational],
              'counts_toward_capacity' => s[:counts_toward_capacity],
              'requires_open_date' => s[:requires_open_date],
              'requires_close_date' => s[:requires_close_date],
              'retired_at' => s[:retired_at]&.utc&.strftime('%Y-%m-%dT%H:%M:%SZ')
            }
          end
        }
        body = JSON.generate(payload)
        etag = Conditional.static_etag(body)

        enforce_preconditions!(current_etag: etag, safe_method: true)

        response['etag'] = etag
        # `private`, not `public`, and that word is load-bearing. The response
        # is identical for every user today, but it now requires a session, and
        # a shared cache holding one user's answer to serve another is the whole
        # shape of the bug. `private` keeps the browser cache, which is the one
        # that helps, and keeps every intermediary out.
        response['cache-control'] = 'private, max-age=300'
        body
      end

      # -----------------------------------------------------------------------
      # The organization tree
      #
      # Flat with filters rather than nested resources, matching the rest of
      # this API: /v1/org-units?parent= reads better than /v1/areas/{id}/markets
      # and does not have to change when a level is added. `subtree` is the
      # filter that matters -- it is the same prefix scan scoped authorization
      # will use, so it is built and proven here first.
      # -----------------------------------------------------------------------
      r.get 'org-unit-types' do
        require_capability!(:can_read_org_units)

        body = JSON.generate({ 'data' => Org.types(include_retired: r.params['include_retired'] == 'true')
                                             .map { |type| render_org_type(type) } })
        etag = Conditional.static_etag(body)
        enforce_preconditions!(current_etag: etag, safe_method: true)

        response['etag'] = etag
        # `private`, not `public`: this requires a session, and a shared cache
        # holding one user's answer to serve another is the shape of the bug.
        response['cache-control'] = 'private, max-age=300'
        body
      end

      r.on 'org-units' do
        require_authentication!

        r.on String do |id|
          unit = Org.find(id)
          etag = unit && Conditional.clinic_etag(unit[:version])

          # Why a clinic moved is a question about a clinic, and where a unit
          # has sat is a question about the unit. Both are answered by the same
          # table; this is the unit's half.
          r.get 'placements' do
            require_capability!(:can_read_org_units)
            problem!(:not_found, detail: "No org unit with id #{id}.") unless unit

            json!(200, { 'data' => Org.placements(id, include_superseded: r.params['include_superseded'] == 'true')
                                      .map { |placement| render_placement(placement) } })
          end

          # A move is its own route, not a field on an update. It changes who
          # can see what once scoping lands, which is a different kind of act
          # from renaming a unit, and it is the only writer of parent_id.
          r.post 'move' do
            require_capability!(:can_manage_org_units)
            problem!(:not_found, detail: "No org unit with id #{id}.") unless unit
            enforce_preconditions!(current_etag: etag, require_if_match: true)

            _raw, parsed = parse_body!(JSON_TYPE)
            effective_from = parse_date!(parsed['effective_from'], '/effective_from') || Date.today

            moved = with_org_errors do
              Org.move!(id, parsed['parent_id'], effective_from: effective_from,
                            recorded_by: current_user[:id])
            end

            response['etag'] = Conditional.clinic_etag(moved[:version])
            json!(200, render_org_unit(moved))
          end

          r.get true do
            require_capability!(:can_read_org_units)
            problem!(:not_found, detail: "No org unit with id #{id}.") unless unit

            enforce_preconditions!(current_etag: etag, safe_method: true)
            response['etag'] = etag
            json!(200, render_org_unit(unit))
          end

          # Renaming only. Structure moves through the move route above, so this
          # cannot be the second writer of parent_id.
          r.patch true do
            require_capability!(:can_manage_org_units)
            problem!(:not_found, detail: "No org unit with id #{id}.") unless unit
            enforce_preconditions!(current_etag: etag, require_if_match: true)

            _raw, patch = parse_body!(PATCH_TYPE)
            merged = Clinic.merge_patch(render_org_unit(unit), patch)
            errors = validate_org_unit_patch(merged, unit)
            validation_problem!(errors) unless errors.empty?

            updated = with_org_errors { Org.rename!(id, name: merged['name'], code: merged['code']) }
            response['etag'] = Conditional.clinic_etag(updated[:version])
            json!(200, render_org_unit(updated))
          end

          # Retirement, not deletion. A unit that has held clinics has to stay
          # resolvable or their history stops making sense.
          r.delete true do
            require_capability!(:can_manage_org_units)
            problem!(:not_found, detail: "No org unit with id #{id}.") unless unit
            enforce_preconditions!(current_etag: etag, require_if_match: true)

            if Org.children(id).any?
              problem!(:validation_error, detail: 'Retire or move the units under this one first.')
            end

            with_org_errors { Org.retire!(id) }
            response.status = 204
            response.headers.delete('content-type')
            ''
          end

          not_found_if_deeper!(r)
          method_not_allowed!(%w[GET PATCH DELETE])
        end

        r.get true do
          require_capability!(:can_read_org_units)

          include_retired = r.params['include_retired'] == 'true'

          units =
            if (subtree_of = r.params['subtree'])
              Org.subtree(subtree_of, include_retired: include_retired)
            elsif (parent = r.params['parent'])
              Org.children(parent, include_retired: include_retired)
            else
              Org.all(include_retired: include_retired)
            end

          if (type = r.params['type'])
            unless Org.types(include_retired: true).any? { |t| t[:code] == type }
              problem!(:invalid_parameter, detail: "type must be a known org unit type. See #{BASE_URL}/#{API_VERSION}/org-unit-types.")
            end
            units = units.select { |unit| unit[:unit_type] == type }
          end

          etag = Conditional.collection_etag(units)
          enforce_preconditions!(current_etag: etag, safe_method: true)

          # The whole tree is tens of rows, not thousands, so it is returned
          # whole and in tree order rather than paginated. A client rendering a
          # tree needs all of it anyway, and half a tree is not a useful page.
          response['etag'] = etag
          json!(200, { 'data' => units.map { |unit| render_org_unit(unit) } })
        end

        r.post true do
          require_capability!(:can_manage_org_units)
          raw, parsed = parse_body!(JSON_TYPE)

          with_idempotency(raw) do
            errors = validate_org_unit(parsed)
            validation_problem!(errors) unless errors.empty?

            created = with_org_errors do
              Org.create!(unit_type: parsed['unit_type'], name: parsed['name'],
                          parent_id: parsed['parent_id'], code: parsed['code'],
                          effective_from: parse_date!(parsed['effective_from'], '/effective_from') || Date.today,
                          recorded_by: current_user[:id])
            end

            response['location'] = url_for("/#{API_VERSION}/org-units/#{created[:id]}")
            response['etag'] = Conditional.clinic_etag(created[:version])
            json!(201, render_org_unit(created))
          end
        end

        not_found_if_deeper!(r)
        method_not_allowed!(%w[GET POST])
      end

      r.on 'clinics' do
        # Identity is established once, here, before anything touches the
        # database. Each method below then asks for the specific capability it
        # needs, so a role that may read and a role that may delete are two
        # separate decisions rather than one blanket check.
        require_authentication!

        # ---------------------------------------------------------------------
        # Member routes. Matched before the collection so that the string 'id'
        # segment cannot be swallowed by the bare-collection branch.
        # ---------------------------------------------------------------------
        r.on String do |id|
          existing = Store.find_clinic(id)
          etag = existing && Conditional.clinic_etag(existing[:version])

          # Placing a clinic in the tree is its own route with its own capability,
          # for the same reason moving an org unit is: it is the only writer of
          # org_unit_id, which is a cache of the placement record. It also
          # changes who will be able to see this clinic once scoping lands,
          # which is a different kind of act from correcting its phone number.
          r.post 'move' do
            require_capability!(:can_move_clinics)
            problem!(:not_found, detail: "No clinic with id #{id}.") unless existing
            enforce_preconditions!(current_etag: etag, require_if_match: true)

            _raw, parsed = parse_body!(JSON_TYPE)
            effective_from = parse_date!(parsed['effective_from'], '/effective_from') || Date.today

            with_org_errors(destination: '/org_unit_id') do
              Org.place_clinic!(id, parsed['org_unit_id'], effective_from: effective_from,
                                    recorded_by: current_user[:id])
            end

            moved = Store.find_clinic(id)
            response['etag'] = Conditional.clinic_etag(moved[:version])
            json!(200, Clinic.render(moved))
          end

          # Where this clinic has sat, and when. The single-subject question the
          # temporal record exists to answer; there is deliberately no `as_of`
          # on the collection, which would make every pagination and caching
          # interaction temporal for a question nobody asked.
          r.get 'placements' do
            require_capability!(:can_read_clinics)
            problem!(:not_found, detail: "No clinic with id #{id}.") unless existing

            json!(200, { 'data' => Org.placements(id, include_superseded: r.params['include_superseded'] == 'true')
                                      .map { |placement| render_placement(placement) } })
          end

          r.get true do
            require_capability!(:can_read_clinics)
            problem!(:not_found, detail: "No clinic with id #{id}.") unless existing

            enforce_preconditions!(current_etag: etag, safe_method: true)

            response['etag'] = etag
            json!(200, Clinic.render(existing))
          end

          # Full replace. If-Match is required: an unconditional PUT on a
          # resource two coordinators edit is a lost update by construction.
          r.put true do
            require_capability!(:can_write_clinics)
            problem!(:not_found, detail: "No clinic with id #{id}.") unless existing
            enforce_preconditions!(current_etag: etag, require_if_match: true)

            _raw, parsed = parse_body!(JSON_TYPE)
            attrs = symbolize(parsed)

            errors = Clinic.validate(attrs, status_index: status_index)
            validation_problem!(errors) unless errors.empty?

            # The id is the row's, not the request's -- passing it keeps coerce
            # from minting one that would be silently discarded by the UPDATE.
            coerced = Clinic.coerce(attrs, now: Time.now.utc, id: id)
            # created_at belongs to the row too. A replace that rewrote it would
            # make the resource look newly created.
            coerced[:created_at] = existing[:created_at]

            begin
              new_version = Store.replace_clinic(id, coerced, existing[:version])
            rescue Store::StaleWrite
              # Lost the race between the precondition check and the write.
              problem!(:precondition_failed,
                       detail: 'The resource changed while this request was in flight. Re-read it and retry.')
            end

            response['etag'] = Conditional.clinic_etag(new_version)
            json!(200, Clinic.render(Store.find_clinic(id)))
          end

          # RFC 7396 merge patch. Same precondition rule as PUT, and for a
          # stronger reason: `hours` is an array, and merge patch can only
          # replace an array wholesale, so a blind PATCH silently clobbers
          # concurrent edits to it.
          r.patch true do
            require_capability!(:can_write_clinics)
            problem!(:not_found, detail: "No clinic with id #{id}.") unless existing
            enforce_preconditions!(current_etag: etag, require_if_match: true)

            _raw, patch = parse_body!(PATCH_TYPE)

            # Checked against the patch, not the merge. A client that sends
            # org_unit_id here is asking for a move, and the move has its own
            # route; dropping it silently would leave them believing the clinic
            # had been reassigned. PUT already answers this the same way.
            supplied = Clinic.server_key_errors(patch)
            validation_problem!(supplied) unless supplied.empty?

            current = Clinic.render(existing)
            merged = Clinic.merge_patch(current, patch)
            # Derived from Clinic::SERVER_KEYS rather than listed here. render
            # emits every column including the server-owned ones, so this strip
            # has to know exactly which they are -- and a hardcoded list silently
            # went stale the moment org_unit_id was added.
            attrs = symbolize(merged.reject { |k, _| Clinic::SERVER_KEYS.include?(k.to_sym) })

            errors = Clinic.validate(attrs, status_index: status_index)
            validation_problem!(errors) unless errors.empty?

            coerced = Clinic.coerce(attrs, now: Time.now.utc)
            coerced[:created_at] = existing[:created_at]

            begin
              new_version = Store.replace_clinic(id, coerced, existing[:version])
            rescue Store::StaleWrite
              problem!(:precondition_failed,
                       detail: 'The resource changed while this request was in flight. Re-read it and retry.')
            end

            response['etag'] = Conditional.clinic_etag(new_version)
            json!(200, Clinic.render(Store.find_clinic(id)))
          end

          r.delete true do
            require_capability!(:can_delete_clinics)
            problem!(:not_found, detail: "No clinic with id #{id}.") unless existing
            enforce_preconditions!(current_etag: etag, require_if_match: true)

            begin
              Store.delete_clinic(id, existing[:version])
            rescue Store::StaleWrite
              problem!(:precondition_failed,
                       detail: 'The resource changed while this request was in flight. Re-read it and retry.')
            rescue Store::Conflict => e
              # Reachable only because deleting a clinic became a transaction
              # when it started removing the placement history with it. Two
              # concurrent deletes can now collide on the rows themselves rather
              # than one simply losing the version check, and that is a lost race
              # rather than a broken request.
              problem!(:conflict, detail: e.message)
            end

            response.status = 204
            # 204 means no content; a content-type on an empty body misleads
            # clients that branch on it.
            response.headers.delete('content-type')
            ''
          end

          not_found_if_deeper!(r)
          method_not_allowed!(%w[GET PUT PATCH DELETE])
        end

        # ---------------------------------------------------------------------
        # Collection
        # ---------------------------------------------------------------------
        r.get true do
          require_capability!(:can_read_clinics)

          limit = begin
            Integer(r.params['limit'] || DEFAULT_LIMIT)
          rescue ArgumentError, TypeError
            problem!(:invalid_parameter, detail: 'limit must be an integer.')
          end
          problem!(:invalid_parameter, detail: "limit must be between 1 and #{MAX_LIMIT}.") unless limit.between?(1, MAX_LIMIT)

          cursor = r.params['cursor']
          # The cursor is an opaque id from a previous next link. Validating its
          # shape turns a malformed one into a 400 instead of an empty page,
          # which is the difference between a client bug found now and found in
          # production.
          if cursor && !cursor.match?(/\A[0-9a-fA-F-]{36}\z/)
            problem!(:invalid_cursor, detail: 'cursor must be the id of a clinic from a previous page.')
          end

          status_filter = r.params['status']
          if status_filter && !status_index.key?(status_filter)
            problem!(:invalid_parameter, detail: "status must be a known clinic status code. See #{BASE_URL}/#{API_VERSION}/clinic-statuses.")
          end

          # Filtering by a unit takes everything beneath it, not just clinics
          # hanging directly off it, so asking for an area answers with the
          # area's clinics rather than none.
          org_unit = r.params['org_unit']
          org_path = nil
          if org_unit
            unit = Org.find(org_unit)
            problem!(:invalid_parameter, detail: 'org_unit must be the id of an organization unit.') if unit.nil?

            org_path = unit[:path]
          end

          rows, more = Store.list_clinics(after: cursor, limit: limit, status: status_filter,
                                          org_path: org_path)
          etag = Conditional.collection_etag(rows)

          enforce_preconditions!(current_etag: etag, safe_method: true)

          base_query = {}
          base_query['limit'] = limit unless limit == DEFAULT_LIMIT
          base_query['status'] = status_filter if status_filter
          # Without this, following a next link would drop the filter and page
          # two would quietly contain clinics page one had excluded.
          base_query['org_unit'] = org_unit if org_unit

          links = { 'self' => url_for("/#{API_VERSION}/clinics", base_query.merge(cursor ? { 'cursor' => cursor } : {})) }
          links['first'] = url_for("/#{API_VERSION}/clinics", base_query)
          links['next'] = url_for("/#{API_VERSION}/clinics", base_query.merge('cursor' => rows.last[:id])) if more && rows.any?
          # No prev link: a keyset cursor walks one direction. Offering one
          # would mean a second, differently-ordered query whose results do not
          # line up with the forward pages.

          response['etag'] = etag
          response['link'] = link_header(links)
          json!(200, { 'data' => rows.map { |row| Clinic.render(row) } })
        end

        r.post true do
          require_capability!(:can_write_clinics)

          raw, parsed = parse_body!(JSON_TYPE)

          with_idempotency(raw) do
            attrs = symbolize(parsed)

            errors = Clinic.validate(attrs, status_index: status_index)
            validation_problem!(errors) unless errors.empty?

            # coerce assigns the id: UUIDv7, time-ordered, so the primary key
            # doubles as the keyset pagination cursor with no separate sort
            # column.
            coerced = Clinic.coerce(attrs, now: Time.now.utc)

            Store.insert_clinic(coerced)

            response['location'] = clinic_url(coerced[:id])
            response['etag'] = Conditional.clinic_etag(1)
            json!(201, Clinic.render(Store.find_clinic(coerced[:id])))
          end
        end

        not_found_if_deeper!(r)
        method_not_allowed!(%w[GET POST])
      end

      problem!(:not_found, detail: 'No such resource.')
    end

    problem!(:not_found, detail: 'No such resource.')
  end
end
