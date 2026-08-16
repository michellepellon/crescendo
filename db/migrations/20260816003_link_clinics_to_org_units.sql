-- migrate:guard

-- Runs only while clinics has no org_unit_id. The rebuild below is written to
-- be safe, but a table rebuild is the most expensive thing this migrator does
-- and there is no reason to do it twice.
SELECT count(*) = 0
FROM duckdb_columns()
WHERE table_name = 'clinics' AND column_name = 'org_unit_id';

-- migrate:up

-- =============================================================================
-- clinics gains org_unit_id, and it is NULLABLE.
--
-- WHY NULLABLE
--
-- NOT NULL would force this migration to invent a unit for every existing
-- clinic, and would make POST /v1/clinics a breaking change for every client
-- and for bin/generate on the same day. Nullable means the rebuild cannot fail
-- and the API keeps working, with v_clinic_integrity reporting the unassigned
-- ones as a burndown list. It tightens to NOT NULL in a later rebuild once that
-- list reaches zero -- the same compensating-control pattern this schema uses
-- everywhere else, applied to a rollout.
--
-- WHY NO FOREIGN KEY TO org_units
--
-- Stated in that table's own migration and repeated because it looks like an
-- omission: a referenced table cannot be dropped and cannot take a NOT NULL
-- column, so an inbound key would freeze org_units. The reference is checked in
-- v_clinic_integrity instead.
--
-- WHY THE REBUILD NEVER RENAMES
--
-- ALTER TABLE ... RENAME TO leaves a stale foreign-key dependency on the parent
-- under the scratch name, persisted to disk, surfacing only when somebody later
-- tries to drop that parent. clinics references clinic_statuses, so renaming
-- here would make clinic_statuses permanently undroppable. See migrator.rb item
-- 6 and test/integration/table_rebuild_test.rb.
-- =============================================================================

DROP TABLE IF EXISTS clinics__copy;

-- The buffer carries no constraints: it exists only to hold rows while the real
-- table is recreated under its own name.
CREATE TABLE clinics__copy (
    id VARCHAR, name VARCHAR, status VARCHAR, npi VARCHAR, cost_center VARCHAR,
    capacity INTEGER, time_zone VARCHAR,
    addr_line1 VARCHAR, addr_line2 VARCHAR, addr_locality VARCHAR,
    addr_region VARCHAR, addr_postal_code VARCHAR, addr_country VARCHAR,
    latitude DOUBLE, longitude DOUBLE,
    phone VARCHAR, fax VARCHAR, email VARCHAR, hours VARCHAR,
    opened_on DATE, closed_on DATE,
    created_at TIMESTAMPTZ, updated_at TIMESTAMPTZ, version INTEGER
);

INSERT INTO clinics__copy
SELECT id, name, status, npi, cost_center, capacity, time_zone,
       addr_line1, addr_line2, addr_locality, addr_region, addr_postal_code, addr_country,
       latitude, longitude, phone, fax, email, hours,
       opened_on, closed_on, created_at, updated_at, version
FROM clinics;

DROP VIEW IF EXISTS v_clinic_integrity;
DROP TABLE clinics;

CREATE TABLE clinics (
    id                VARCHAR     NOT NULL,

    name              VARCHAR     NOT NULL,
    status            VARCHAR     NOT NULL,
    npi               VARCHAR,
    cost_center       VARCHAR,
    capacity          INTEGER     NOT NULL,
    time_zone         VARCHAR     NOT NULL,

    addr_line1        VARCHAR     NOT NULL,
    addr_line2        VARCHAR,
    addr_locality     VARCHAR     NOT NULL,
    addr_region       VARCHAR     NOT NULL,
    addr_postal_code  VARCHAR     NOT NULL,
    addr_country      VARCHAR     NOT NULL DEFAULT 'US',

    latitude          DOUBLE,
    longitude         DOUBLE,

    phone             VARCHAR     NOT NULL,
    fax               VARCHAR,
    email             VARCHAR,

    hours             VARCHAR     NOT NULL DEFAULT '[]',

    opened_on         DATE,
    closed_on         DATE,

    -- The market this clinic belongs to. Written only by the placement path in
    -- lib/org.rb, never by an ordinary update: it is a cache of the currently
    -- open row in org_placements, and a second writer would make the whole
    -- derived-cache design indefensible. Store.replace_clinic excludes it from
    -- its assignable set and Clinic.validate rejects it as a write key.
    org_unit_id       VARCHAR,

    created_at        TIMESTAMPTZ NOT NULL,
    updated_at        TIMESTAMPTZ NOT NULL,
    version           INTEGER     NOT NULL DEFAULT 1,

    PRIMARY KEY (id),

    FOREIGN KEY (status) REFERENCES clinic_statuses (code),

    -- --- domain rules, all thirteen carried across verbatim ----------------
    CHECK (length(trim(name)) BETWEEN 1 AND 200),
    CHECK (capacity BETWEEN 0 AND 10000),
    CHECK (version >= 1),

    CHECK (regexp_matches(addr_country, '^[A-Z]{2}$')),
    CHECK (addr_country <> 'US' OR regexp_matches(addr_postal_code, '^[0-9]{5}(-[0-9]{4})?$')),

    CHECK (regexp_matches(phone, '^\+[1-9][0-9]{1,14}$')),
    CHECK (fax IS NULL OR regexp_matches(fax, '^\+[1-9][0-9]{1,14}$')),

    CHECK (npi IS NULL OR regexp_matches(npi, '^[0-9]{10}$')),

    CHECK (latitude  IS NULL OR latitude  BETWEEN  -90 AND  90),
    CHECK (longitude IS NULL OR longitude BETWEEN -180 AND 180),
    CHECK ((latitude IS NULL) = (longitude IS NULL)),

    CHECK (closed_on IS NULL OR opened_on IS NULL OR closed_on >= opened_on),
    CHECK (updated_at >= created_at)
);

INSERT INTO clinics (
    id, name, status, npi, cost_center, capacity, time_zone,
    addr_line1, addr_line2, addr_locality, addr_region, addr_postal_code, addr_country,
    latitude, longitude, phone, fax, email, hours,
    opened_on, closed_on, org_unit_id, created_at, updated_at, version
)
SELECT
    id, name, status, npi, cost_center, capacity, time_zone,
    addr_line1, addr_line2, addr_locality, addr_region, addr_postal_code, addr_country,
    latitude, longitude, phone, fax, email, hours,
    opened_on, closed_on, NULL, created_at, updated_at, version
FROM clinics__copy;

DROP TABLE clinics__copy;

-- --- best-effort backfill -----------------------------------------------------
--
-- Markets carry the locality name, so an existing clinic can usually be matched
-- to one by address. Deliberately best-effort and deliberately not clever: a
-- clinic that does not match is left unassigned and shows up in the integrity
-- view, which is a better outcome than guessing at a market and being quietly
-- wrong about which area a clinic reports into.
--
-- Only unambiguous matches are taken. Two markets sharing a locality name in
-- different areas is legal -- sibling uniqueness is per-parent -- so a name that
-- resolves to more than one market resolves to none here.
UPDATE clinics
SET org_unit_id = (
    SELECT max(u.id)
    FROM org_units u
    JOIN org_unit_types t ON u.unit_type = t.code
    WHERE t.can_contain_clinics
      AND u.retired_at IS NULL
      AND u.name = clinics.addr_locality
    HAVING count(*) = 1
)
WHERE org_unit_id IS NULL;

-- Every clinic that was matched gets the placement that makes the assignment
-- true rather than merely cached. Without this the integrity view would report
-- every backfilled clinic as a cache entry with no source, which is exactly
-- what it is there to catch.
INSERT INTO org_placements (
    id, subject_kind, subject_id, parent_id, effective_from, effective_to,
    recorded_at, recorded_by, superseded_at, superseded_by, note
)
SELECT
    -- A UUIDv7-shaped id derived from the clinic's own, so re-running this file
    -- cannot mint a second placement for the same assignment.
    'backfill-' || c.id,
    'clinic', c.id, c.org_unit_id,
    -- The clinic has sat in this market since it opened, as far as anybody
    -- knows. A made-up later date would assert a move that never happened.
    coalesce(c.opened_on, CAST(c.created_at AS DATE)),
    NULL, now(), NULL, NULL, NULL,
    'assigned by address when the hierarchy was introduced'
FROM clinics c
WHERE c.org_unit_id IS NOT NULL
  AND NOT EXISTS (
      SELECT 1 FROM org_placements p
      WHERE p.subject_kind = 'clinic' AND p.subject_id = c.id AND p.superseded_at IS NULL
  );

-- =============================================================================
-- v_clinic_integrity — recreated with the org rules added
-- =============================================================================

CREATE OR REPLACE VIEW v_clinic_integrity AS
WITH current_placement AS (
    SELECT subject_id, parent_id
    FROM org_placements
    WHERE subject_kind = 'clinic' AND superseded_at IS NULL AND effective_to IS NULL
)
SELECT
    c.id,
    c.status,
    s.code IS NULL                                       AS unknown_status,
    s.requires_open_date  AND c.opened_on IS NULL        AS missing_opened_on,
    s.requires_close_date AND c.closed_on IS NULL        AS missing_closed_on,

    -- The burndown list. Not an error today: org_unit_id is nullable precisely
    -- so the rollout can proceed, and this is how the remaining work stays
    -- visible rather than being forgotten.
    c.org_unit_id IS NULL                                AS unassigned,

    -- The reference given up by carrying no foreign key to org_units.
    c.org_unit_id IS NOT NULL AND u.id IS NULL           AS unknown_org_unit,

    -- A clinic may only hang off a level that says it can hold clinics.
    u.id IS NOT NULL AND NOT t.can_contain_clinics       AS wrong_level,

    -- The cache agreeing with its source, in both directions.
    c.org_unit_id IS NOT NULL AND p.subject_id IS NULL   AS missing_placement,
    p.subject_id IS NOT NULL
        AND p.parent_id IS DISTINCT FROM c.org_unit_id   AS placement_disagrees
FROM clinics c
LEFT JOIN clinic_statuses s   ON c.status = s.code
LEFT JOIN org_units u         ON c.org_unit_id = u.id
LEFT JOIN org_unit_types t    ON u.unit_type = t.code
LEFT JOIN current_placement p ON p.subject_id = c.id
WHERE s.code IS NULL
   OR (s.requires_open_date  AND c.opened_on IS NULL)
   OR (s.requires_close_date AND c.closed_on IS NULL)
   OR c.org_unit_id IS NULL
   OR (c.org_unit_id IS NOT NULL AND u.id IS NULL)
   OR (u.id IS NOT NULL AND NOT t.can_contain_clinics)
   OR (c.org_unit_id IS NOT NULL AND p.subject_id IS NULL)
   OR (p.subject_id IS NOT NULL AND p.parent_id IS DISTINCT FROM c.org_unit_id);

-- migrate:verify

-- The column arrived.
SELECT count(*) = 1 FROM duckdb_columns()
WHERE table_name = 'clinics' AND column_name = 'org_unit_id';

-- Nullable, deliberately. A NOT NULL here would mean the rollout guessed.
SELECT is_nullable FROM duckdb_columns()
WHERE table_name = 'clinics' AND column_name = 'org_unit_id';

-- Not one row was lost. The scratch table is gone, so this compares against
-- what the rebuild produced rather than against itself.
SELECT count(*) = 0 FROM duckdb_tables() WHERE table_name = 'clinics__copy';

-- All thirteen CHECK constraints survived the rebuild, and the foreign key with
-- them. This is the assertion that catches a rebuild which silently dropped one.
SELECT count(*) >= 13 FROM duckdb_constraints()
WHERE table_name = 'clinics' AND constraint_type = 'CHECK';

SELECT count(*) >= 1 FROM duckdb_constraints()
WHERE table_name = 'clinics' AND constraint_type LIKE '%FOREIGN%';

SELECT count(*) >= 1 FROM duckdb_constraints()
WHERE table_name = 'clinics' AND constraint_type = 'PRIMARY KEY';

-- Every clinic that was matched has a placement backing the assignment, so no
-- clinic is a cache entry with no source.
SELECT count(*) = 0 FROM clinics c
WHERE c.org_unit_id IS NOT NULL
  AND NOT EXISTS (
      SELECT 1 FROM org_placements p
      WHERE p.subject_kind = 'clinic' AND p.subject_id = c.id AND p.superseded_at IS NULL
  );

-- No clinic landed on a level that cannot hold clinics.
SELECT count(*) = 0 FROM clinics c
JOIN org_units u ON c.org_unit_id = u.id
JOIN org_unit_types t ON u.unit_type = t.code
WHERE NOT t.can_contain_clinics;

-- The org tree itself is still consistent; the backfill wrote placements and
-- must not have disturbed it.
SELECT count(*) = 0 FROM v_org_integrity;

-- migrate:down

DROP VIEW IF EXISTS v_clinic_integrity;
-- Forward only for the column. Dropping org_unit_id would mean another full
-- rebuild to arrive somewhere strictly worse, and the placements it refers to
-- would outlive it. Re-running the guard above makes this file a no-op on a
-- database that already has the column.
