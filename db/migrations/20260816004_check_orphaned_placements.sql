-- =============================================================================
-- v_placement_integrity -- the check neither subject-side view can perform
--
-- org_placements carries no foreign key to org_units and none to clinics, for
-- the reasons stated at length in 20260816001: subject_id is polymorphic across
-- both kinds and could never carry one, and an inbound key would freeze the
-- referenced table against every future rebuild. This schema's answer to a
-- given-up foreign key is always an integrity view, and both directions of this
-- one were written that way -- v_org_integrity checks that a unit has a
-- placement, v_clinic_integrity checks that a clinic's cached org_unit_id
-- agrees with its open placement.
--
-- Neither can see the reverse. Both start FROM the subject table, so a
-- placement whose subject has been deleted is missing from the very query that
-- would look for it: there is no row to join from. A hard delete therefore
-- stranded its placement history silently, and nothing in the system could
-- report it. Since ids are UUIDs there is not even an eventual collision to
-- give the game away -- the rows would simply accumulate for the life of the
-- database.
--
-- So this view drives FROM org_placements instead, which is the only direction
-- that can answer the question. It also picks up two invariants that live on
-- the placement rows themselves rather than on either subject, and that a CHECK
-- cannot express because both are statements about a set of rows:
--
--   * at most one open assertion per subject. The temporal predicate used
--     everywhere -- effective_from <= d AND (effective_to IS NULL OR
--     effective_to > d) -- silently returns two rows if a second one is ever
--     opened, and every caller takes .first, so the failure would be a
--     plausible wrong answer rather than an error.
--   * no overlapping live intervals for one subject. Half-open intervals mean
--     a subject sits in exactly one parent on any given day; two intervals
--     covering the same day makes "where was this in March" ambiguous.
--
-- Superseded rows are excluded from both. That is the whole point of
-- append-with-tombstone: a corrected assertion stays on disk and is expected to
-- overlap the row that replaced it.
-- =============================================================================

-- migrate:up

CREATE OR REPLACE VIEW v_placement_integrity AS
WITH live AS (
    SELECT id, subject_kind, subject_id, parent_id, effective_from, effective_to
    FROM org_placements
    WHERE superseded_at IS NULL
),
open_counts AS (
    SELECT subject_id, count(*) AS open_rows
    FROM live
    WHERE effective_to IS NULL
    GROUP BY subject_id
),
interval_overlap AS (   -- not `overlaps`: OVERLAPS is a reserved word in DuckDB
    -- a < b on id so each offending pair is reported once rather than twice.
    SELECT DISTINCT a.id
    FROM live a
    JOIN live b
      ON a.subject_id = b.subject_id
     AND a.id < b.id
     AND a.effective_from < coalesce(b.effective_to, DATE '9999-12-31')
     AND b.effective_from < coalesce(a.effective_to, DATE '9999-12-31')
)
SELECT
    p.id,
    p.subject_kind,
    p.subject_id,

    -- The reference given up by carrying no foreign key, in the direction only
    -- this view can look.
    p.subject_kind = 'org_unit' AND u.id IS NULL      AS orphan_org_unit_subject,
    p.subject_kind = 'clinic'   AND c.id IS NULL      AS orphan_clinic_subject,

    -- The parent is a unit whichever kind the subject is -- except for the
    -- root organization, whose placement genuinely has no parent. Without that
    -- exemption this view reports the root as broken on every database, which
    -- is how it read on its first run.
    p.parent_id IS NOT NULL AND pu.id IS NULL         AS orphan_parent,

    coalesce(o.open_rows, 0) > 1                      AS multiple_open_placements,
    v.id IS NOT NULL                                  AS overlapping_intervals
FROM live p
LEFT JOIN org_units   u  ON p.subject_kind = 'org_unit' AND p.subject_id = u.id
LEFT JOIN clinics     c  ON p.subject_kind = 'clinic'   AND p.subject_id = c.id
LEFT JOIN org_units   pu ON p.parent_id = pu.id
LEFT JOIN open_counts o  ON o.subject_id = p.subject_id
LEFT JOIN interval_overlap v ON v.id = p.id
WHERE (p.subject_kind = 'org_unit' AND u.id IS NULL)
   OR (p.subject_kind = 'clinic'   AND c.id IS NULL)
   OR (p.parent_id IS NOT NULL AND pu.id IS NULL)
   OR coalesce(o.open_rows, 0) > 1
   OR v.id IS NOT NULL;

-- migrate:verify

-- The view exists and is queryable. A view that does not compile is not
-- reported by duckdb_views(), so selecting from it is the assertion.
SELECT count(*) = 1 FROM duckdb_views() WHERE view_name = 'v_placement_integrity';

-- And it is clean right now. If this fails on an existing database, the
-- placements it names were stranded by a delete that predates this view --
-- which is exactly what it exists to surface.
SELECT count(*) = 0 FROM v_placement_integrity;

-- migrate:down

DROP VIEW IF EXISTS v_placement_integrity;
