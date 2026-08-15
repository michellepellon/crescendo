-- No guard section: every statement below is idempotent on its own, so this
-- file is safe to run by hand against a database in any state.

-- migrate:up

-- =============================================================================
-- clinic_statuses — the reference table
--
-- The valid set of statuses is data, not schema. Adding 'pending_licensure'
-- when a new state's regulations require it is an INSERT, not a migration, and
-- not a coordinated deploy across environments.
--
-- DESIGN THIS TABLE GENEROUSLY. Once clinics carries a foreign key to it, this
-- table's *shape* is frozen: DuckDB cannot drop a referenced table, and cannot
-- drop a constraint, so adding a column here means rebuilding clinics without
-- its FK, rebuilding this table, then rebuilding clinics with the FK again.
-- Adding a ROW is always free. Adding a COLUMN is three rebuilds. Every column
-- you might plausibly want belongs here now.
-- =============================================================================

CREATE TABLE IF NOT EXISTS clinic_statuses (
    code                    VARCHAR NOT NULL,
    label                   VARCHAR NOT NULL,
    description             VARCHAR,

    -- Presentation order for pickers and reports. Explicit, because
    -- alphabetical order of the codes is meaningless to a human.
    display_order           INTEGER NOT NULL,

    -- Is the clinic serving clients right now?
    is_operational          BOOLEAN NOT NULL,

    -- Does its capacity count toward network totals? Distinct from the above:
    -- a temporarily closed clinic still holds its capacity in the plan.
    counts_toward_capacity  BOOLEAN NOT NULL,

    -- Cross-field rules as DATA rather than CHECK constraints. This is the
    -- whole trade: moving these here is what lets a new status arrive without
    -- a schema change, at the cost of the database no longer backstopping the
    -- rule. v_clinic_integrity below is the compensating control.
    requires_open_date      BOOLEAN NOT NULL,
    requires_close_date     BOOLEAN NOT NULL,

    -- Soft retirement. Never DELETE a status: existing clinics reference it,
    -- and the FK would reject the delete anyway. Retiring hides it from
    -- pickers while leaving history intact.
    retired_at              TIMESTAMPTZ,

    PRIMARY KEY (code),

    CHECK (regexp_matches(code, '^[a-z][a-z_]{1,30}$')),
    CHECK (length(trim(label)) > 0),
    CHECK (display_order >= 0)
);

-- ON CONFLICT makes the seed converge rather than merely not-fail: re-running
-- this file corrects a label someone edited by hand in production. retired_at
-- is deliberately excluded from the update so a soft retirement survives.
INSERT INTO clinic_statuses (
    code, label, description, display_order,
    is_operational, counts_toward_capacity, requires_open_date, requires_close_date
) VALUES
    ('planned', 'Planned',
     'Signed or under construction. Not yet serving clients.',
     10, false, false, false, false),

    ('open', 'Open',
     'Serving clients.',
     20, true, true, true, false),

    ('temporarily_closed', 'Temporarily Closed',
     'Not serving clients but expected to reopen — weather, staffing or facilities.',
     30, false, true, true, false),

    ('closed', 'Closed',
     'Permanently closed.',
     40, false, false, true, true)
ON CONFLICT (code) DO UPDATE SET
    label                  = EXCLUDED.label,
    description            = EXCLUDED.description,
    display_order          = EXCLUDED.display_order,
    is_operational         = EXCLUDED.is_operational,
    counts_toward_capacity = EXCLUDED.counts_toward_capacity,
    requires_open_date     = EXCLUDED.requires_open_date,
    requires_close_date    = EXCLUDED.requires_close_date;

-- =============================================================================
-- clinics
-- =============================================================================

CREATE TABLE IF NOT EXISTS clinics (
    -- UUIDv7 stored as text. The v7 layout is time-ordered, so lexicographic
    -- ordering on the string is chronological ordering on creation — which is
    -- what makes `WHERE id > ?` a valid pagination cursor with no separate
    -- sort key.
    id                VARCHAR     NOT NULL,

    name              VARCHAR     NOT NULL,
    status            VARCHAR     NOT NULL,
    npi               VARCHAR,
    cost_center       VARCHAR,
    capacity          INTEGER     NOT NULL,

    -- IANA zone name, e.g. America/Chicago. Never an offset, never an
    -- abbreviation: an operator spanning Eastern/Central/Mountain needs a value
    -- that survives DST, and 'CST' is wrong two-thirds of the year.
    time_zone         VARCHAR     NOT NULL,

    addr_line1        VARCHAR     NOT NULL,
    addr_line2        VARCHAR,
    addr_locality     VARCHAR     NOT NULL,
    addr_region       VARCHAR     NOT NULL,
    addr_postal_code  VARCHAR     NOT NULL,
    addr_country      VARCHAR     NOT NULL DEFAULT 'US',

    latitude          DOUBLE,
    longitude         DOUBLE,

    -- E.164, canonical: no spaces, dashes or parentheses. One stored form is
    -- what makes matching against payroll, the EHR and the phone system work.
    phone             VARCHAR     NOT NULL,
    fax               VARCHAR,
    email             VARCHAR,

    -- JSON array of {day, opens, closes}, local wall-clock. A document rather
    -- than a child table because it is always read and written whole. Promote
    -- it the day someone asks "which clinics are open at 6pm Saturday" in SQL.
    hours             VARCHAR     NOT NULL DEFAULT '[]',

    -- DATE, not TIMESTAMP: a clinic opens on a day, and pretending otherwise
    -- invents a timezone question with no correct answer.
    opened_on         DATE,
    closed_on         DATE,

    created_at        TIMESTAMPTZ NOT NULL,
    updated_at        TIMESTAMPTZ NOT NULL,

    -- Optimistic concurrency token. The API's UPDATE ... WHERE version = ?
    -- makes the check and the write one atomic statement; this column is the
    -- only reason that works.
    version           INTEGER     NOT NULL DEFAULT 1,

    PRIMARY KEY (id),

    -- Referential integrity against the reference table.
    --
    -- Comment this line out if you would rather keep the schema fluid. The FK
    -- creates an ART index on status and freezes clinic_statuses' shape; the
    -- alternative is app-level validation plus v_clinic_integrity as a
    -- scheduled check, which catches the same violations a few minutes later
    -- instead of at write time. Note DuckDB parses ON DELETE CASCADE but does
    -- not honour it, so do not bother adding one.
    FOREIGN KEY (status) REFERENCES clinic_statuses (code),

    -- --- domain rules ------------------------------------------------------
    -- A backstop, not the primary validator. DuckDB reports only "CHECK
    -- constraint failed on table clinics" with no indication of which rule
    -- broke, so the API validates in Ruby to produce usable errors. What these
    -- catch is everything that bypasses the API: backfills, manual UPDATEs,
    -- the next service someone points at this table.
    --
    -- Note what is NOT here: the status-to-date rules moved into
    -- clinic_statuses as data. That is the deliberate cost of the reference
    -- table.

    CHECK (length(trim(name)) BETWEEN 1 AND 200),
    CHECK (capacity BETWEEN 0 AND 10000),
    CHECK (version >= 1),

    CHECK (regexp_matches(addr_country, '^[A-Z]{2}$')),
    CHECK (addr_country <> 'US' OR regexp_matches(addr_postal_code, '^[0-9]{5}(-[0-9]{4})?$')),

    CHECK (regexp_matches(phone, '^\+[1-9][0-9]{1,14}$')),
    CHECK (fax IS NULL OR regexp_matches(fax, '^\+[1-9][0-9]{1,14}$')),

    -- 10 digits; the Luhn check over the 80840 prefix stays in the API, since
    -- expressing it here would be unreadable and unmaintainable.
    CHECK (npi IS NULL OR regexp_matches(npi, '^[0-9]{10}$')),

    CHECK (latitude  IS NULL OR latitude  BETWEEN  -90 AND  90),
    CHECK (longitude IS NULL OR longitude BETWEEN -180 AND 180),
    -- A half-populated coordinate is worse than none: it renders on a map.
    CHECK ((latitude IS NULL) = (longitude IS NULL)),

    CHECK (closed_on IS NULL OR opened_on IS NULL OR closed_on >= opened_on),
    CHECK (updated_at >= created_at)
);

-- =============================================================================
-- v_clinic_integrity — the compensating control
--
-- Rules that moved out of CHECK constraints and into clinic_statuses are no
-- longer enforced at write time by the database. This view makes violations
-- queryable. Run it in the migration verify below, and on a schedule.
-- Empty is healthy.
-- =============================================================================

CREATE OR REPLACE VIEW v_clinic_integrity AS
SELECT
    c.id,
    c.status,
    s.code IS NULL                                     AS unknown_status,
    s.requires_open_date  AND c.opened_on IS NULL      AS missing_opened_on,
    s.requires_close_date AND c.closed_on IS NULL      AS missing_closed_on
FROM clinics c
LEFT JOIN clinic_statuses s ON c.status = s.code
WHERE s.code IS NULL
   OR (s.requires_open_date  AND c.opened_on IS NULL)
   OR (s.requires_close_date AND c.closed_on IS NULL);

-- No secondary indexes beyond those the PRIMARY KEY and FOREIGN KEY create
-- implicitly. DuckDB maintains min/max zone maps per row group automatically,
-- which is what accelerates the range and equality filters this table sees. An
-- explicit ART index would be memory-resident, a write-path cost, and another
-- dependency blocking future ALTER TABLE.

-- migrate:verify

-- The seed landed and converged.
SELECT count(*) = 4 FROM clinic_statuses;

-- Every seeded status is present by code, not merely four rows of something.
SELECT count(*) = 4 FROM clinic_statuses
WHERE code IN ('planned', 'open', 'temporarily_closed', 'closed');

-- The foreign key survived. duckdb_constraints() has known gaps in how it
-- reports foreign keys, so treat a failure here as "go look" rather than
-- "definitely broken".
SELECT count(*) >= 1 FROM duckdb_constraints()
WHERE table_name = 'clinics' AND constraint_type LIKE '%FOREIGN%';

-- The CHECK constraints survived. Twelve are declared above; asserting the
-- count is what catches a future rebuild that silently drops one.
SELECT count(*) >= 12 FROM duckdb_constraints()
WHERE table_name = 'clinics' AND constraint_type = 'CHECK';

-- No clinic violates a rule that now lives in the reference table.
SELECT count(*) = 0 FROM v_clinic_integrity;

-- migrate:down

DROP VIEW IF EXISTS v_clinic_integrity;
-- Order matters: the child holds the foreign key, so it goes first. DuckDB
-- will refuse to drop clinic_statuses while clinics references it.
DROP TABLE IF EXISTS clinics;
DROP TABLE IF EXISTS clinic_statuses;
