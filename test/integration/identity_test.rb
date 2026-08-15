# ABOUTME: Tests sign-in, lockout, rehash-on-login and capability resolution.
# ABOUTME: Real DuckDB and real scrypt -- the timing and failure paths are the subject.

# frozen_string_literal: true

require_relative '../test_helper'
require_relative '../../lib/identity'

class IdentityTest < Minitest::Test
  PASSWORD = 'correct horse battery staple'

  def setup
    super
    Store.with { |con| con.query('DELETE FROM users') }
  end

  def provision(**overrides)
    attributes = {
      email: 'jordan.reyes@example.org', full_name: 'Jordan Reyes',
      role: 'coordinator', password: PASSWORD
    }.merge(overrides)
    Identity.create(**attributes)
  end

  # ---------------------------------------------------------------------------
  # Provisioning and lookup
  # ---------------------------------------------------------------------------

  def test_a_provisioned_account_is_findable_by_email
    provision
    user = Identity.find_by_email('jordan.reyes@example.org')

    refute_nil user
    assert_equal 'Jordan Reyes', user[:full_name]
    assert_equal 'coordinator', user[:role]
  end

  # The unique constraint and the lookup have to agree on what "same address"
  # means, or one account becomes two.
  def test_email_is_normalised_on_write_and_on_read
    provision(email: '  Jordan.Reyes@Example.ORG  ')

    refute_nil Identity.find_by_email('jordan.reyes@example.org')
    refute_nil Identity.find_by_email('JORDAN.REYES@EXAMPLE.ORG')
    refute_nil Identity.find_by_email(' jordan.reyes@example.org ')
  end

  def test_the_password_is_never_stored_in_the_clear
    provision
    user = Identity.find_by_email('jordan.reyes@example.org')

    refute_includes user[:password_hash], PASSWORD
    assert user[:password_hash].start_with?('scrypt$')
  end

  def test_a_duplicate_address_is_rejected_by_the_database
    provision
    assert_raises(DuckDB::Error) { provision(id: SecureRandom.uuid_v7) }
  end

  # ---------------------------------------------------------------------------
  # Sign-in
  # ---------------------------------------------------------------------------

  def test_correct_credentials_succeed
    provision
    result = Identity.authenticate(email: 'jordan.reyes@example.org', password: PASSWORD)

    assert result.success?
    assert_equal 'Jordan Reyes', result.user[:full_name]
    assert_nil result.reason
  end

  def test_a_wrong_password_fails
    provision
    result = Identity.authenticate(email: 'jordan.reyes@example.org', password: 'wrong')

    refute result.success?
    assert_equal :wrong_password, result.reason
  end

  # An unknown account must not raise. Before this test existed it would have
  # dereferenced nil.
  def test_an_unknown_account_fails_cleanly
    result = Identity.authenticate(email: 'nobody@example.org', password: PASSWORD)

    refute result.success?
    assert_equal :unknown_account, result.reason
  end

  # Response time must not distinguish a missing account from a wrong password,
  # or it enumerates who works here. Wide bounds: this asserts the work happens,
  # not a precise timing guarantee no single sample could honestly make.
  def test_an_unknown_account_costs_about_what_a_wrong_password_costs
    provision

    wrong = elapsed { Identity.authenticate(email: 'jordan.reyes@example.org', password: 'wrong') }
    missing = elapsed { Identity.authenticate(email: 'nobody@example.org', password: 'wrong') }

    assert_operator missing, :>, wrong * 0.4,
                    'the unknown-account path is too cheap -- timing would enumerate accounts'
  end

  def test_a_deactivated_account_cannot_sign_in
    user = provision
    Identity.deactivate(user[:id])

    result = Identity.authenticate(email: 'jordan.reyes@example.org', password: PASSWORD)
    refute result.success?
    assert_equal :inactive, result.reason
  end

  # The OIDC seam: production will federate, development uses passwords. An
  # account provisioned for federation has no password, and submitting one must
  # fail rather than fall through to a nil comparison.
  def test_a_federated_account_cannot_sign_in_with_a_password
    provision(email: 'sso.only@example.org', password: nil,
              oidc_issuer: 'https://accounts.google.com', oidc_subject: 'sub-12345')

    result = Identity.authenticate(email: 'sso.only@example.org', password: PASSWORD)
    refute result.success?
    assert_equal :no_password, result.reason
  end

  # An account with no way to authenticate at all is a provisioning bug. The
  # schema has a CHECK for it; this fails earlier, with a message that says what
  # is wrong rather than quoting a constraint expression.
  def test_provisioning_an_account_with_no_authentication_method_is_refused
    error = assert_raises(ArgumentError) do
      Identity.create(email: 'nobody@example.org', full_name: 'No Body', role: 'viewer')
    end
    assert_match(/password or a complete federated identity/, error.message)
  end

  def test_a_half_specified_federated_identity_is_refused
    assert_raises(ArgumentError) do
      Identity.create(email: 'half@example.org', full_name: 'Half Way', role: 'viewer',
                      oidc_issuer: 'https://accounts.google.com')
    end
  end

  def test_a_successful_sign_in_records_the_time
    provision
    Identity.authenticate(email: 'jordan.reyes@example.org', password: PASSWORD)

    refute_nil Identity.find_by_email('jordan.reyes@example.org')[:last_sign_in_at]
  end

  # ---------------------------------------------------------------------------
  # Lockout
  # ---------------------------------------------------------------------------

  def test_failures_accumulate
    provision
    3.times { Identity.authenticate(email: 'jordan.reyes@example.org', password: 'wrong') }

    assert_equal 3, Identity.find_by_email('jordan.reyes@example.org')[:failed_sign_in_count]
  end

  def test_enough_failures_lock_the_account
    provision
    Identity::MAX_FAILED_ATTEMPTS.times do
      Identity.authenticate(email: 'jordan.reyes@example.org', password: 'wrong')
    end

    result = Identity.authenticate(email: 'jordan.reyes@example.org', password: PASSWORD)
    refute result.success?, 'the correct password must not work while locked'
    assert_equal :locked, result.reason
  end

  # The lock is a timestamp so it clears itself. A boolean would need an
  # administrator, which turns guessing at one account into a support ticket --
  # a cheap denial of service against a real user.
  def test_the_lock_expires_on_its_own
    provision
    Identity::MAX_FAILED_ATTEMPTS.times do
      Identity.authenticate(email: 'jordan.reyes@example.org', password: 'wrong')
    end

    later = Time.now.utc + Identity::LOCKOUT_SECONDS + 1
    result = Identity.authenticate(email: 'jordan.reyes@example.org', password: PASSWORD, now: later)

    assert result.success?, 'the lock must lift without human intervention'
  end

  def test_a_successful_sign_in_clears_the_failure_counter
    provision
    3.times { Identity.authenticate(email: 'jordan.reyes@example.org', password: 'wrong') }
    Identity.authenticate(email: 'jordan.reyes@example.org', password: PASSWORD)

    assert_equal 0, Identity.find_by_email('jordan.reyes@example.org')[:failed_sign_in_count]
  end

  # ---------------------------------------------------------------------------
  # Hash upgrade
  # ---------------------------------------------------------------------------

  # Sign-in is the only moment the plaintext exists, so it is the only moment an
  # outdated hash can be rewritten.
  def test_an_outdated_hash_is_upgraded_on_successful_sign_in
    user = provision
    weak = Password.create(PASSWORD, params: { 'N' => 16_384, 'r' => 8, 'p' => 1 })
    Identity.update(user[:id], password_hash: weak)

    assert Identity.authenticate(email: 'jordan.reyes@example.org', password: PASSWORD).success?

    upgraded = Identity.find_by_email('jordan.reyes@example.org')[:password_hash]
    refute_equal weak, upgraded
    refute Password.needs_rehash?(upgraded)
    assert Password.verify(PASSWORD, upgraded), 'the upgraded hash must still match the same password'
  end

  def test_a_current_hash_is_left_alone
    provision
    before = Identity.find_by_email('jordan.reyes@example.org')[:password_hash]
    Identity.authenticate(email: 'jordan.reyes@example.org', password: PASSWORD)

    assert_equal before, Identity.find_by_email('jordan.reyes@example.org')[:password_hash]
  end

  # ---------------------------------------------------------------------------
  # Authorization
  # ---------------------------------------------------------------------------

  def test_capabilities_come_from_the_role_reference_table
    viewer = provision(email: 'viewer@example.org', role: 'viewer')
    admin = provision(email: 'admin@example.org', role: 'administrator', id: SecureRandom.uuid_v7)

    assert Identity.can?(viewer, :can_read_clinics)
    refute Identity.can?(viewer, :can_write_clinics)
    refute Identity.can?(viewer, :can_read_phi)

    assert Identity.can?(admin, :can_write_clinics)
    assert Identity.can?(admin, :can_delete_clinics)
    assert Identity.can?(admin, :can_manage_users)
  end

  def test_only_the_administrator_role_manages_users
    %w[viewer coordinator clinician].each_with_index do |role, index|
      user = provision(email: "#{role}@example.org", role: role, id: SecureRandom.uuid_v7)
      refute Identity.can?(user, :can_manage_users), "#{role} must not manage users"
      refute_nil index
    end
  end

  # Fails closed on every degenerate input, because the alternative is a
  # permission check that silently passes.
  def test_authorization_fails_closed
    refute Identity.can?(nil, :can_read_clinics)

    deactivated = provision(email: 'gone@example.org')
    Identity.deactivate(deactivated[:id])
    refute Identity.can?(Identity.find(deactivated[:id]), :can_read_clinics),
           'a deactivated user can do nothing, whatever their role says'
  end

  def test_an_unknown_capability_raises_rather_than_returning_false
    user = provision
    assert_raises(ArgumentError) { Identity.can?(user, :can_launch_missiles) }
  end

  # A retired role is not a permission grant. Retirement is how a role is taken
  # out of service without deleting rows that reference it.
  def test_a_retired_role_grants_nothing
    user = provision(role: 'coordinator')
    Store.with { |con| con.query("UPDATE user_roles SET retired_at = ? WHERE code = 'coordinator'", Time.now.utc) }

    refute Identity.can?(user, :can_read_clinics)
  ensure
    Store.with { |con| con.query("UPDATE user_roles SET retired_at = NULL WHERE code = 'coordinator'") }
  end

  private

  def elapsed
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end
end
