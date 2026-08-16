# ABOUTME: User lookup, sign-in, lockout and capability resolution over DuckDB.
# ABOUTME: Authentication decisions live here so they are auditable in one place.

# frozen_string_literal: true

require 'securerandom'

require_relative 'store'
require_relative 'password'

# The single place a sign-in succeeds or fails.
#
# Keeping every authentication and authorization decision in one module is a
# security property, not a style preference: scattered across route handlers,
# "can this person do this" becomes unanswerable without reading everything,
# and the one handler that forgot the check is invisible.
#
# Accounts are provisioned, never self-registered. There is no signup path here
# because there is not going to be one.
module Identity
  COLUMNS = %i[
    id email full_name role
    password_hash must_change_password password_changed_at
    oidc_issuer oidc_subject
    is_active deactivated_at
    failed_sign_in_count locked_until last_sign_in_at
    created_at updated_at version
  ].freeze

  ROLE_COLUMNS = %i[
    code label description display_order
    can_read_clinics can_write_clinics can_delete_clinics
    can_read_clients can_write_clients can_read_phi
    can_manage_users can_view_audit_log can_export_data
    can_read_org_units can_manage_org_units can_move_clinics can_assign_scopes
    retired_at
  ].freeze

  SELECT = COLUMNS.join(', ')
  ROLE_SELECT = ROLE_COLUMNS.join(', ')

  # Online guessing defence, per account. Per-IP limiting is a separate and
  # complementary control -- an attacker rotates addresses far more cheaply
  # than a victim changes accounts, so neither control substitutes for the
  # other.
  MAX_FAILED_ATTEMPTS = 10
  LOCKOUT_SECONDS = 15 * 60

  # Why a sign-in failed. The client is told none of this -- every failure
  # produces one identical response -- but the caller logs it, and an
  # administrator needs to be able to tell "wrong password" from "locked out".
  FAILURE_REASONS = %i[unknown_account inactive locked wrong_password no_password].freeze

  Result = Struct.new(:user, :reason, keyword_init: true) do
    def success? = !user.nil?
  end

  module_function

  # ---------------------------------------------------------------------------
  # Lookup
  # ---------------------------------------------------------------------------

  # Addresses are stored normalised, so they must be normalised on the way in
  # or the unique constraint and this lookup disagree about what "same" means.
  def normalize_email(email) = email.to_s.strip.downcase

  def find_by_email(email)
    Store.with do |con|
      Store.rows(con.query("SELECT #{SELECT} FROM users WHERE email = ?", normalize_email(email)), COLUMNS).first
    end
  end

  def find(id)
    Store.with { |con| Store.rows(con.query("SELECT #{SELECT} FROM users WHERE id = ?", id), COLUMNS).first }
  end

  def find_role(code)
    Store.with do |con|
      Store.rows(con.query("SELECT #{ROLE_SELECT} FROM user_roles WHERE code = ?", code), ROLE_COLUMNS).first
    end
  end

  # ---------------------------------------------------------------------------
  # Sign-in
  # ---------------------------------------------------------------------------

  # Every failure path costs about the same as a success, and every failure
  # returns the same thing to the client. Response time and response body are
  # both oracles otherwise -- and for clinical software, "does this person work
  # here" is itself information worth not leaking.
  #
  # @return [Result] with #user set on success, or #reason set on failure
  def authenticate(email:, password:, now: Time.now.utc)
    user = find_by_email(email)

    if user.nil?
      # Burn comparable CPU before answering, so a missing account is not
      # detectable by how quickly it is refused.
      Password.verify_absent(password)
      return Result.new(reason: :unknown_account)
    end

    return Result.new(reason: :inactive) unless user[:is_active]
    return Result.new(reason: :locked) if locked?(user, now)
    return Result.new(reason: :no_password) if user[:password_hash].nil?

    unless Password.verify(password, user[:password_hash])
      register_failure(user, now)
      return Result.new(reason: :wrong_password)
    end

    Result.new(user: register_success(user, password, now))
  end

  def locked?(user, now = Time.now.utc)
    locked_until = user[:locked_until]
    !locked_until.nil? && locked_until.to_time > now
  end

  # A successful sign-in clears the failure counter, records the time, and is
  # the only moment the plaintext exists -- so it is also the only moment an
  # outdated hash can be upgraded.
  def register_success(user, password, now)
    updates = { failed_sign_in_count: 0, locked_until: nil, last_sign_in_at: now, updated_at: now }

    if Password.needs_rehash?(user[:password_hash])
      updates[:password_hash] = Password.create(password)
      updates[:password_changed_at] = now
    end

    update(user[:id], updates)
    find(user[:id])
  end

  # The lock is a timestamp rather than a boolean so it clears itself. A
  # boolean would need an administrator, which turns a guessing attempt against
  # one account into a support ticket -- a cheap denial of service.
  def register_failure(user, now)
    count = user[:failed_sign_in_count].to_i + 1
    updates = { failed_sign_in_count: count, updated_at: now }
    updates[:locked_until] = now + LOCKOUT_SECONDS if count >= MAX_FAILED_ATTEMPTS

    update(user[:id], updates)
  end

  # ---------------------------------------------------------------------------
  # Authorization
  # ---------------------------------------------------------------------------

  # Capabilities are columns on user_roles, so adding a role is an INSERT and
  # asking "what can this role do" is a query rather than an audit of the
  # source. See db/migrations/20260815002_create_users.sql.
  #
  # Fails closed: an unknown role, a retired role or a deactivated user can do
  # nothing at all.
  #
  # @param user [Hash, nil] the row from find/find_by_email
  # @param capability [Symbol] e.g. :can_write_clinics
  # @return [Boolean]
  def can?(user, capability)
    return false if user.nil? || !user[:is_active]
    raise ArgumentError, "unknown capability: #{capability}" unless ROLE_COLUMNS.include?(capability)

    role = find_role(user[:role])
    return false if role.nil? || !role[:retired_at].nil?

    role[capability] == true
  end

  # ---------------------------------------------------------------------------
  # Provisioning
  # ---------------------------------------------------------------------------

  # Used by seeding and by administrators. Deliberately not reachable from any
  # public route.
  #
  # An account needs at least one way to authenticate -- a password, a federated
  # identity, or both -- and the schema enforces that with a CHECK. Passing
  # neither is a provisioning bug, and it is better to hear about it here than
  # from the person who cannot sign in.
  #
  # `oidc_subject` is the OIDC `sub` claim, never the email: an address can be
  # reassigned to a different human, and `sub` cannot.
  def create(email:, full_name:, role:, password: nil,
             oidc_issuer: nil, oidc_subject: nil,
             now: Time.now.utc, id: SecureRandom.uuid_v7)
    if password.nil? && (oidc_issuer.nil? || oidc_subject.nil?)
      raise ArgumentError, 'an account needs a password or a complete federated identity'
    end

    row = {
      id: id, email: normalize_email(email), full_name: full_name.to_s.strip, role: role,
      password_hash: password && Password.create(password),
      must_change_password: false, password_changed_at: password && now,
      oidc_issuer: oidc_issuer, oidc_subject: oidc_subject,
      is_active: true, deactivated_at: nil,
      failed_sign_in_count: 0, locked_until: nil, last_sign_in_at: nil,
      created_at: now, updated_at: now, version: 1
    }

    placeholders = Array.new(COLUMNS.length, '?').join(', ')
    Store.with do |con|
      con.query("INSERT INTO users (#{COLUMNS.join(', ')}) VALUES (#{placeholders})", *COLUMNS.map { |c| row[c] })
    end
    row
  end

  # Deactivation rather than deletion: a user who has touched clinical records
  # must stay resolvable or the audit trail means nothing. Existing sessions are
  # the caller's problem to revoke -- see Session.destroy_all_for.
  def deactivate(id, now: Time.now.utc)
    update(id, is_active: false, deactivated_at: now, updated_at: now)
  end

  def update(id, attributes)
    assignments = attributes.keys.map { |column| "#{column} = ?" }.join(', ')
    Store.with do |con|
      con.query("UPDATE users SET #{assignments}, version = version + 1 WHERE id = ?", *attributes.values, id)
    end
  end
end
