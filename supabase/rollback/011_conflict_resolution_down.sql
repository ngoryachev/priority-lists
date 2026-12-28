-- Rolls back supabase/volumes/db/init/011_conflict_resolution.sql.
--
-- Kept outside volumes/db/init on purpose: apply_migrations.sh runs every
-- file there, and must never pick this one up. Run it by hand, in one
-- transaction, on the VPS from the supabase/ directory:
--
--   docker compose exec -T db psql -U postgres -d postgres -v ON_ERROR_STOP=1 \
--     --single-transaction < rollback/011_conflict_resolution_down.sql
--   docker compose exec -T db psql -U postgres -d postgres \
--     -c "NOTIFY pgrst, 'reload schema';"
--
-- What it does:
--   * drops the two triggers and the two functions 011 added, so the server
--     goes back to "the write that arrives last wins" and to refusing moves
--     into deleted parents and moves that close a cycle;
--   * deletes the ledger row, so the next deploy applies 011 again.
--
-- What it keeps:
--   * every row of `nodes`, untouched (verify_011.sh checks this);
--   * `node_tombstones`, its rows, policy and grants. It is deletion history:
--     once 011 is re-applied it has to keep stopping old queued writes from
--     resurrecting what was deleted before the rollback (deletions made while
--     rolled back are not recorded: the trigger is gone meanwhile).
--     New clients read it on every refresh; dropping it would only make them
--     fall back to "no tombstones". Without the triggers nothing writes it and
--     nothing on the server reads it, so it is harmless. 011's self-heal step
--     drops the tombstone of any id re-created while it was rolled back.
--
-- Dropping the table as well is a manual, optional step, once nothing is
-- going to re-apply 011:
--
--   DROP TABLE IF EXISTS node_tombstones;
--
-- Safe to run twice: every statement is IF EXISTS or guarded.

DROP TRIGGER IF EXISTS nodes_conflict_resolve_trigger ON nodes;
DROP TRIGGER IF EXISTS nodes_record_tombstone_trigger ON nodes;
DROP FUNCTION IF EXISTS nodes_resolve_conflicts();
DROP FUNCTION IF EXISTS nodes_record_tombstone();

DO $$
BEGIN
  IF to_regclass('deploy.applied_migrations') IS NOT NULL THEN
    DELETE FROM deploy.applied_migrations
    WHERE name = '011_conflict_resolution.sql';
  END IF;
END $$;
