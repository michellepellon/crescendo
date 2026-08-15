-- migrate:guard

-- Runs only while the old text is still there. Idempotent on its own too, but
-- the guard means a database that never carried the typo records this as
-- skipped rather than pretending to have corrected something.
SELECT count(*) > 0
FROM clinic_statuses
WHERE code = 'temporarily_closed'
  AND description LIKE '%' || chr(8212) || '%';

-- migrate:up

-- =============================================================================
-- The seeded description for temporarily_closed contains an em-dash (U+2014).
--
-- WHY THIS IS A NEW MIGRATION AND NOT AN EDIT
--
-- 20260815001 has already been applied everywhere. The migrator checksums the
-- `up` section of every applied file and treats a change as a hard stop, on the
-- grounds that a migration whose body no longer matches what ran means two
-- environments have silently diverged. Correcting the typo in place would trip
-- that check on every database that already has it, so the correction arrives
-- the way every other change does.
--
-- WHY IT IS WORTH A MIGRATION AT ALL
--
-- Status descriptions are reference data the web app renders verbatim, on the
-- clinic detail screen and in the status picker. The house rule against
-- em-dashes is a rule about what reaches a person, and sanitising it in the
-- view would mean the client rewriting server data to hide a defect in it --
-- one source of truth, corrected at the source.
--
-- chr(8212) rather than the literal character, so this file stays ASCII and
-- cannot itself be the thing a future sweep flags.
-- =============================================================================

UPDATE clinic_statuses
SET description = 'Not serving clients but expected to reopen: weather, staffing or facilities.'
WHERE code = 'temporarily_closed';

-- migrate:verify

-- The correction landed.
SELECT count(*) = 0 FROM clinic_statuses WHERE description LIKE '%' || chr(8212) || '%';

-- No en-dash either, which the same rule covers.
SELECT count(*) = 0 FROM clinic_statuses WHERE description LIKE '%' || chr(8211) || '%';

-- The row is still describable. An UPDATE that emptied the column would satisfy
-- the assertions above and be worse than the typo.
SELECT length(trim(description)) > 20 FROM clinic_statuses WHERE code = 'temporarily_closed';

-- Every status still has its description; this touched one row, not the table.
SELECT count(*) = 4 FROM clinic_statuses WHERE description IS NOT NULL;

-- migrate:down

-- Forward only. Restoring a typo is not a rollback anybody wants, and the
-- guard above means re-running this against a corrected database is a no-op.
