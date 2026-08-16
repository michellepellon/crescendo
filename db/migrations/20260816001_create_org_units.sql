-- No guard section: every statement below is idempotent on its own, so this
-- file is safe to run by hand against a database in any state.

-- migrate:up

-- =============================================================================
-- org_unit_types — the reference table
--
-- The set of levels is data, not schema. An operator that grows a Region tier
-- between Area and Market adds a row here; it does not get a migration, a new
-- table, and a rebuild of everything below it. That is the whole reason this is
-- one org_units table rather than separate `areas` and `markets` tables.
--
-- DESIGN THIS TABLE GENEROUSLY. Once org_units carries a foreign key to it,
-- this table's *shape* is frozen: DuckDB cannot drop a referenced table and
-- cannot add a NOT NULL column to one, so adding a column here means rebuilding
-- org_units without its FK, rebuilding this table, then rebuilding org_units
-- with the FK again. Adding a ROW is always free. Every column you might
-- plausibly want belongs here now.
-- =============================================================================

CREATE TABLE IF NOT EXISTS org_unit_types (
    code                    VARCHAR NOT NULL,
    label                   VARCHAR NOT NULL,
    description             VARCHAR,

    display_order           INTEGER NOT NULL,

    -- Where this type sits in the tree. Denormalised onto org_units.depth and
    -- pinned there by a CHECK, because a CHECK cannot reach across tables to
    -- ask this question itself. v_org_integrity is the compensating control.
    depth                   INTEGER NOT NULL,

    -- --- structural rules, as DATA -----------------------------------------
    -- What a type may contain and require. Moving these here is what lets a new
    -- level arrive without a code change; the cost is that the database can no
    -- longer enforce them, which is the same trade clinic_statuses made.
    is_root                 BOOLEAN NOT NULL,
    requires_parent         BOOLEAN NOT NULL,
    can_contain_units       BOOLEAN NOT NULL,
    can_contain_clinics     BOOLEAN NOT NULL,

    -- --- operational rules, unused today ------------------------------------
    -- An Area VP and a Market Director are real roles, and reporting rolls up
    -- through some levels and not others. Nothing reads these yet. They are
    -- here because the alternative is three table rebuilds later.
    allows_leader           BOOLEAN NOT NULL,
    counts_toward_rollup    BOOLEAN NOT NULL,
    is_scope_assignable     BOOLEAN NOT NULL,

    -- Soft retirement. Never DELETE a type: existing units reference it, and
    -- the FK would reject the delete anyway.
    retired_at              TIMESTAMPTZ,

    PRIMARY KEY (code),

    CHECK (regexp_matches(code, '^[a-z][a-z_]{1,30}$')),
    CHECK (length(trim(label)) > 0),
    CHECK (display_order >= 0),
    CHECK (depth >= 0),

    -- The root is the one type with no parent, and the only one. Both halves
    -- are checkable within the row.
    CHECK (is_root = (depth = 0)),
    CHECK (requires_parent = (depth > 0))
);

-- ON CONFLICT makes the seed converge rather than merely not-fail, and excludes
-- retired_at so a soft retirement survives a re-run.
INSERT INTO org_unit_types (
    code, label, description, display_order, depth,
    is_root, requires_parent, can_contain_units, can_contain_clinics,
    allows_leader, counts_toward_rollup, is_scope_assignable
) VALUES
    ('organization', 'Organization',
     'The operator itself. Exactly one, and the root of everything below it.',
     10, 0, true, false, true, false, true, true, true),

    ('area', 'Area',
     'A group of markets, usually a multi-state region with its own leadership.',
     20, 1, false, true, true, false, true, true, true),

    ('market', 'Market',
     'A metro or sub-region. Clinics hang directly off a market.',
     30, 2, false, true, false, true, true, true, true)
ON CONFLICT (code) DO UPDATE SET
    label                = EXCLUDED.label,
    description          = EXCLUDED.description,
    display_order        = EXCLUDED.display_order,
    depth                = EXCLUDED.depth,
    is_root              = EXCLUDED.is_root,
    requires_parent      = EXCLUDED.requires_parent,
    can_contain_units    = EXCLUDED.can_contain_units,
    can_contain_clinics  = EXCLUDED.can_contain_clinics,
    allows_leader        = EXCLUDED.allows_leader,
    counts_toward_rollup = EXCLUDED.counts_toward_rollup,
    is_scope_assignable  = EXCLUDED.is_scope_assignable;

-- =============================================================================
-- org_units — the tree above clinics
--
-- NOTHING POINTS AT THIS TABLE, DELIBERATELY.
--
-- Every other entity here carries a foreign key to its reference table, and
-- this one does too (unit_type). What it does NOT have is anything referencing
-- *it* — not clinics.org_unit_id, not org_placements.parent_id. That inverts
-- the house convention on purpose. A referenced table cannot be dropped and
-- cannot take a NOT NULL column, so an inbound FK would freeze the newest and
-- least settled table in the system on the day it was created. The referential
-- rules live in the application, with v_org_integrity as the compensating
-- control, exactly as the status-to-date rules do for clinics.
--
-- parent_id also carries no SELF-referencing FK, for a harder reason: with one,
-- an interior node cannot be re-parented at all. DuckDB refuses
-- `UPDATE org_units SET parent_id = ...` for any row that has children,
-- including a no-op that writes back the value already there. Moving a market
-- between areas is an ordinary business event, so a constraint that forbids it
-- is not a constraint worth having. See migrator.rb item 5.
-- =============================================================================

CREATE TABLE IF NOT EXISTS org_units (
    -- UUIDv7 as text, same rationale as clinics: time-ordered, so the primary
    -- key is also a valid keyset pagination cursor.
    id                VARCHAR     NOT NULL,

    unit_type         VARCHAR     NOT NULL,
    name              VARCHAR     NOT NULL,

    -- An operator's own short identifier, if it has one. Opaque here.
    code              VARCHAR,

    -- Plain column. See the banner above.
    parent_id         VARCHAR,

    -- The materialised ancestor chain, built from ids and never from names, so
    -- renaming a unit does not invalidate every path beneath it. Leading AND
    -- trailing delimiter, or '/a/b%' would match '/a/bb/'.
    --
    -- This is a derived cache of org_placements, written in the same
    -- transaction as the placement it reflects. It has exactly one writer, and
    -- v_org_integrity proves it agrees with the source.
    path              VARCHAR     NOT NULL,

    -- Denormalised from org_unit_types.depth so it can be CHECKed within the
    -- row and sorted on without a join.
    depth             INTEGER     NOT NULL,

    -- TRUE on the single root, NULL everywhere else. A nullable marker rather
    -- than a boolean, because NULLs do not collide in a unique index while
    -- `false` values would — which is what makes "exactly one root" expressible
    -- at all. See the index below.
    is_root           BOOLEAN,

    retired_at        TIMESTAMPTZ,

    created_at        TIMESTAMPTZ NOT NULL,
    updated_at        TIMESTAMPTZ NOT NULL,
    version           INTEGER     NOT NULL DEFAULT 1,

    PRIMARY KEY (id),

    FOREIGN KEY (unit_type) REFERENCES org_unit_types (code),

    -- --- domain rules ------------------------------------------------------
    -- A backstop, not the primary validator. What a CHECK cannot do here is
    -- reach org_unit_types to confirm depth matches the type, or reach the
    -- parent row to confirm the parent is one level up. Both live in the
    -- application and in v_org_integrity.

    CHECK (length(trim(name)) BETWEEN 1 AND 200),
    CHECK (code IS NULL OR length(trim(code)) > 0),
    CHECK (depth >= 0),
    CHECK (version >= 1),
    CHECK (updated_at >= created_at),

    -- The root is exactly the parentless node.
    CHECK ((depth = 0) = (parent_id IS NULL)),
    CHECK (is_root IS NULL OR (is_root AND depth = 0)),

    -- A path is delimited at both ends and contains this node's own id.
    CHECK (starts_with(path, '/')),
    CHECK (ends_with(path, '/')),
    CHECK (contains(path, '/' || id || '/'))
);

-- Exactly one root. `is_root` is TRUE on that row and NULL on every other, and
-- NULLs do not collide in a unique index — so this permits one TRUE and any
-- number of NULLs, which is precisely the rule. A BOOLEAN NOT NULL column could
-- not express it: every `false` would collide with every other `false`.
CREATE UNIQUE INDEX IF NOT EXISTS ux_org_units_single_root ON org_units (is_root);

-- A name is unique among live siblings.
--
-- Two DuckDB details are load-bearing. coalesce folds the root's NULL parent to
-- a sentinel, because a plain UNIQUE (parent_id, name) constrains nothing when
-- parent_id is NULL. And retired units are excluded by mangling their key
-- rather than by a WHERE clause, because partial indexes are not implemented —
-- without this, closing a market would reserve its name forever. The extra
-- parentheses around CASE are required; without them it is a parser error.
CREATE UNIQUE INDEX IF NOT EXISTS ux_org_units_sibling_name ON org_units (
    coalesce(parent_id, '#ROOT'),
    (CASE WHEN retired_at IS NULL THEN name ELSE name || '#' || id END)
);

-- =============================================================================
-- org_placements — the temporal record, and the source of truth for structure
--
-- org_units.parent_id, .path and .depth are a cache of this table. When they
-- disagree, this table is right.
--
-- Corrections are append-with-tombstone, not edits. A row's validity is never
-- rewritten in place: correcting stamps superseded_at on the wrong row and
-- inserts a replacement, so the record keeps both what was believed and what it
-- was corrected to. That is one time axis plus a tombstone, not bitemporality —
-- which would be a threefold complexity multiplier for a question nobody has
-- asked.
--
-- Every temporal read is therefore the same predicate, with no branch anyone
-- can forget:
--
--   WHERE superseded_at IS NULL
--     AND effective_from <= :d AND (effective_to IS NULL OR effective_to > :d)
-- =============================================================================

CREATE TABLE IF NOT EXISTS org_placements (
    id                VARCHAR     NOT NULL,

    -- Polymorphic across org_units and clinics, so it can carry no foreign key
    -- in either direction. That is the real cost of putting both kinds of move
    -- in one table, and it is paid down by the orphan checks in
    -- v_org_integrity rather than pretended away.
    subject_kind      VARCHAR     NOT NULL,
    subject_id        VARCHAR     NOT NULL,

    -- The org_unit this subject sat under for this interval. NULL only for the
    -- root's own placement, which exists so the root is not a special case
    -- everywhere else.
    parent_id         VARCHAR,

    -- DATE, not TIMESTAMP: a clinic moves to a new market on a day, and
    -- pretending otherwise invents a timezone question with no correct answer.
    -- Half-open interval [from, to), so consecutive placements share a boundary
    -- without overlapping on it.
    effective_from    DATE        NOT NULL,
    effective_to      DATE,

    -- When we recorded the assertion, as opposed to when it took effect. The
    -- two differ whenever somebody enters a move after the fact, which is the
    -- normal case.
    recorded_at       TIMESTAMPTZ NOT NULL,
    recorded_by       VARCHAR,

    -- NULL means this assertion still stands. Set when a correction replaces
    -- it; superseded_by names the replacement and note says why, because a
    -- correction nobody can explain later is barely better than an overwrite.
    superseded_at     TIMESTAMPTZ,
    superseded_by     VARCHAR,
    note              VARCHAR,

    PRIMARY KEY (id),

    CHECK (subject_kind IN ('org_unit', 'clinic')),
    CHECK (effective_to IS NULL OR effective_to > effective_from),

    -- A tombstone is all-or-nothing. A superseded_at with no replacement is a
    -- placement that was withdrawn without one, which is a different act and
    -- needs its own note; a superseded_by with no timestamp is a bug.
    CHECK ((superseded_at IS NULL) = (superseded_by IS NULL) OR superseded_at IS NOT NULL),
    CHECK (superseded_by IS NULL OR superseded_at IS NOT NULL),
    CHECK (superseded_at IS NULL OR note IS NOT NULL)
);

-- =============================================================================
-- v_org_integrity — the compensating control
--
-- Everything the database cannot enforce lands here: the cross-table rules a
-- CHECK cannot reach, the referential rules given up by not carrying inbound
-- foreign keys, and the agreement between the cache and its source.
--
-- Run it in the verify below and on a schedule. Empty is healthy.
-- =============================================================================

CREATE OR REPLACE VIEW v_org_integrity AS
WITH current_placement AS (
    SELECT subject_id, parent_id
    FROM org_placements
    WHERE subject_kind = 'org_unit'
      AND superseded_at IS NULL
      AND effective_to IS NULL
)
SELECT
    u.id,
    u.name,
    t.code IS NULL                                          AS unknown_type,
    t.retired_at IS NOT NULL AND u.retired_at IS NULL       AS live_unit_on_retired_type,
    t.code IS NOT NULL AND u.depth <> t.depth               AS depth_disagrees_with_type,

    -- The reference the schema gave up by not carrying a self-FK.
    u.parent_id IS NOT NULL AND p.id IS NULL                AS orphan_parent,

    -- The rule a CHECK cannot express: a parent is exactly one level up.
    p.id IS NOT NULL AND u.depth <> p.depth + 1             AS parent_wrong_depth,

    -- The cache agreeing with its source, in both directions.
    u.path IS DISTINCT FROM
        coalesce(p.path, '/') || u.id || '/'                AS path_disagrees_with_parent,
    c.subject_id IS NULL AND u.retired_at IS NULL           AS missing_placement,
    c.subject_id IS NOT NULL
        AND c.parent_id IS DISTINCT FROM u.parent_id        AS parent_disagrees_with_placement
FROM org_units u
LEFT JOIN org_unit_types t   ON u.unit_type = t.code
LEFT JOIN org_units p        ON u.parent_id = p.id
LEFT JOIN current_placement c ON c.subject_id = u.id
WHERE t.code IS NULL
   OR (t.retired_at IS NOT NULL AND u.retired_at IS NULL)
   OR u.depth <> t.depth
   OR (u.parent_id IS NOT NULL AND p.id IS NULL)
   OR (p.id IS NOT NULL AND u.depth <> p.depth + 1)
   OR u.path IS DISTINCT FROM coalesce(p.path, '/') || u.id || '/'
   OR (c.subject_id IS NULL AND u.retired_at IS NULL)
   OR (c.subject_id IS NOT NULL AND c.parent_id IS DISTINCT FROM u.parent_id);

-- No secondary indexes beyond the two unique ones above and what the PRIMARY
-- KEY and FOREIGN KEY create implicitly. DuckDB maintains min/max zone maps per
-- row group automatically, which is what accelerates the prefix scans on path
-- that this table exists to serve. Note that any index blocks ALTER on the
-- whole table, not just its columns — but unlike a foreign key, an index can be
-- dropped, so the two above are recoverable.

-- migrate:verify

-- The seed landed and converged.
SELECT count(*) = 3 FROM org_unit_types;

SELECT count(*) = 3 FROM org_unit_types
WHERE code IN ('organization', 'area', 'market');

-- Exactly one type is the root, and it is the only one at depth 0. If a future
-- seed widened this, every "find the root" query in the system would silently
-- start returning two rows.
SELECT count(*) = 1 FROM org_unit_types WHERE is_root;
SELECT count(*) = 1 FROM org_unit_types WHERE depth = 0;

-- Depths are contiguous from zero, so a path's length is its depth.
SELECT count(*) = 3 FROM org_unit_types WHERE depth IN (0, 1, 2);

-- Clinics hang off exactly one level. This is the assumption the backfill in
-- the next migration and every rollup query rests on.
SELECT count(*) = 1 FROM org_unit_types WHERE can_contain_clinics;

-- The foreign key survived. duckdb_constraints() has known gaps in how it
-- reports foreign keys, so treat a failure here as "go look" rather than
-- "definitely broken".
SELECT count(*) >= 1 FROM duckdb_constraints()
WHERE table_name = 'org_units' AND constraint_type LIKE '%FOREIGN%';

-- The CHECK constraints survived. Ten are declared on org_units; asserting the
-- count is what catches a future rebuild that silently drops one.
SELECT count(*) >= 10 FROM duckdb_constraints()
WHERE table_name = 'org_units' AND constraint_type = 'CHECK';

SELECT count(*) >= 5 FROM duckdb_constraints()
WHERE table_name = 'org_placements' AND constraint_type = 'CHECK';

-- Both unique indexes exist. These are the only add-and-droppable constraints
-- DuckDB offers, and two rules depend on them.
SELECT count(*) = 2 FROM duckdb_indexes()
WHERE table_name = 'org_units' AND index_name IN ('ux_org_units_single_root', 'ux_org_units_sibling_name');

-- The tree is empty at this point, so the view must be too. It becomes load
-- bearing in the next migration, which populates it.
SELECT count(*) = 0 FROM v_org_integrity;

-- migrate:down

DROP VIEW IF EXISTS v_org_integrity;
DROP INDEX IF EXISTS ux_org_units_sibling_name;
DROP INDEX IF EXISTS ux_org_units_single_root;
-- Order matters: org_units holds the foreign key, so it goes before the table
-- it references. org_placements references nothing and can go at any point.
DROP TABLE IF EXISTS org_placements;
DROP TABLE IF EXISTS org_units;
DROP TABLE IF EXISTS org_unit_types;
