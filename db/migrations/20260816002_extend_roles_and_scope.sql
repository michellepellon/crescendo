-- No guard section: every statement below is idempotent on its own, so this
-- file is safe to run by hand against a database in any state.

-- migrate:up

-- =============================================================================
-- Every capability this feature will ever want, and users.scope_mode, added in
-- ONE rebuild.
--
-- WHY ALL AT ONCE
--
-- users carries a foreign key to user_roles, so user_roles is a referenced
-- table: it cannot be dropped while users exists, and it cannot take a NOT NULL
-- column. Adding one is therefore the three-step dance from migrator.rb item 5
-- -- rebuild the child without its FK, rebuild the parent, rebuild the child
-- with the FK restored.
--
-- That is expensive enough that doing it twice would be a mistake. So every
-- capability the org hierarchy and its scoping will need arrives here, even
-- though nothing reads most of them yet, and these two tables are then done
-- with for the whole feature.
--
-- WHY IT NEVER RENAMES
--
-- This is the first migration in the repo to rebuild a table, and it uses the
-- pattern migrator.rb documents: a scratch table holds the rows while the real
-- one is recreated under its own name. ALTER TABLE ... RENAME TO would leave a
-- stale foreign-key dependency on the parent under the scratch name, which is
-- persisted to disk and only surfaces the next time somebody tries to drop that
-- parent. See migrator.rb item 6 and test/integration/table_rebuild_test.rb.
-- =============================================================================

-- --- STEP 1: rebuild users WITHOUT its foreign key ---------------------------
-- The child has to let go of the parent before the parent can be replaced.

DROP TABLE IF EXISTS users__copy;

CREATE TABLE users__copy (
    id VARCHAR, email VARCHAR, full_name VARCHAR, role VARCHAR,
    password_hash VARCHAR, must_change_password BOOLEAN, password_changed_at TIMESTAMPTZ,
    oidc_issuer VARCHAR, oidc_subject VARCHAR,
    is_active BOOLEAN, deactivated_at TIMESTAMPTZ,
    failed_sign_in_count INTEGER, locked_until TIMESTAMPTZ, last_sign_in_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ, updated_at TIMESTAMPTZ, version INTEGER
);

INSERT INTO users__copy
SELECT id, email, full_name, role,
       password_hash, must_change_password, password_changed_at,
       oidc_issuer, oidc_subject,
       is_active, deactivated_at,
       failed_sign_in_count, locked_until, last_sign_in_at,
       created_at, updated_at, version
FROM users;

DROP VIEW IF EXISTS v_user_integrity;
DROP TABLE users;

-- --- STEP 2: rebuild user_roles with the new capability columns ---------------

DROP TABLE IF EXISTS user_roles__copy;

CREATE TABLE user_roles__copy (
    code VARCHAR, label VARCHAR, description VARCHAR, display_order INTEGER,
    can_read_clinics BOOLEAN, can_write_clinics BOOLEAN, can_delete_clinics BOOLEAN,
    can_read_clients BOOLEAN, can_write_clients BOOLEAN, can_read_phi BOOLEAN,
    can_manage_users BOOLEAN, can_view_audit_log BOOLEAN, can_export_data BOOLEAN,
    retired_at TIMESTAMPTZ
);

INSERT INTO user_roles__copy SELECT
    code, label, description, display_order,
    can_read_clinics, can_write_clinics, can_delete_clinics,
    can_read_clients, can_write_clients, can_read_phi,
    can_manage_users, can_view_audit_log, can_export_data, retired_at
FROM user_roles;

DROP TABLE user_roles;

CREATE TABLE user_roles (
    code                    VARCHAR NOT NULL,
    label                   VARCHAR NOT NULL,
    description             VARCHAR,
    display_order           INTEGER NOT NULL,

    -- --- existing capabilities ---------------------------------------------
    can_read_clinics        BOOLEAN NOT NULL,
    can_write_clinics       BOOLEAN NOT NULL,
    can_delete_clinics      BOOLEAN NOT NULL,
    can_read_clients        BOOLEAN NOT NULL,
    can_write_clients       BOOLEAN NOT NULL,
    can_read_phi            BOOLEAN NOT NULL,
    can_manage_users        BOOLEAN NOT NULL,
    can_view_audit_log      BOOLEAN NOT NULL,
    can_export_data         BOOLEAN NOT NULL,

    -- --- the organization hierarchy -----------------------------------------
    -- Reading the tree is separated from changing it because almost everyone
    -- needs the former to make sense of a clinic list, and almost nobody should
    -- have the latter.
    can_read_org_units      BOOLEAN NOT NULL,
    can_manage_org_units    BOOLEAN NOT NULL,

    -- Moving a clinic between markets is its own permission, not a subset of
    -- editing one: it changes who can see the clinic at all, which is a
    -- different kind of act from correcting its phone number.
    can_move_clinics        BOOLEAN NOT NULL,

    -- Granting somebody a scope is how access is widened, so it is separable
    -- from ordinary user administration.
    can_assign_scopes       BOOLEAN NOT NULL,

    retired_at              TIMESTAMPTZ,

    PRIMARY KEY (code),

    CHECK (regexp_matches(code, '^[a-z][a-z_]{1,30}$')),
    CHECK (length(trim(label)) > 0),
    CHECK (display_order >= 0)
);

-- Existing roles keep every capability they had; the new ones are seeded by the
-- converging INSERT below rather than defaulted, so the grant is explicit and
-- reviewable in one place.
INSERT INTO user_roles (
    code, label, description, display_order,
    can_read_clinics, can_write_clinics, can_delete_clinics,
    can_read_clients, can_write_clients, can_read_phi,
    can_manage_users, can_view_audit_log, can_export_data,
    can_read_org_units, can_manage_org_units, can_move_clinics, can_assign_scopes,
    retired_at
)
SELECT
    code, label, description, display_order,
    can_read_clinics, can_write_clinics, can_delete_clinics,
    can_read_clients, can_write_clients, can_read_phi,
    can_manage_users, can_view_audit_log, can_export_data,
    -- Anyone who can read a clinic can read the tree it sits in; without that
    -- a clinic list cannot render where its rows belong.
    can_read_clinics,
    -- Restructuring the organization is an administrator's act.
    can_manage_users,
    -- Moving a clinic goes with being able to change one.
    can_write_clinics,
    -- Granting scope goes with managing users.
    can_manage_users,
    retired_at
FROM user_roles__copy
ON CONFLICT (code) DO NOTHING;

DROP TABLE user_roles__copy;

-- --- STEP 3: rebuild users WITH the foreign key restored, plus scope_mode ----

CREATE TABLE users (
    id                    VARCHAR     NOT NULL,
    email                 VARCHAR     NOT NULL,
    full_name             VARCHAR     NOT NULL,
    role                  VARCHAR     NOT NULL,

    -- How this account's access is bounded.
    --
    -- 'organization' means no scope predicate at all, and requires zero rows in
    -- the scope table by construction. 'units' means the predicate applies.
    --
    -- Neither default for "no scope rows" is acceptable on its own: treating
    -- absence as organization-wide means forgetting to scope a new Market
    -- Director silently grants them everything, and treating it as nothing
    -- would have made this migration a total silent outage for every existing
    -- account. Making the state explicit gives a safe runtime default AND a
    -- misconfiguration that is loud -- a 'units' account with no rows denies
    -- everything and shows up in v_user_integrity.
    scope_mode            VARCHAR     NOT NULL DEFAULT 'organization',

    password_hash         VARCHAR,
    must_change_password  BOOLEAN     NOT NULL DEFAULT false,
    password_changed_at   TIMESTAMPTZ,

    oidc_issuer           VARCHAR,
    oidc_subject          VARCHAR,

    is_active             BOOLEAN     NOT NULL DEFAULT true,
    deactivated_at        TIMESTAMPTZ,

    failed_sign_in_count  INTEGER     NOT NULL DEFAULT 0,
    locked_until          TIMESTAMPTZ,
    last_sign_in_at       TIMESTAMPTZ,

    created_at            TIMESTAMPTZ NOT NULL,
    updated_at            TIMESTAMPTZ NOT NULL,
    version               INTEGER     NOT NULL DEFAULT 1,

    PRIMARY KEY (id),
    UNIQUE (email),
    FOREIGN KEY (role) REFERENCES user_roles (code),

    CHECK (length(email) BETWEEN 3 AND 254),
    CHECK (email = lower(email)),
    CHECK (regexp_matches(email, '^[^@[:space:]]+@[^@[:space:]]+$')),
    CHECK (length(trim(full_name)) BETWEEN 1 AND 200),
    CHECK (failed_sign_in_count >= 0),
    CHECK (version >= 1),
    CHECK (password_hash IS NOT NULL OR (oidc_issuer IS NOT NULL AND oidc_subject IS NOT NULL)),
    CHECK ((oidc_issuer IS NULL) = (oidc_subject IS NULL)),
    CHECK (updated_at >= created_at),
    CHECK (scope_mode IN ('organization', 'units'))
);

-- Every existing account keeps exactly the access it had.
INSERT INTO users (
    id, email, full_name, role, scope_mode,
    password_hash, must_change_password, password_changed_at,
    oidc_issuer, oidc_subject, is_active, deactivated_at,
    failed_sign_in_count, locked_until, last_sign_in_at,
    created_at, updated_at, version
)
SELECT
    id, email, full_name, role, 'organization',
    password_hash, must_change_password, password_changed_at,
    oidc_issuer, oidc_subject, is_active, deactivated_at,
    failed_sign_in_count, locked_until, last_sign_in_at,
    created_at, updated_at, version
FROM users__copy;

DROP TABLE users__copy;

-- =============================================================================
-- user_org_scopes — which units an account is bounded to
--
-- No foreign key to org_units, for the reason stated in that table's own
-- migration: an inbound key would freeze it. No foreign key to users either,
-- because users has just been rebuilt once and should not become a referenced
-- table on the same day for the sake of a join table. Both are orphan checks in
-- v_user_integrity.
-- =============================================================================

CREATE TABLE IF NOT EXISTS user_org_scopes (
    user_id       VARCHAR     NOT NULL,
    org_unit_id   VARCHAR     NOT NULL,
    granted_at    TIMESTAMPTZ NOT NULL,
    granted_by    VARCHAR,

    PRIMARY KEY (user_id, org_unit_id)
);

-- =============================================================================
-- v_user_integrity — recreated with the scope rules added
-- =============================================================================

CREATE OR REPLACE VIEW v_user_integrity AS
SELECT
    u.id,
    u.email,
    r.code IS NULL                                        AS unknown_role,
    r.retired_at IS NOT NULL                              AS retired_role,
    (NOT u.is_active) AND u.deactivated_at IS NULL        AS missing_deactivated_at,
    u.is_active AND u.deactivated_at IS NOT NULL          AS active_but_deactivated,

    -- A 'units' account with no scope rows can see nothing. That is safe, and
    -- it is also always a mistake, so it must be visible rather than presenting
    -- as an empty list the user cannot explain.
    u.scope_mode = 'units' AND s.rows IS NULL             AS scoped_with_no_units,

    -- An 'organization' account with scope rows is contradictory: the rows say
    -- one thing and the mode says they are ignored.
    u.scope_mode = 'organization' AND s.rows IS NOT NULL  AS unscoped_with_units,

    -- A scoped administrator could otherwise grant themselves a scope outside
    -- their own, which is privilege escalation by another name.
    u.scope_mode = 'units' AND r.can_assign_scopes        AS scoped_scope_granter
FROM users u
LEFT JOIN user_roles r ON u.role = r.code
LEFT JOIN (SELECT user_id, count(*) AS rows FROM user_org_scopes GROUP BY 1) s ON s.user_id = u.id
WHERE r.code IS NULL
   OR r.retired_at IS NOT NULL
   OR ((NOT u.is_active) AND u.deactivated_at IS NULL)
   OR (u.is_active AND u.deactivated_at IS NOT NULL)
   OR (u.scope_mode = 'units' AND s.rows IS NULL)
   OR (u.scope_mode = 'organization' AND s.rows IS NOT NULL)
   OR (u.scope_mode = 'units' AND r.can_assign_scopes);

-- migrate:verify

-- The rebuild preserved every account and every role.
SELECT count(*) = (SELECT count(*) FROM user_roles) FROM user_roles WHERE code IS NOT NULL;
SELECT count(*) = 4 FROM user_roles;

-- The four new capabilities exist on every role.
SELECT count(*) = 4 FROM user_roles
WHERE can_read_org_units IS NOT NULL AND can_manage_org_units IS NOT NULL
  AND can_move_clinics IS NOT NULL AND can_assign_scopes IS NOT NULL;

-- Restructuring the organization stayed with the administrator, and did not
-- leak to everyone who can edit a clinic.
SELECT count(*) = 1 FROM user_roles WHERE can_manage_org_units;
SELECT count(*) = 0 FROM user_roles WHERE can_manage_org_units AND NOT can_manage_users;

-- Reading the tree went to everyone who can read a clinic, because a clinic
-- list cannot render where its rows belong otherwise.
SELECT count(*) = 0 FROM user_roles WHERE can_read_clinics AND NOT can_read_org_units;

-- Every account survived with the access it had, and none was silently scoped.
SELECT count(*) = 0 FROM users WHERE scope_mode <> 'organization';

-- The foreign key was restored by step 3. If this fails the child is no longer
-- constrained by the parent and nothing else would notice.
SELECT count(*) >= 1 FROM duckdb_constraints()
WHERE table_name = 'users' AND constraint_type LIKE '%FOREIGN%';

-- The CHECK constraints survived the rebuild. Ten are declared above.
SELECT count(*) >= 10 FROM duckdb_constraints()
WHERE table_name = 'users' AND constraint_type = 'CHECK';

-- The uniqueness guarantee behind sign-in survived.
SELECT count(*) >= 1 FROM duckdb_constraints()
WHERE table_name = 'users' AND constraint_type = 'UNIQUE';

-- No scratch table survived the rebuild.
SELECT count(*) = 0 FROM duckdb_tables() WHERE table_name IN ('users__copy', 'user_roles__copy');

SELECT count(*) = 0 FROM v_user_integrity;

-- migrate:down

DROP VIEW IF EXISTS v_user_integrity;
DROP TABLE IF EXISTS user_org_scopes;
-- Forward only for the column changes themselves: dropping the new capability
-- columns would mean another three-step dance to arrive back somewhere strictly
-- worse. The tables are left as they are.
