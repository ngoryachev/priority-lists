#!/usr/bin/env bash
# Runs 011_conflict_resolution.sql (and its rollback) for real against a
# throwaway Postgres container and asserts what they do.
#
# Pushing to main applies pending migrations to production data, so this one
# has to be right the first time. The container is created here, never
# published to a port, and removed on exit — nothing outside Docker is touched.
#
#   supabase/scripts/verify_011.sh
#
# On a seeded copy of two users' trees (001-010 applied first) it applies 011,
# rolls it back and applies it again, and checks:
#   * the migration itself changes no `nodes` row; the table, its RLS policy
#     and grants, the triggers (and their firing order) and the functions'
#     SECURITY INVOKER / DEFINER and search_path are as documented
#   * last write wins, in both arrival orders, for PostgREST-shaped upserts and
#     plain UPDATEs; an equal timestamp applies; a future `updated_at` is
#     clamped and cannot win forever, even one written before 011
#   * deleting a node records tombstones for its whole cascaded subtree
#   * an old-client-shaped upsert (every 002-009 column, nothing new) of a
#     deleted node, of a deleted grandchild and of a whole deleted batch
#     resurrects nothing and raises nothing
#   * a move into a deleted node climbs two tombstoned levels to the nearest
#     live ancestor; with no live ancestor it lands at the top level; a new
#     node inserted under a deleted parent is rescued the same way; a
#     tombstone on the node's own id wins over a rescue
#   * a move that would close a cycle raises nothing: the node keeps its
#     parent while the rest of the write applies (upsert and plain UPDATE,
#     and a rescue whose target lies under the node)
#   * a parent with no tombstone (unknown, or another user's) still raises
#     "does not exist": nodes_guard_parent() is not weakened
#   * as `authenticated`: own tombstones only, no INSERT/UPDATE/DELETE on
#     node_tombstones, and the delete trigger and the rescue still work
#   * deleting an auth.users row still succeeds
#   * a second run of the file changes nothing
#   * the rollback keeps every `nodes` row as it was, removes the triggers,
#     functions and ledger row, keeps node_tombstones, and is safe to repeat
#   * re-applying after the rollback changes no row, drops the tombstone of an
#     id re-created meanwhile, and enforces the rules again
#
# It stubs `auth.users`, `auth.uid()` (from `request.jwt.claim.sub`, as
# PostgREST sets it), the `anon` / `authenticated` roles with Supabase's
# default privileges, and the deploy ledger, rather than running the whole
# Supabase stack.
set -euo pipefail

cd "$(dirname "$0")/.."

readonly image="postgres:16"
readonly container="priority-lists-verify-011-$$"
readonly migration="volumes/db/init/011_conflict_resolution.sql"
readonly rollback="rollback/011_conflict_resolution_down.sql"

cleanup() { docker rm -f "$container" >/dev/null 2>&1 || true; }
trap cleanup EXIT

echo "==> starting $container ($image)"
docker run --rm -d --name "$container" \
  -e POSTGRES_PASSWORD=verify-011 "$image" >/dev/null

# Over TCP: while it initialises, the image runs a temporary server that listens
# on the socket only and is shut down again before the real one starts.
for _ in $(seq 1 60); do
  if docker exec "$container" pg_isready -h 127.0.0.1 -U postgres -q; then break; fi
  sleep 1
done
docker exec "$container" pg_isready -h 127.0.0.1 -U postgres -q

psql() {
  docker exec -i "$container" \
    psql -U postgres -d postgres -v ON_ERROR_STOP=1 -q -o /dev/null "$@"
}

run_file() {
  echo "==> applying $1"
  psql --single-transaction <"$1"
}

# What apply_migrations.sh does: the file and its ledger row in one transaction.
apply_011() {
  echo "==> applying $migration with its ledger row"
  { cat "$migration"; echo
    echo "INSERT INTO deploy.applied_migrations (name) VALUES ('011_conflict_resolution.sql');"
  } | psql --single-transaction
}

echo "==> stubbing the Supabase bits the migrations lean on"
psql <<'SQL'
SET client_min_messages TO warning;
CREATE SCHEMA IF NOT EXISTS auth;
CREATE TABLE auth.users (id UUID PRIMARY KEY);
-- What PostgREST's auth.uid() reads: the JWT's sub claim.
CREATE FUNCTION auth.uid() RETURNS UUID AS $$
  SELECT nullif(current_setting('request.jwt.claim.sub', true), '')::UUID
$$ LANGUAGE sql STABLE;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
    CREATE ROLE anon NOLOGIN;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
    CREATE ROLE authenticated NOLOGIN;
  END IF;
END $$;
GRANT USAGE ON SCHEMA auth TO anon, authenticated;
-- Supabase grants everything on new public tables to the API roles; RLS is
-- what actually keeps users apart. 011 has to take that back itself.
ALTER DEFAULT PRIVILEGES IN SCHEMA public
  GRANT ALL ON TABLES TO anon, authenticated;

CREATE SCHEMA IF NOT EXISTS deploy;
CREATE TABLE deploy.applied_migrations (
  name TEXT PRIMARY KEY,
  applied_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
SQL

for file in \
  volumes/db/init/001_initial_schema.sql \
  volumes/db/init/002_nodes.sql \
  volumes/db/init/003_node_position.sql \
  volumes/db/init/004_activity_log.sql \
  volumes/db/init/005_current_role.sql \
  volumes/db/init/006_roles_as_nodes.sql \
  volumes/db/init/007_view_state.sql \
  volumes/db/init/008_node_mark.sql \
  volumes/db/init/009_node_unfocused.sql \
  volumes/db/init/010_priority_filter.sql; do
  run_file "$file"
done

echo "==> seeding two users' trees and the test helpers"
psql <<'SQL'
SET client_min_messages TO warning;

INSERT INTO auth.users (id) VALUES
  ('11111111-1111-1111-1111-111111111111'),
  ('22222222-2222-2222-2222-222222222222');

-- User 1:            User 2:
--   R                  X
--   ├─ A ─ B ─ C       ├─ Y
--   ├─ D ─ E ─ F       └─ Z
--   ├─ G
--   ├─ H ─ K1 ─ K2
--   ├─ M
--   └─ N
--   S ─ Q
INSERT INTO nodes (id, user_id, parent_id, title, priority, position, created_at, updated_at)
VALUES
  ('a0000000-0000-0000-0000-000000000001', '11111111-1111-1111-1111-111111111111', NULL, 'R', 1, 0, '2026-01-01', '2026-01-01'),
  ('a0000000-0000-0000-0000-000000000002', '11111111-1111-1111-1111-111111111111', 'a0000000-0000-0000-0000-000000000001', 'A', 3, 0, '2026-01-01', '2026-01-01'),
  ('a0000000-0000-0000-0000-000000000003', '11111111-1111-1111-1111-111111111111', 'a0000000-0000-0000-0000-000000000002', 'B', 3, 0, '2026-01-01', '2026-01-01'),
  ('a0000000-0000-0000-0000-000000000004', '11111111-1111-1111-1111-111111111111', 'a0000000-0000-0000-0000-000000000003', 'C', 3, 0, '2026-01-01', '2026-01-01'),
  ('a0000000-0000-0000-0000-000000000005', '11111111-1111-1111-1111-111111111111', 'a0000000-0000-0000-0000-000000000001', 'D', 3, 1, '2026-01-01', '2026-01-01'),
  ('a0000000-0000-0000-0000-000000000006', '11111111-1111-1111-1111-111111111111', 'a0000000-0000-0000-0000-000000000005', 'E', 3, 0, '2026-01-01', '2026-01-01'),
  ('a0000000-0000-0000-0000-000000000007', '11111111-1111-1111-1111-111111111111', 'a0000000-0000-0000-0000-000000000006', 'F', 3, 0, '2026-01-01', '2026-01-01'),
  ('a0000000-0000-0000-0000-000000000008', '11111111-1111-1111-1111-111111111111', 'a0000000-0000-0000-0000-000000000001', 'G', 3, 2, '2026-01-01', '2026-01-01'),
  ('a0000000-0000-0000-0000-000000000009', '11111111-1111-1111-1111-111111111111', 'a0000000-0000-0000-0000-000000000001', 'H', 3, 3, '2026-01-01', '2026-01-01'),
  ('a0000000-0000-0000-0000-00000000000a', '11111111-1111-1111-1111-111111111111', 'a0000000-0000-0000-0000-000000000009', 'K1', 3, 0, '2026-01-01', '2026-01-01'),
  ('a0000000-0000-0000-0000-00000000000b', '11111111-1111-1111-1111-111111111111', 'a0000000-0000-0000-0000-00000000000a', 'K2', 3, 0, '2026-01-01', '2026-01-01'),
  ('a0000000-0000-0000-0000-00000000000c', '11111111-1111-1111-1111-111111111111', 'a0000000-0000-0000-0000-000000000001', 'M', 3, 4, '2026-01-01', '2026-01-01'),
  ('a0000000-0000-0000-0000-00000000000f', '11111111-1111-1111-1111-111111111111', 'a0000000-0000-0000-0000-000000000001', 'N', 3, 5, '2026-01-01', '2026-01-01'),
  ('a0000000-0000-0000-0000-00000000000d', '11111111-1111-1111-1111-111111111111', NULL, 'S', 2, 1, '2026-01-01', '2026-01-01'),
  ('a0000000-0000-0000-0000-00000000000e', '11111111-1111-1111-1111-111111111111', 'a0000000-0000-0000-0000-00000000000d', 'Q', 3, 0, '2026-01-01', '2026-01-01'),
  ('b0000000-0000-0000-0000-000000000001', '22222222-2222-2222-2222-222222222222', NULL, 'X', 1, 0, '2026-01-01', '2026-01-01'),
  ('b0000000-0000-0000-0000-000000000002', '22222222-2222-2222-2222-222222222222', 'b0000000-0000-0000-0000-000000000001', 'Y', 3, 0, '2026-01-01', '2026-01-01'),
  ('b0000000-0000-0000-0000-000000000003', '22222222-2222-2222-2222-222222222222', 'b0000000-0000-0000-0000-000000000001', 'Z', 3, 1, '2026-01-01', '2026-01-01');

-- The data as it was before 011, to compare against.
CREATE TABLE verify_seed AS SELECT * FROM nodes;

-- One `nodes` row the way the app (old or new) sends it: every column of
-- 002-009, nothing else (011 adds none).
CREATE FUNCTION verify_row(
  p_id UUID, p_parent UUID, p_title TEXT, p_updated TIMESTAMPTZ,
  p_user UUID DEFAULT '11111111-1111-1111-1111-111111111111'
) RETURNS JSONB AS $$
  SELECT jsonb_build_object(
    'id', p_id, 'user_id', p_user, 'parent_id', p_parent, 'title', p_title,
    'description', 'kept', 'priority', 3, 'position', 0, 'color_value', NULL,
    'mark', NULL, 'unfocused', false, 'created_at', '2026-01-01T00:00:00Z',
    'updated_at', p_updated)
$$ LANGUAGE sql;

-- What PostgREST runs for `upsert` (resolution=merge-duplicates): one
-- multi-row INSERT ... ON CONFLICT that assigns every column in the payload.
CREATE FUNCTION verify_upsert(p_rows JSONB) RETURNS VOID AS $$
  INSERT INTO nodes (id, user_id, parent_id, title, description, priority,
                     position, color_value, mark, unfocused, created_at, updated_at)
  SELECT id, user_id, parent_id, title, description, priority,
         position, color_value, mark, unfocused, created_at, updated_at
  FROM jsonb_populate_recordset(NULL::nodes, p_rows)
  ON CONFLICT (id) DO UPDATE SET
    user_id = EXCLUDED.user_id,
    parent_id = EXCLUDED.parent_id,
    title = EXCLUDED.title,
    description = EXCLUDED.description,
    priority = EXCLUDED.priority,
    position = EXCLUDED.position,
    color_value = EXCLUDED.color_value,
    mark = EXCLUDED.mark,
    unfocused = EXCLUDED.unfocused,
    created_at = EXCLUDED.created_at,
    updated_at = EXCLUDED.updated_at
$$ LANGUAGE sql;

CREATE FUNCTION verify_expect(p_id UUID, p_parent UUID, p_title TEXT, what TEXT)
RETURNS VOID AS $$
DECLARE
  n nodes;
BEGIN
  SELECT * INTO n FROM nodes WHERE id = p_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION '%: node % is missing', what, p_id;
  END IF;
  IF n.parent_id IS DISTINCT FROM p_parent THEN
    RAISE EXCEPTION '%: node % has parent %, expected %', what, p_id, n.parent_id, p_parent;
  END IF;
  IF p_title IS NOT NULL AND n.title IS DISTINCT FROM p_title THEN
    RAISE EXCEPTION '%: node % has title %, expected %', what, p_id, n.title, p_title;
  END IF;
END $$ LANGUAGE plpgsql;

CREATE FUNCTION verify_expect_gone(p_id UUID, what TEXT) RETURNS VOID AS $$
BEGIN
  IF EXISTS (SELECT 1 FROM nodes WHERE id = p_id) THEN
    RAISE EXCEPTION '%: node % is back', what, p_id;
  END IF;
END $$ LANGUAGE plpgsql;

-- Runs p_sql and insists it fails with a message containing p_message.
CREATE FUNCTION verify_expect_error(p_sql TEXT, p_message TEXT, what TEXT)
RETURNS VOID AS $$
BEGIN
  BEGIN
    EXECUTE p_sql;
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM NOT LIKE '%' || p_message || '%' THEN
      RAISE EXCEPTION '%: failed with "%" instead of "%"', what, SQLERRM, p_message;
    END IF;
    RETURN;
  END;
  RAISE EXCEPTION '%: did not fail', what;
END $$ LANGUAGE plpgsql;
SQL

apply_011

echo "==> checking what the migration did"
psql <<'SQL'
SET client_min_messages TO warning;
DO $$
DECLARE
  drifted BIGINT;
  conf TEXT[];
BEGIN
  -- Both directions of the symmetric difference, each parenthesised: EXCEPT
  -- and UNION share a precedence. See the same note in verify_006.sh.
  SELECT count(*) INTO drifted FROM (
    (SELECT * FROM nodes EXCEPT SELECT * FROM verify_seed)
    UNION ALL
    (SELECT * FROM verify_seed EXCEPT SELECT * FROM nodes)
  ) diff;
  IF drifted <> 0 THEN
    RAISE EXCEPTION 'the migration changed % nodes row(s)', drifted;
  END IF;

  IF to_regclass('public.node_tombstones') IS NULL THEN
    RAISE EXCEPTION 'node_tombstones was not created';
  END IF;
  IF EXISTS (SELECT 1 FROM node_tombstones) THEN
    RAISE EXCEPTION 'node_tombstones is not empty after the migration';
  END IF;
  IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = 'node_tombstones'::regclass) THEN
    RAISE EXCEPTION 'RLS is off on node_tombstones';
  END IF;
  IF (SELECT count(*) FROM pg_policy WHERE polrelid = 'node_tombstones'::regclass) <> 1
     OR (SELECT polcmd FROM pg_policy WHERE polrelid = 'node_tombstones'::regclass) <> 'r' THEN
    RAISE EXCEPTION 'node_tombstones should have exactly one SELECT policy';
  END IF;
  IF EXISTS (
    SELECT 1 FROM information_schema.columns
    WHERE table_schema = 'public' AND table_name = 'node_tombstones'
      AND is_nullable = 'NO' AND column_default IS NULL
      AND column_name NOT IN ('node_id', 'user_id')
  ) THEN
    RAISE EXCEPTION 'node_tombstones has an unexpected NOT NULL column without default';
  END IF;
  IF EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'node_tombstones'::regclass AND contype = 'f'
  ) THEN
    RAISE EXCEPTION 'node_tombstones must not have a foreign key';
  END IF;

  -- Grants: read for authenticated, nothing else for anybody.
  IF NOT has_table_privilege('authenticated', 'node_tombstones', 'SELECT') THEN
    RAISE EXCEPTION 'authenticated cannot read node_tombstones';
  END IF;
  IF has_table_privilege('authenticated', 'node_tombstones', 'INSERT')
     OR has_table_privilege('authenticated', 'node_tombstones', 'UPDATE')
     OR has_table_privilege('authenticated', 'node_tombstones', 'DELETE')
     OR has_table_privilege('authenticated', 'node_tombstones', 'TRUNCATE')
     OR has_table_privilege('anon', 'node_tombstones', 'SELECT')
     OR has_table_privilege('anon', 'node_tombstones', 'INSERT') THEN
    RAISE EXCEPTION 'node_tombstones grants more than SELECT to the API roles';
  END IF;

  -- `nodes` itself: no new column.
  IF (SELECT count(*) FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'nodes') <> 12 THEN
    RAISE EXCEPTION 'nodes gained or lost a column';
  END IF;

  -- Triggers, and their order: same-event BEFORE triggers fire by name.
  IF NOT EXISTS (SELECT 1 FROM pg_trigger
                 WHERE tgrelid = 'nodes'::regclass AND tgname = 'nodes_conflict_resolve_trigger')
     OR NOT EXISTS (SELECT 1 FROM pg_trigger
                    WHERE tgrelid = 'nodes'::regclass AND tgname = 'nodes_record_tombstone_trigger')
     OR NOT EXISTS (SELECT 1 FROM pg_trigger
                    WHERE tgrelid = 'nodes'::regclass AND tgname = 'nodes_guard_parent_trigger') THEN
    RAISE EXCEPTION 'a trigger on nodes is missing';
  END IF;
  IF NOT ('nodes_conflict_resolve_trigger' COLLATE "C" < 'nodes_guard_parent_trigger' COLLATE "C") THEN
    RAISE EXCEPTION 'the conflict trigger would fire after the guard';
  END IF;

  -- INVOKER for the resolver, DEFINER only for the tombstone writer, and a
  -- pinned search_path on both.
  IF (SELECT prosecdef FROM pg_proc WHERE proname = 'nodes_resolve_conflicts') THEN
    RAISE EXCEPTION 'nodes_resolve_conflicts must be SECURITY INVOKER';
  END IF;
  IF NOT (SELECT prosecdef FROM pg_proc WHERE proname = 'nodes_record_tombstone') THEN
    RAISE EXCEPTION 'nodes_record_tombstone must be SECURITY DEFINER';
  END IF;
  FOR conf IN SELECT proconfig FROM pg_proc
              WHERE proname IN ('nodes_resolve_conflicts', 'nodes_record_tombstone') LOOP
    IF conf IS NULL OR NOT ('search_path=public, pg_temp' = ANY (conf)) THEN
      RAISE EXCEPTION 'a 011 function has no pinned search_path: %', conf;
    END IF;
  END LOOP;

  IF NOT EXISTS (SELECT 1 FROM deploy.applied_migrations
                 WHERE name = '011_conflict_resolution.sql') THEN
    RAISE EXCEPTION 'the ledger row is missing';
  END IF;
END $$;
SQL

echo "==> rule 1: last write wins"
psql <<'SQL'
SET client_min_messages TO warning;

-- G: the newer write arrives first, the older one after it.
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-000000000008', 'a0000000-0000-0000-0000-000000000001', 'G newer', '2026-02-01')));
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-000000000008', 'a0000000-0000-0000-0000-000000000001', 'G older', '2026-01-15')));
SELECT verify_expect('a0000000-0000-0000-0000-000000000008', 'a0000000-0000-0000-0000-000000000001',
  'G newer', 'an older upsert after a newer one');

-- B: the older write arrives first, the newer one after it.
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-000000000003', 'a0000000-0000-0000-0000-000000000002', 'B older', '2026-01-15')));
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-000000000003', 'a0000000-0000-0000-0000-000000000002', 'B newer', '2026-02-01')));
SELECT verify_expect('a0000000-0000-0000-0000-000000000003', 'a0000000-0000-0000-0000-000000000002',
  'B newer', 'a newer upsert after an older one');

-- A stale plain UPDATE is skipped too.
UPDATE nodes SET title = 'G stale update', updated_at = '2026-01-10'
WHERE id = 'a0000000-0000-0000-0000-000000000008';
SELECT verify_expect('a0000000-0000-0000-0000-000000000008', 'a0000000-0000-0000-0000-000000000001',
  'G newer', 'a stale UPDATE');

-- An equal timestamp applies.
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-000000000008', 'a0000000-0000-0000-0000-000000000001', 'G equal', '2026-02-01')));
SELECT verify_expect('a0000000-0000-0000-0000-000000000008', 'a0000000-0000-0000-0000-000000000001',
  'G equal', 'an upsert with an equal timestamp');

-- An UPDATE that does not touch updated_at (maintenance) applies.
UPDATE nodes SET title = 'G maintained' WHERE id = 'a0000000-0000-0000-0000-000000000008';
SELECT verify_expect('a0000000-0000-0000-0000-000000000008', 'a0000000-0000-0000-0000-000000000001',
  'G maintained', 'an UPDATE without updated_at');

-- A timestamp from the future is clamped to now() ...
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-000000000008', 'a0000000-0000-0000-0000-000000000001', 'G future',
  now() + interval '1 day')));
DO $$
BEGIN
  IF (SELECT updated_at FROM nodes WHERE id = 'a0000000-0000-0000-0000-000000000008')
     > clock_timestamp() THEN
    RAISE EXCEPTION 'a future updated_at was not clamped';
  END IF;
END $$;
-- ... so the next honest write (a later transaction) still wins.
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-000000000008', 'a0000000-0000-0000-0000-000000000001', 'G after future', now())));
SELECT verify_expect('a0000000-0000-0000-0000-000000000008', 'a0000000-0000-0000-0000-000000000001',
  'G after future', 'a write after a clamped future one');

-- A row stamped in the future before 011 existed cannot win forever either.
ALTER TABLE nodes DISABLE TRIGGER nodes_conflict_resolve_trigger;
UPDATE nodes SET title = 'G far future', updated_at = now() + interval '1 year'
WHERE id = 'a0000000-0000-0000-0000-000000000008';
ALTER TABLE nodes ENABLE TRIGGER nodes_conflict_resolve_trigger;
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-000000000008', 'a0000000-0000-0000-0000-000000000001', 'G present', now())));
SELECT verify_expect('a0000000-0000-0000-0000-000000000008', 'a0000000-0000-0000-0000-000000000001',
  'G present', 'a write over a row stamped in the future before 011');
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-000000000008', 'a0000000-0000-0000-0000-000000000001', 'G past', '2026-01-02')));
SELECT verify_expect('a0000000-0000-0000-0000-000000000008', 'a0000000-0000-0000-0000-000000000001',
  'G present', 'a stale write after that');

-- Several new rows in one statement, parent first: each sees the one before.
SELECT verify_upsert(jsonb_build_array(
  verify_row('a0000000-0000-0000-0000-000000000010', 'a0000000-0000-0000-0000-000000000001', 'P1', now()),
  verify_row('a0000000-0000-0000-0000-000000000011', 'a0000000-0000-0000-0000-000000000010', 'P2', now())));
SELECT verify_expect('a0000000-0000-0000-0000-000000000011', 'a0000000-0000-0000-0000-000000000010',
  'P2', 'a multi-row batch');
SQL

echo "==> rule 2: tombstones, cascade, no resurrection"
psql <<'SQL'
SET client_min_messages TO warning;

DELETE FROM nodes WHERE id = 'a0000000-0000-0000-0000-000000000005';  -- D, with E and F

DO $$
BEGIN
  IF (SELECT count(*) FROM node_tombstones) <> 3 THEN
    RAISE EXCEPTION 'expected 3 tombstones after deleting D, got %',
      (SELECT count(*) FROM node_tombstones);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM node_tombstones
                 WHERE node_id = 'a0000000-0000-0000-0000-000000000005'
                   AND parent_id = 'a0000000-0000-0000-0000-000000000001'
                   AND user_id = '11111111-1111-1111-1111-111111111111')
     OR NOT EXISTS (SELECT 1 FROM node_tombstones
                    WHERE node_id = 'a0000000-0000-0000-0000-000000000006'
                      AND parent_id = 'a0000000-0000-0000-0000-000000000005'
                      AND user_id = '11111111-1111-1111-1111-111111111111')
     OR NOT EXISTS (SELECT 1 FROM node_tombstones
                    WHERE node_id = 'a0000000-0000-0000-0000-000000000007'
                      AND parent_id = 'a0000000-0000-0000-0000-000000000006'
                      AND user_id = '11111111-1111-1111-1111-111111111111') THEN
    RAISE EXCEPTION 'the cascaded tombstones are wrong';
  END IF;
END $$;

-- An old queue, sending the deleted node, then its grandchild, then the whole
-- branch in one parents-first batch, all stamped as new as can be.
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-000000000005', 'a0000000-0000-0000-0000-000000000001', 'D again', now())));
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-000000000007', 'a0000000-0000-0000-0000-000000000006', 'F again', now())));
SELECT verify_upsert(jsonb_build_array(
  verify_row('a0000000-0000-0000-0000-000000000005', 'a0000000-0000-0000-0000-000000000001', 'D', now()),
  verify_row('a0000000-0000-0000-0000-000000000006', 'a0000000-0000-0000-0000-000000000005', 'E', now()),
  verify_row('a0000000-0000-0000-0000-000000000007', 'a0000000-0000-0000-0000-000000000006', 'F', now())));
-- A plain INSERT, and a plain UPDATE (which matches no row).
INSERT INTO nodes (id, user_id, parent_id, title)
VALUES ('a0000000-0000-0000-0000-000000000006', '11111111-1111-1111-1111-111111111111',
        'a0000000-0000-0000-0000-000000000001', 'E plain');
UPDATE nodes SET title = 'F updated', updated_at = now()
WHERE id = 'a0000000-0000-0000-0000-000000000007';

SELECT verify_expect_gone('a0000000-0000-0000-0000-000000000005', 'upsert of a deleted node');
SELECT verify_expect_gone('a0000000-0000-0000-0000-000000000006', 'insert of a deleted child');
SELECT verify_expect_gone('a0000000-0000-0000-0000-000000000007', 'upsert of a deleted grandchild');
SQL

echo "==> rule 3: moves and inserts under a deleted parent"
psql <<'SQL'
SET client_min_messages TO warning;

DELETE FROM nodes WHERE id = 'a0000000-0000-0000-0000-00000000000a';  -- K1, with K2

-- M into K2: K2 and K1 are gone, H is the nearest live ancestor (two levels up).
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-00000000000c', 'a0000000-0000-0000-0000-00000000000b', 'M moved', now())));
SELECT verify_expect('a0000000-0000-0000-0000-00000000000c', 'a0000000-0000-0000-0000-000000000009',
  'M moved', 'a move into a deleted node, two levels up');
DO $$
BEGIN
  IF (SELECT description FROM nodes WHERE id = 'a0000000-0000-0000-0000-00000000000c') <> 'kept' THEN
    RAISE EXCEPTION 'the rescued node lost its data';
  END IF;
END $$;

-- A node created offline under K2.
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-000000000012', 'a0000000-0000-0000-0000-00000000000b', 'born offline', now())));
SELECT verify_expect('a0000000-0000-0000-0000-000000000012', 'a0000000-0000-0000-0000-000000000009',
  'born offline', 'a new node under a deleted parent');

-- The node's own tombstone wins over a rescue: K2 itself stays deleted.
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-00000000000b', 'a0000000-0000-0000-0000-000000000009', 'K2 again', now())));
SELECT verify_expect_gone('a0000000-0000-0000-0000-00000000000b', 'a deleted node re-parented to a live one');

-- No live ancestor at all: S (a top-level node) and Q are gone.
DELETE FROM nodes WHERE id = 'a0000000-0000-0000-0000-00000000000d';
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM node_tombstones
                 WHERE node_id = 'a0000000-0000-0000-0000-00000000000d' AND parent_id IS NULL)
     OR NOT EXISTS (SELECT 1 FROM node_tombstones
                    WHERE node_id = 'a0000000-0000-0000-0000-00000000000e'
                      AND parent_id = 'a0000000-0000-0000-0000-00000000000d') THEN
    RAISE EXCEPTION 'deleting a top-level node did not record its subtree';
  END IF;
END $$;
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-00000000000f', 'a0000000-0000-0000-0000-00000000000e', 'N moved', now())));
SELECT verify_expect('a0000000-0000-0000-0000-00000000000f', NULL,
  'N moved', 'a move into a subtree with no live ancestor');

-- The same through a plain UPDATE.
UPDATE nodes SET parent_id = 'a0000000-0000-0000-0000-00000000000b', title = 'N updated', updated_at = now()
WHERE id = 'a0000000-0000-0000-0000-00000000000f';
SELECT verify_expect('a0000000-0000-0000-0000-00000000000f', 'a0000000-0000-0000-0000-000000000009',
  'N updated', 'a plain UPDATE into a deleted node');
SQL

echo "==> rule 4: moves that would close a cycle"
psql <<'SQL'
SET client_min_messages TO warning;

-- A under its grandchild C (A ─ B ─ C): the move is dropped, the title is not.
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-000000000002', 'a0000000-0000-0000-0000-000000000004', 'A renamed', now())));
SELECT verify_expect('a0000000-0000-0000-0000-000000000002', 'a0000000-0000-0000-0000-000000000001',
  'A renamed', 'an upsert moving A under its grandchild');

UPDATE nodes SET parent_id = 'a0000000-0000-0000-0000-000000000003', title = 'A again', updated_at = now()
WHERE id = 'a0000000-0000-0000-0000-000000000002';
SELECT verify_expect('a0000000-0000-0000-0000-000000000002', 'a0000000-0000-0000-0000-000000000001',
  'A again', 'an UPDATE moving A under its child');

-- Two devices: one moved C under A's sibling G, the other moves G under C.
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-000000000004', 'a0000000-0000-0000-0000-000000000008', 'C', now())));
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-000000000008', 'a0000000-0000-0000-0000-000000000004', 'G under C', now())));
SELECT verify_expect('a0000000-0000-0000-0000-000000000008', 'a0000000-0000-0000-0000-000000000001',
  'G under C', 'crossed moves of two devices');
SELECT verify_expect('a0000000-0000-0000-0000-000000000004', 'a0000000-0000-0000-0000-000000000008',
  'C', 'the first of the crossed moves');

-- A rescue whose target lies under the node: T under B is deleted, A moves
-- into T, T's nearest live ancestor is B, which is A's child.
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-000000000013', 'a0000000-0000-0000-0000-000000000003', 'T', now())));
DELETE FROM nodes WHERE id = 'a0000000-0000-0000-0000-000000000013';
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-000000000002', 'a0000000-0000-0000-0000-000000000013', 'A into T', now())));
SELECT verify_expect('a0000000-0000-0000-0000-000000000002', 'a0000000-0000-0000-0000-000000000001',
  'A into T', 'a rescue that would close a cycle');
SQL

echo "==> the guard is not weakened"
psql <<'SQL'
SET client_min_messages TO warning;

-- A parent nobody ever had: no tombstone, so no rescue.
SELECT verify_expect_error(
  $q$ SELECT verify_upsert(jsonb_build_array(verify_row(
        'a0000000-0000-0000-0000-000000000014', 'c0000000-0000-0000-0000-000000000099', 'orphan', now()))) $q$,
  'does not exist', 'an insert under an unknown parent');
SELECT verify_expect_error(
  $q$ UPDATE nodes SET parent_id = 'c0000000-0000-0000-0000-000000000099', updated_at = now()
      WHERE id = 'a0000000-0000-0000-0000-00000000000c' $q$,
  'does not exist', 'a move under an unknown parent');

-- Another user's deleted node: its tombstone is not this user's, so no rescue.
DELETE FROM nodes WHERE id = 'b0000000-0000-0000-0000-000000000003';  -- Z
SELECT verify_expect_error(
  $q$ SELECT verify_upsert(jsonb_build_array(verify_row(
        'a0000000-0000-0000-0000-000000000014', 'b0000000-0000-0000-0000-000000000003', 'squatter', now()))) $q$,
  'does not exist', 'an insert under another user''s deleted node');
SELECT verify_expect_error(
  $q$ SELECT verify_upsert(jsonb_build_array(verify_row(
        'a0000000-0000-0000-0000-00000000000c', 'b0000000-0000-0000-0000-000000000003', 'M', now()))) $q$,
  'does not exist', 'a move under another user''s deleted node');
-- And another user's live node is still refused as such.
SELECT verify_expect_error(
  $q$ SELECT verify_upsert(jsonb_build_array(verify_row(
        'a0000000-0000-0000-0000-000000000014', 'b0000000-0000-0000-0000-000000000002', 'squatter', now()))) $q$,
  'different user', 'an insert under another user''s live node');
SQL

echo "==> as the authenticated role"
psql <<'SQL'
SET client_min_messages TO warning;
SET ROLE authenticated;
SELECT set_config('request.jwt.claim.sub', '11111111-1111-1111-1111-111111111111', false);

DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM node_tombstones
             WHERE user_id <> '11111111-1111-1111-1111-111111111111') THEN
    RAISE EXCEPTION 'authenticated sees another user''s tombstones';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM node_tombstones
                 WHERE node_id = 'a0000000-0000-0000-0000-000000000005') THEN
    RAISE EXCEPTION 'authenticated does not see their own tombstones';
  END IF;
END $$;

SELECT verify_expect_error(
  $q$ INSERT INTO node_tombstones (node_id, user_id)
      VALUES ('a0000000-0000-0000-0000-000000000008', '11111111-1111-1111-1111-111111111111') $q$,
  'permission denied', 'an INSERT into node_tombstones');
SELECT verify_expect_error(
  $q$ DELETE FROM node_tombstones $q$,
  'permission denied', 'a DELETE from node_tombstones');
SELECT verify_expect_error(
  $q$ UPDATE node_tombstones SET parent_id = NULL $q$,
  'permission denied', 'an UPDATE of node_tombstones');

-- The client's own hard DELETE: the DEFINER trigger records the subtree.
DELETE FROM nodes WHERE id = 'a0000000-0000-0000-0000-000000000010';  -- P1, with P2
DO $$
BEGIN
  IF (SELECT count(*) FROM node_tombstones
      WHERE node_id IN ('a0000000-0000-0000-0000-000000000010',
                        'a0000000-0000-0000-0000-000000000011')) <> 2 THEN
    RAISE EXCEPTION 'a client DELETE did not record its tombstones';
  END IF;
END $$;

-- The INVOKER resolver sees the caller's tombstones through RLS.
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-000000000011', 'a0000000-0000-0000-0000-000000000010', 'P2 again', now())));
SELECT verify_expect_gone('a0000000-0000-0000-0000-000000000011', 'a client upsert of a deleted node');
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-000000000015', 'a0000000-0000-0000-0000-000000000011', 'client child', now())));
SELECT verify_expect('a0000000-0000-0000-0000-000000000015', 'a0000000-0000-0000-0000-000000000001',
  'client child', 'a client insert under a deleted parent');
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-000000000002', 'a0000000-0000-0000-0000-000000000003', 'A client', now())));
SELECT verify_expect('a0000000-0000-0000-0000-000000000002', 'a0000000-0000-0000-0000-000000000001',
  'A client', 'a client move that would close a cycle');
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-000000000003', 'a0000000-0000-0000-0000-000000000002', 'B client', now())));
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-000000000003', 'a0000000-0000-0000-0000-000000000002', 'B stale', '2026-01-03')));
SELECT verify_expect('a0000000-0000-0000-0000-000000000003', 'a0000000-0000-0000-0000-000000000002',
  'B client', 'a stale client upsert');
RESET ROLE;
SQL

echo "==> deleting a user still works"
psql <<'SQL'
SET client_min_messages TO warning;
DELETE FROM auth.users WHERE id = '22222222-2222-2222-2222-222222222222';
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM nodes WHERE user_id = '22222222-2222-2222-2222-222222222222') THEN
    RAISE EXCEPTION 'the deleted user''s nodes are still there';
  END IF;
END $$;
SQL

echo "==> running $migration a second time"
psql <<'SQL'
SET client_min_messages TO warning;
CREATE TABLE verify_after_nodes AS SELECT * FROM nodes;
CREATE TABLE verify_after_tombstones AS SELECT * FROM node_tombstones;
CREATE TABLE verify_after_objects AS
  SELECT 'trigger' AS kind, tgname::TEXT AS name, pg_get_triggerdef(oid) AS def
  FROM pg_trigger WHERE tgrelid = 'nodes'::regclass AND NOT tgisinternal
  UNION ALL
  SELECT 'function', proname::TEXT, pg_get_functiondef(oid)
  FROM pg_proc WHERE proname IN ('nodes_resolve_conflicts', 'nodes_record_tombstone', 'nodes_guard_parent')
  UNION ALL
  SELECT 'policy', polname::TEXT, pg_get_expr(polqual, polrelid)
  FROM pg_policy WHERE polrelid = 'node_tombstones'::regclass
  UNION ALL
  SELECT 'index', indexrelid::regclass::TEXT, pg_get_indexdef(indexrelid)
  FROM pg_index WHERE indrelid = 'node_tombstones'::regclass;
SQL
run_file "$migration"
psql <<'SQL'
SET client_min_messages TO warning;
DO $$
DECLARE
  drifted BIGINT;
BEGIN
  SELECT count(*) INTO drifted FROM (
    (SELECT * FROM nodes EXCEPT SELECT * FROM verify_after_nodes)
    UNION ALL
    (SELECT * FROM verify_after_nodes EXCEPT SELECT * FROM nodes)
  ) diff;
  IF drifted <> 0 THEN
    RAISE EXCEPTION 'the second run changed % nodes row(s)', drifted;
  END IF;
  SELECT count(*) INTO drifted FROM (
    (SELECT * FROM node_tombstones EXCEPT SELECT * FROM verify_after_tombstones)
    UNION ALL
    (SELECT * FROM verify_after_tombstones EXCEPT SELECT * FROM node_tombstones)
  ) diff;
  IF drifted <> 0 THEN
    RAISE EXCEPTION 'the second run changed % tombstone(s)', drifted;
  END IF;
  SELECT count(*) INTO drifted FROM (
    (SELECT kind, name, def FROM (
       SELECT 'trigger' AS kind, tgname::TEXT AS name, pg_get_triggerdef(oid) AS def
       FROM pg_trigger WHERE tgrelid = 'nodes'::regclass AND NOT tgisinternal
       UNION ALL
       SELECT 'function', proname::TEXT, pg_get_functiondef(oid)
       FROM pg_proc WHERE proname IN ('nodes_resolve_conflicts', 'nodes_record_tombstone', 'nodes_guard_parent')
       UNION ALL
       SELECT 'policy', polname::TEXT, pg_get_expr(polqual, polrelid)
       FROM pg_policy WHERE polrelid = 'node_tombstones'::regclass
       UNION ALL
       SELECT 'index', indexrelid::regclass::TEXT, pg_get_indexdef(indexrelid)
       FROM pg_index WHERE indrelid = 'node_tombstones'::regclass) now_objects
     EXCEPT SELECT kind, name, def FROM verify_after_objects)
    UNION ALL
    (SELECT kind, name, def FROM verify_after_objects
     EXCEPT SELECT kind, name, def FROM (
       SELECT 'trigger' AS kind, tgname::TEXT AS name, pg_get_triggerdef(oid) AS def
       FROM pg_trigger WHERE tgrelid = 'nodes'::regclass AND NOT tgisinternal
       UNION ALL
       SELECT 'function', proname::TEXT, pg_get_functiondef(oid)
       FROM pg_proc WHERE proname IN ('nodes_resolve_conflicts', 'nodes_record_tombstone', 'nodes_guard_parent')
       UNION ALL
       SELECT 'policy', polname::TEXT, pg_get_expr(polqual, polrelid)
       FROM pg_policy WHERE polrelid = 'node_tombstones'::regclass
       UNION ALL
       SELECT 'index', indexrelid::regclass::TEXT, pg_get_indexdef(indexrelid)
       FROM pg_index WHERE indrelid = 'node_tombstones'::regclass) now_objects)
  ) diff;
  IF drifted <> 0 THEN
    RAISE EXCEPTION 'the second run added, dropped or changed % trigger(s), function(s), policy(ies) or index(es)', drifted;
  END IF;
END $$;
SQL

echo "==> rolling back with $rollback"
psql <<'SQL'
SET client_min_messages TO warning;
CREATE TABLE verify_before_rollback AS SELECT * FROM nodes;
CREATE TABLE verify_tombstones_before_rollback AS SELECT * FROM node_tombstones;
SQL
run_file "$rollback"
# Safe to repeat.
run_file "$rollback"
psql <<'SQL'
SET client_min_messages TO warning;
DO $$
DECLARE
  drifted BIGINT;
BEGIN
  IF (SELECT count(*) FROM nodes) <> (SELECT count(*) FROM verify_before_rollback) THEN
    RAISE EXCEPTION 'the rollback changed the nodes row count';
  END IF;
  SELECT count(*) INTO drifted FROM (
    (SELECT * FROM nodes EXCEPT SELECT * FROM verify_before_rollback)
    UNION ALL
    (SELECT * FROM verify_before_rollback EXCEPT SELECT * FROM nodes)
  ) diff;
  IF drifted <> 0 THEN
    RAISE EXCEPTION 'the rollback changed % nodes row(s)', drifted;
  END IF;
  IF EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'nodes'::regclass
             AND tgname IN ('nodes_conflict_resolve_trigger', 'nodes_record_tombstone_trigger')) THEN
    RAISE EXCEPTION 'the rollback left a 011 trigger behind';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_proc
             WHERE proname IN ('nodes_resolve_conflicts', 'nodes_record_tombstone')) THEN
    RAISE EXCEPTION 'the rollback left a 011 function behind';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'nodes'::regclass
                 AND tgname = 'nodes_guard_parent_trigger') THEN
    RAISE EXCEPTION 'the rollback dropped the guard';
  END IF;
  IF EXISTS (SELECT 1 FROM deploy.applied_migrations
             WHERE name = '011_conflict_resolution.sql') THEN
    RAISE EXCEPTION 'the rollback left the ledger row behind';
  END IF;
  -- Kept on purpose, see the rollback file's header.
  IF to_regclass('public.node_tombstones') IS NULL THEN
    RAISE EXCEPTION 'the rollback dropped node_tombstones';
  END IF;
  SELECT count(*) INTO drifted FROM (
    (SELECT * FROM node_tombstones EXCEPT SELECT * FROM verify_tombstones_before_rollback)
    UNION ALL
    (SELECT * FROM verify_tombstones_before_rollback EXCEPT SELECT * FROM node_tombstones)
  ) diff;
  IF drifted <> 0 THEN
    RAISE EXCEPTION 'the rollback changed % tombstone(s)', drifted;
  END IF;
END $$;

-- Back to the old behaviour: an id with a tombstone can be inserted again.
INSERT INTO nodes (id, user_id, parent_id, title, updated_at)
VALUES ('a0000000-0000-0000-0000-000000000006', '11111111-1111-1111-1111-111111111111',
        'a0000000-0000-0000-0000-000000000001', 'E reborn', '2026-03-01');
CREATE TABLE verify_before_reapply AS SELECT * FROM nodes;
SQL

apply_011

echo "==> checking the re-applied migration"
psql <<'SQL'
SET client_min_messages TO warning;
DO $$
DECLARE
  drifted BIGINT;
BEGIN
  SELECT count(*) INTO drifted FROM (
    (SELECT * FROM nodes EXCEPT SELECT * FROM verify_before_reapply)
    UNION ALL
    (SELECT * FROM verify_before_reapply EXCEPT SELECT * FROM nodes)
  ) diff;
  IF drifted <> 0 THEN
    RAISE EXCEPTION 're-applying changed % nodes row(s)', drifted;
  END IF;
  -- Self-heal: E is alive again, so its tombstone went; D's stayed.
  IF EXISTS (SELECT 1 FROM node_tombstones WHERE node_id = 'a0000000-0000-0000-0000-000000000006') THEN
    RAISE EXCEPTION 'the tombstone of a re-created node survived the re-apply';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM node_tombstones WHERE node_id = 'a0000000-0000-0000-0000-000000000005') THEN
    RAISE EXCEPTION 're-applying dropped a tombstone of a node that is still deleted';
  END IF;
  IF (SELECT count(*) FROM pg_trigger WHERE tgrelid = 'nodes'::regclass
      AND tgname IN ('nodes_conflict_resolve_trigger', 'nodes_record_tombstone_trigger')) <> 2 THEN
    RAISE EXCEPTION 're-applying did not bring the triggers back';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM deploy.applied_migrations
                 WHERE name = '011_conflict_resolution.sql') THEN
    RAISE EXCEPTION 're-applying did not write the ledger row';
  END IF;
END $$;

-- The rules hold again.
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-000000000005', 'a0000000-0000-0000-0000-000000000001', 'D once more', now())));
SELECT verify_expect_gone('a0000000-0000-0000-0000-000000000005', 'upsert of a deleted node after the re-apply');
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-000000000006', 'a0000000-0000-0000-0000-000000000001', 'E edited', now())));
SELECT verify_expect('a0000000-0000-0000-0000-000000000006', 'a0000000-0000-0000-0000-000000000001',
  'E edited', 'an edit of a re-created node after the re-apply');
SELECT verify_upsert(jsonb_build_array(verify_row(
  'a0000000-0000-0000-0000-000000000006', 'a0000000-0000-0000-0000-000000000001', 'E stale', '2026-01-05')));
SELECT verify_expect('a0000000-0000-0000-0000-000000000006', 'a0000000-0000-0000-0000-000000000001',
  'E edited', 'a stale write after the re-apply');
DELETE FROM nodes WHERE id = 'a0000000-0000-0000-0000-000000000006';
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM node_tombstones WHERE node_id = 'a0000000-0000-0000-0000-000000000006') THEN
    RAISE EXCEPTION 'a delete after the re-apply recorded no tombstone';
  END IF;
END $$;
SQL

echo "==> 011_conflict_resolution.sql and its rollback verified"
