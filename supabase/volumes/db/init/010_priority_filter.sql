-- The header's priority filter (buttons 1-4), so it follows the user across
-- devices next to the position that 007 already keeps in the same row.
--
-- The value is the lowest priority still shown: 1 is critical only, 4 is
-- everything. NULL means the user has never chosen one, which is why there is
-- no DEFAULT and no backfill: every existing row is "never chosen", and 4
-- would read as a choice and win over the copy a device keeps for itself.
--
-- Nothing else is touched. A build that does not know the column omits it from
-- its upsert payload, which PostgREST turns into an ON CONFLICT update that
-- assigns no `priority_filter` — so an old client moving around the tree
-- cannot clear a filter chosen elsewhere.
--
-- Applied by supabase/scripts/apply_migrations.sh, which the Deploy workflow
-- runs; safe to re-run. Verified by supabase/scripts/verify_010.sh.

ALTER TABLE user_view_state ADD COLUMN IF NOT EXISTS priority_filter SMALLINT;

-- ADD CONSTRAINT has no IF NOT EXISTS, so the guard is explicit, as in 008.
-- NULL passes a CHECK, so "never chosen" needs no clause of its own.
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'user_view_state_priority_filter_check'
      AND conrelid = 'user_view_state'::regclass
  ) THEN
    ALTER TABLE user_view_state
      ADD CONSTRAINT user_view_state_priority_filter_check
      CHECK (priority_filter BETWEEN 1 AND 4);
  END IF;
END $$;
