-- No guard section: every statement below is idempotent on its own, so this
-- file is safe to run by hand against a database in any state.

-- migrate:up

-- =============================================================================
-- user_roles — the reference table
--
-- Same pattern as clinic_statuses, for the same reason: the valid set of roles
-- is data, not schema. A new role is an INSERT, not a coordinated deploy.
--
-- DESIGN THIS TABLE GENEROUSLY. Once users carries a foreign key to it, this
-- table's *shape* is frozen: DuckDB cannot drop a referenced table and cannot
-- drop a constraint, so adding a column here later means rebuilding users
-- without its FK, rebuilding this table, then rebuilding users with the FK.
-- Adding a ROW is free. Adding a COLUMN is three rebuilds.
--
-- The capability columns are therefore deliberately over-provisioned: every
-- permission this system is plausibly going to need is a column now, even
-- though the API only reads three of them today.
-- =============================================================================

CREATE TABLE IF NOT EXISTS user_roles (
    code                    VARCHAR NOT NULL,
    label                   VARCHAR NOT NULL,
    description             VARCHAR,

    -- Presentation order for pickers. Explicit, because alphabetical order of
    -- the codes is meaningless to a human, and because roles have a natural
    -- seniority that alphabetical order actively misrepresents.
    display_order           INTEGER NOT NULL,

    -- --- capabilities, as DATA -------------------------------------------
    -- Authorization decisions read these columns. Keeping them here rather
    -- than in a Ruby case statement is what lets a deployment add a role
    -- without a code change, and what makes "what can this role do" a query
    -- rather than an audit of the source.
    can_read_clinics        BOOLEAN NOT NULL,
    can_write_clinics       BOOLEAN NOT NULL,
    can_delete_clinics      BOOLEAN NOT NULL,

    -- Not yet enforced anywhere. Present because the tables they will govern
    -- are coming, and adding a column after the FK exists costs three table
    -- rebuilds.
    can_read_clients        BOOLEAN NOT NULL,
    can_write_clients       BOOLEAN NOT NULL,
    can_read_phi            BOOLEAN NOT NULL,
    can_manage_users        BOOLEAN NOT NULL,
    can_view_audit_log      BOOLEAN NOT NULL,
    can_export_data         BOOLEAN NOT NULL,

    -- Soft retirement. Never DELETE a role: existing users reference it and
    -- the FK would reject the delete anyway.
    retired_at              TIMESTAMPTZ,

    PRIMARY KEY (code),

    CHECK (regexp_matches(code, '^[a-z][a-z_]{1,30}$')),
    CHECK (length(trim(label)) > 0),
    CHECK (display_order >= 0)
);

-- ON CONFLICT makes the seed converge rather than merely not-fail: re-running
-- this file corrects a capability someone flipped by hand. retired_at is
-- deliberately excluded so a soft retirement survives.
INSERT INTO user_roles (
    code, label, description, display_order,
    can_read_clinics, can_write_clinics, can_delete_clinics,
    can_read_clients, can_write_clients, can_read_phi,
    can_manage_users, can_view_audit_log, can_export_data
) VALUES
    ('viewer', 'Viewer',
     'Read-only access to clinic records. No client data.',
     10, true, false, false, false, false, false, false, false, false),

    ('coordinator', 'Care Coordinator',
     'Maintains clinic records and schedules. No access to protected health information.',
     20, true, true, false, true, true, false, false, false, false),

    ('clinician', 'Clinician',
     'Delivers care. Reads and writes client records including protected health information.',
     30, true, false, false, true, true, true, false, false, false),

    ('administrator', 'Administrator',
     'Full operational access including user management and audit review.',
     40, true, true, true, true, true, true, true, true, true)
ON CONFLICT (code) DO UPDATE SET
    label              = EXCLUDED.label,
    description        = EXCLUDED.description,
    display_order      = EXCLUDED.display_order,
    can_read_clinics   = EXCLUDED.can_read_clinics,
    can_write_clinics  = EXCLUDED.can_write_clinics,
    can_delete_clinics = EXCLUDED.can_delete_clinics,
    can_read_clients   = EXCLUDED.can_read_clients,
    can_write_clients  = EXCLUDED.can_write_clients,
    can_read_phi       = EXCLUDED.can_read_phi,
    can_manage_users   = EXCLUDED.can_manage_users,
    can_view_audit_log = EXCLUDED.can_view_audit_log,
    can_export_data    = EXCLUDED.can_export_data;

-- =============================================================================
-- users
--
-- Accounts are provisioned, never self-registered. There is no public signup
-- route and there is not going to be one: this is staff software for a clinical
-- organisation, and "anyone can create an account" is not a feature it wants.
-- =============================================================================

CREATE TABLE IF NOT EXISTS users (
    -- UUIDv7 as text, same rationale as clinics: time-ordered, so the primary
    -- key is also a valid keyset pagination cursor.
    id                    VARCHAR     NOT NULL,

    -- Stored lower-cased and trimmed by the application. Email casing is not
    -- significant for the local part in any mail system anyone actually uses,
    -- and storing two spellings of one address is how you get two accounts for
    -- one person. The UNIQUE constraint below only means anything because the
    -- value is normalised before it arrives.
    email                 VARCHAR     NOT NULL,

    full_name             VARCHAR     NOT NULL,
    role                  VARCHAR     NOT NULL,

    -- --- local password authentication -----------------------------------
    -- Nullable: an OIDC-only account has no password, and never having one is
    -- materially safer than having a weak one nobody rotates.
    --
    -- The value is a self-describing modular string carrying its own algorithm
    -- and parameters -- see lib/password.rb. That is what makes the hashing
    -- algorithm upgradeable without a migration: new hashes are written in the
    -- new format, old ones still verify, and each is rewritten on the owner's
    -- next successful sign-in.
    password_hash         VARCHAR,

    -- Forces a change on next sign-in, for a provisioned or reset account.
    must_change_password  BOOLEAN     NOT NULL DEFAULT false,
    password_changed_at   TIMESTAMPTZ,

    -- --- federated authentication ----------------------------------------
    -- Unused today: production will authenticate against Google and Entra, and
    -- development uses local passwords. These columns exist now because adding
    -- a column to a table that carries a foreign key is a full table rebuild in
    -- DuckDB, and paying that later to store two strings would be absurd.
    --
    -- The issuer is the OIDC `iss` claim and the subject is `sub`. Never key a
    -- federated identity on email: an email address can be reassigned to a
    -- different human, and `sub` cannot.
    oidc_issuer           VARCHAR,
    oidc_subject          VARCHAR,

    -- --- account state ----------------------------------------------------
    -- Deactivation rather than deletion. A user who has touched clinical
    -- records has to remain resolvable for the audit trail to mean anything.
    is_active             BOOLEAN     NOT NULL DEFAULT true,
    deactivated_at        TIMESTAMPTZ,

    -- Online-guessing defence. Counted per account rather than per IP because
    -- an attacker rotates addresses far more cheaply than a victim changes
    -- accounts; per-IP rate limiting is a separate, complementary control.
    failed_sign_in_count  INTEGER     NOT NULL DEFAULT 0,
    locked_until          TIMESTAMPTZ,
    last_sign_in_at       TIMESTAMPTZ,

    created_at            TIMESTAMPTZ NOT NULL,
    updated_at            TIMESTAMPTZ NOT NULL,

    -- Optimistic concurrency token, same contract as clinics: the API's
    -- UPDATE ... WHERE version = ? makes the check and the write one statement.
    version               INTEGER     NOT NULL DEFAULT 1,

    PRIMARY KEY (id),

    -- One account per address. This creates an ART index, which is also what
    -- makes sign-in's lookup by email fast.
    UNIQUE (email),

    FOREIGN KEY (role) REFERENCES user_roles (code),

    -- --- domain rules ------------------------------------------------------
    -- A backstop, not the primary validator. The API validates in Ruby to
    -- produce usable field-level errors; these catch everything that bypasses
    -- the API -- backfills, manual UPDATEs, the next service pointed here.

    -- Deliberately loose, matching the API's own rule: every short "strict"
    -- email regex rejects addresses that are real and deliverable. The only
    -- check that proves an address works is sending to it.
    CHECK (length(email) BETWEEN 3 AND 254),
    CHECK (email = lower(email)),
    CHECK (regexp_matches(email, '^[^@[:space:]]+@[^@[:space:]]+$')),

    CHECK (length(trim(full_name)) BETWEEN 1 AND 200),
    CHECK (failed_sign_in_count >= 0),
    CHECK (version >= 1),

    -- An account with no way to authenticate is a provisioning bug that would
    -- otherwise sit undetected until the person tried to sign in.
    CHECK (password_hash IS NOT NULL OR (oidc_issuer IS NOT NULL AND oidc_subject IS NOT NULL)),

    -- A federated identity is meaningless with only half of the pair.
    CHECK ((oidc_issuer IS NULL) = (oidc_subject IS NULL)),

    CHECK (updated_at >= created_at)
);

-- =============================================================================
-- v_user_integrity — the compensating control
--
-- The capability rules moved into user_roles are no longer enforced at write
-- time by the database, and neither is the relationship between is_active and
-- deactivated_at. This view makes violations queryable. Empty is healthy.
-- =============================================================================

CREATE OR REPLACE VIEW v_user_integrity AS
SELECT
    u.id,
    u.email,
    r.code IS NULL                                        AS unknown_role,
    r.retired_at IS NOT NULL                              AS retired_role,
    (NOT u.is_active) AND u.deactivated_at IS NULL        AS missing_deactivated_at,
    u.is_active AND u.deactivated_at IS NOT NULL          AS active_but_deactivated
FROM users u
LEFT JOIN user_roles r ON u.role = r.code
WHERE r.code IS NULL
   OR r.retired_at IS NOT NULL
   OR ((NOT u.is_active) AND u.deactivated_at IS NULL)
   OR (u.is_active AND u.deactivated_at IS NOT NULL);

-- No secondary indexes beyond those PRIMARY KEY, UNIQUE and FOREIGN KEY create
-- implicitly. Sign-in looks up by email, which the UNIQUE constraint already
-- indexes; every other access is by primary key.

-- migrate:verify

-- The seed landed and converged.
SELECT count(*) = 4 FROM user_roles;

-- Every seeded role is present by code, not merely four rows of something.
SELECT count(*) = 4 FROM user_roles
WHERE code IN ('viewer', 'coordinator', 'clinician', 'administrator');

-- Exactly one role manages users. If a rebuild ever silently widened this, the
-- privilege model is broken in a way no other assertion would catch.
SELECT count(*) = 1 FROM user_roles WHERE can_manage_users;

-- Capabilities are monotonic in the intended direction: nothing below
-- clinician reads protected health information.
SELECT count(*) = 0 FROM user_roles
WHERE can_read_phi AND code IN ('viewer', 'coordinator');

-- The foreign key survived. duckdb_constraints() has known gaps in how it
-- reports foreign keys, so treat a failure here as "go look" rather than
-- "definitely broken".
SELECT count(*) >= 1 FROM duckdb_constraints()
WHERE table_name = 'users' AND constraint_type LIKE '%FOREIGN%';

-- The CHECK constraints survived. Nine are declared above; asserting the count
-- is what catches a future rebuild that silently drops one.
SELECT count(*) >= 9 FROM duckdb_constraints()
WHERE table_name = 'users' AND constraint_type = 'CHECK';

-- The uniqueness guarantee behind sign-in survived.
SELECT count(*) >= 1 FROM duckdb_constraints()
WHERE table_name = 'users' AND constraint_type = 'UNIQUE';

-- No user violates a rule that now lives in the reference table.
SELECT count(*) = 0 FROM v_user_integrity;

-- migrate:down

DROP VIEW IF EXISTS v_user_integrity;
-- Order matters: the child holds the foreign key, so it goes first. DuckDB
-- will refuse to drop user_roles while users references it.
DROP TABLE IF EXISTS users;
DROP TABLE IF EXISTS user_roles;
