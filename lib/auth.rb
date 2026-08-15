# ABOUTME: Request-level authentication and authorization helpers for the Roda app.
# ABOUTME: Mixed into API; every protected route goes through require_capability!.

# frozen_string_literal: true

require_relative 'identity'
require_relative 'session'

# The request-side half of authentication. Identity owns "are these credentials
# good"; this owns "who is this request, and may they do this".
#
# Every check funnels through require_capability!, so the answer to "what
# protects this endpoint" is always one line in the route rather than a pattern
# each handler is trusted to remember.
module Auth
  # Sent to the client for every sign-in failure regardless of cause. Identity
  # distinguishes an unknown account from a wrong password from a locked one,
  # and the server logs that distinction, but saying it out loud would turn the
  # sign-in form into a directory of who works here.
  GENERIC_FAILURE = 'Those credentials are not valid.'

  # Resolves the session cookie to a user, once per request.
  #
  # The lookup is deliberately not cached beyond the request: an account
  # deactivated or a session revoked mid-shift takes effect on the very next
  # request, which is the whole reason the session is opaque rather than a JWT.
  def current_user
    return @current_user if defined?(@current_user)

    @current_user = resolve_current_user
  end

  def resolve_current_user
    record = Session.resolve(request.cookies[Session::COOKIE_NAME])
    return nil if record.nil?

    user = Identity.find(record.user_id)

    # The session outlived the account. Deactivation is not deletion, so the row
    # is still there; it simply may no longer be used.
    if user.nil? || !user[:is_active]
      Session.destroy(record.token)
      return nil
    end

    @session_token = record.token
    user
  end

  def signed_in? = !current_user.nil?

  # 401 means "we do not know who you are". The client's correct response is to
  # sign in, which is why the SPA listens for this one status globally.
  def require_authentication!
    return if signed_in?

    problem!(:unauthenticated,
             detail: 'This request requires a signed-in session. Sign in and try again.')
  end

  # 403 means "we know who you are and the answer is still no". Distinct from
  # 401 on purpose: retrying with different credentials is the fix for one and
  # not the other.
  #
  # Fails closed by construction -- Identity.can? returns false for an unknown
  # role, a retired role and a deactivated user.
  def require_capability!(capability)
    require_authentication!
    return if Identity.can?(current_user, capability)

    problem!(:forbidden,
             detail: "Your role (#{current_user[:role]}) does not permit this action.")
  end

  # ---------------------------------------------------------------------------
  # Session lifecycle
  # ---------------------------------------------------------------------------

  # Rotating rather than reusing is the session-fixation defence: whatever token
  # the client arrived holding is dead afterwards, so one planted before sign-in
  # is worthless after it.
  def start_session!(user)
    token = Session.rotate(request.cookies[Session::COOKIE_NAME], user[:id])
    response.set_cookie(Session::COOKIE_NAME, Session.cookie_attributes.merge(value: token))
    token
  end

  def end_session!
    token = request.cookies[Session::COOKIE_NAME]
    Session.destroy(token)

    # Overwrite before expiring. A bare delete_cookie omits the attributes the
    # cookie was set with, and a browser that does not match them keeps the
    # original -- so the visible effect is a sign-out that did not sign out.
    response.set_cookie(
      Session::COOKIE_NAME,
      Session.cookie_attributes(max_age: 0).merge(value: '', expires: Time.at(0).utc)
    )
  end

  # ---------------------------------------------------------------------------
  # Representation
  # ---------------------------------------------------------------------------

  # Capabilities travel with the user so the client can hide affordances it
  # would only be refused for. This is courtesy, not security: the server checks
  # every request regardless, and a client that ignores these flags gets 403.
  def render_user(user)
    role = Identity.find_role(user[:role])

    {
      'id' => user[:id],
      'email' => user[:email],
      'full_name' => user[:full_name],
      'role' => user[:role],
      'role_label' => role&.fetch(:label, nil),
      'must_change_password' => user[:must_change_password],
      'last_sign_in_at' => user[:last_sign_in_at]&.getutc&.strftime('%Y-%m-%dT%H:%M:%SZ'),
      'capabilities' => capabilities_for(role)
    }
  end

  # Derived from the reference table rather than listed here, so a capability
  # column added to user_roles reaches the client without a code change.
  def capabilities_for(role)
    return {} if role.nil?

    role.select { |column, _| column.to_s.start_with?('can_') }
        .to_h { |column, value| [column.to_s, value == true] }
  end
end
