#!/usr/bin/env bash
# Runs 009_node_unfocused.sql for real against a throwaway Postgres container
# and asserts what it did.
#
# Pushing to main applies pending migrations to production data, so this one
# has to be right the first time. The container is created here, never
# published to a port, and removed on exit — nothing outside Docker is touched.
#
#   supabase/scripts/verify_009.sh
#
# What it checks, after running 001-008 and seeding a handful of nodes:
#   * `unfocused` is BOOLEAN, NOT NULL, defaults to false, and is false on
#     every seeded row
#   * priority, position, created_at and the row count are untouched
#   * a PostgREST-shaped conflict update that omits `unfocused` leaves a flag
#     that is already true intact — which is what keeps an old build from
#     clearing a flag set by a new one
#   * a second run of the file changes no rows and adds no second column
#
# It stubs `auth.users` and `auth.uid()` rather than running the whole Supabase
# stack, exactly like verify_008.sh: the migration runs as `postgres` and so
# bypasses RLS anyway, and what it needs from the schema is the `nodes` table.
set -euo pipefail

cd "$(dirname "$0")/.."

readonly image="postgres:16"
readonly container="priority-lists-verify-009-$$"

cleanup() { docker rm -f "$container" >/dev/null 2>&1 || true; }
trap cleanup EXIT

echo "==> starting $container ($image)"
docker run --rm -d --name "$container" \
  -e POSTGRES_PASSWORD=verify-009 "$image" >/dev/null

for _ in $(seq 1 60); do
  if docker exec "$container" pg_isready -U postgres -q; then break; fi
  sleep 1
done
docker exec "$container" pg_isready -U postgres -q

psql() {
  docker exec -i "$container" \
    psql -U postgres -d postgres -v ON_ERROR_STOP=1 -q "$@"
}

run_file() {
  echo "==> applying $1"
  psql --single-transaction <"$1"
}

echo "==> stubbing the Supabase bits 001-008 lean on"
psql <<'SQL'
SET client_min_messages TO warning;
CREATE SCHEMA IF NOT EXISTS auth;
CREATE TABLE auth.users (id UUID PRIMARY KEY);
-- Enough for the RLS policies to be creatable; nothing here runs as a user.
CREATE FUNCTION auth.uid() RETURNS UUID AS $$ SELECT NULL::UUID $$ LANGUAGE sql;
SQL

for file in \
  volumes/db/init/001_initial_schema.sql \
  volumes/db/init/002_nodes.sql \
  volumes/db/init/003_node_position.sql \
  volumes/db/init/004_activity_log.sql \
  volumes/db/init/005_current_role.sql \
  volumes/db/init/006_roles_as_nodes.sql \
  volumes/db/init/007_view_state.sql \
  volumes/db/init/008_node_mark.sql; do
  run_file "$file"
done

echo "==> seeding a role with three children"
psql <<'SQL'
SET client_min_messages TO warning;

INSERT INTO auth.users (id) VALUES ('11111111-1111-1111-1111-111111111111');

INSERT INTO nodes (id, user_id, parent_id, title, priority, position, created_at)
VALUES
  ('aaaa0001-0000-0000-0000-000000000000', '11111111-1111-1111-1111-111111111111', NULL, 'Root', 1, 0, '2026-01-01'),
  ('aaaa0101-0000-0000-0000-000000000000', '11111111-1111-1111-1111-111111111111', 'aaaa0001-0000-0000-0000-000000000000', 'Fix the build', 1, 0, '2026-01-02'),
  ('aaaa0102-0000-0000-0000-000000000000', '11111111-1111-1111-1111-111111111111', 'aaaa0001-0000-0000-0000-000000000000', 'Review a PR',   2, 1, '2026-01-03'),
  ('aaaa0103-0000-0000-0000-000000000000', '11111111-1111-1111-1111-111111111111', 'aaaa0001-0000-0000-0000-000000000000', 'Buy milk',      4, 2, '2026-01-04');

-- What the tree looked like before the column existed, to compare against.
CREATE TABLE verify_before AS
SELECT id, parent_id, title, priority, position, created_at FROM nodes;
SQL

run_file volumes/db/init/009_node_unfocused.sql

echo "==> checking what it did"
psql <<'SQL'
SET client_min_messages TO warning;
DO $$
DECLARE
  offenders TEXT;
  col RECORD;
BEGIN
  -- The column itself: BOOLEAN, NOT NULL, DEFAULT false.
  SELECT data_type, is_nullable, column_default INTO col
  FROM information_schema.columns
  WHERE table_schema = 'public' AND table_name = 'nodes'
    AND column_name = 'unfocused';
  IF col IS NULL THEN
    RAISE EXCEPTION 'nodes.unfocused was not added';
  END IF;
  IF col.data_type <> 'boolean' THEN
    RAISE EXCEPTION 'nodes.unfocused is % and not boolean', col.data_type;
  END IF;
  IF col.is_nullable <> 'NO' THEN
    RAISE EXCEPTION 'nodes.unfocused is nullable';
  END IF;
  IF col.column_default IS DISTINCT FROM 'false' THEN
    RAISE EXCEPTION 'nodes.unfocused defaults to % and not false',
      coalesce(col.column_default, 'nothing');
  END IF;

  -- Every seeded row reads as in focus.
  IF EXISTS (SELECT 1 FROM nodes WHERE unfocused IS DISTINCT FROM false) THEN
    RAISE EXCEPTION 'the migration flagged rows it should have left alone';
  END IF;

  -- Everything else about those rows survived untouched.
  SELECT string_agg(b.id::TEXT, ', ') INTO offenders
  FROM verify_before b
  JOIN nodes n ON n.id = b.id
  WHERE n.parent_id IS DISTINCT FROM b.parent_id
     OR n.title <> b.title
     OR n.priority <> b.priority
     OR n.position <> b.position
     OR n.created_at <> b.created_at;
  IF offenders IS NOT NULL THEN
    RAISE EXCEPTION 'the migration disturbed: %', offenders;
  END IF;
  IF (SELECT count(*) FROM nodes) <> (SELECT count(*) FROM verify_before) THEN
    RAISE EXCEPTION 'the migration changed the row count';
  END IF;

  -- NOT NULL holds: a row cannot be written with NULL.
  BEGIN
    UPDATE nodes SET unfocused = NULL
    WHERE id = 'aaaa0001-0000-0000-0000-000000000000';
    RAISE EXCEPTION 'the column accepted NULL';
  EXCEPTION WHEN not_null_violation THEN
    -- What it is there for.
  END;

  -- A row inserted without the column picks up the default.
  INSERT INTO nodes (id, user_id, parent_id, title, priority, position, created_at)
  VALUES ('aaaa0002-0000-0000-0000-000000000000', '11111111-1111-1111-1111-111111111111',
          NULL, 'Home', 2, 1, '2026-01-05');
  IF (SELECT unfocused FROM nodes WHERE id = 'aaaa0002-0000-0000-0000-000000000000')
     IS DISTINCT FROM false THEN
    RAISE EXCEPTION 'an insert without unfocused did not default to false';
  END IF;
END $$;
SQL

echo "==> checking an upsert that omits unfocused cannot clear it"
psql <<'SQL'
SET client_min_messages TO warning;

-- A flag set by a build that knows the column.
UPDATE nodes SET unfocused = true
WHERE id = 'aaaa0002-0000-0000-0000-000000000000';

-- What PostgREST sends for `upsert` with `Prefer: resolution=merge-duplicates`
-- from a build whose row payload has no `unfocused` key: the conflict update
-- assigns only the columns that were in the payload.
INSERT INTO nodes (id, user_id, parent_id, title, description, priority, position, color_value, mark, created_at, updated_at)
VALUES ('aaaa0002-0000-0000-0000-000000000000', '11111111-1111-1111-1111-111111111111',
        NULL, 'Home (renamed)', '', 2, 1, NULL, NULL,
        '2026-01-05', now())
ON CONFLICT (id) DO UPDATE SET
  parent_id = EXCLUDED.parent_id,
  title = EXCLUDED.title,
  description = EXCLUDED.description,
  priority = EXCLUDED.priority,
  position = EXCLUDED.position,
  color_value = EXCLUDED.color_value,
  mark = EXCLUDED.mark,
  updated_at = EXCLUDED.updated_at;

DO $$
BEGIN
  IF (SELECT unfocused FROM nodes WHERE id = 'aaaa0002-0000-0000-0000-000000000000')
     IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'an upsert that omits unfocused cleared it';
  END IF;
  IF (SELECT title FROM nodes WHERE id = 'aaaa0002-0000-0000-0000-000000000000')
     <> 'Home (renamed)' THEN
    RAISE EXCEPTION 'the upsert did not apply the columns it did carry';
  END IF;
END $$;

-- The tree as it stands, to compare the second run against.
CREATE TABLE verify_after AS
SELECT id, parent_id, title, priority, position, created_at, unfocused FROM nodes;
SQL

run_file volumes/db/init/009_node_unfocused.sql

echo "==> checking the second run was a no-op"
psql <<'SQL'
SET client_min_messages TO warning;
DO $$
DECLARE
  drifted BIGINT;
BEGIN
  -- Both directions of the symmetric difference, each parenthesised: EXCEPT
  -- and UNION share a precedence, so without the brackets a row the second
  -- run *added* would slip through. See the same note in verify_006.sh.
  SELECT count(*) INTO drifted FROM (
    (SELECT id, parent_id, title, priority, position, created_at, unfocused FROM nodes
     EXCEPT
     SELECT id, parent_id, title, priority, position, created_at, unfocused FROM verify_after)
    UNION ALL
    (SELECT id, parent_id, title, priority, position, created_at, unfocused FROM verify_after
     EXCEPT
     SELECT id, parent_id, title, priority, position, created_at, unfocused FROM nodes)
  ) diff;
  IF drifted <> 0 THEN
    RAISE EXCEPTION 'the second run changed % row(s)', drifted;
  END IF;
  IF (SELECT count(*) FROM nodes) <> (SELECT count(*) FROM verify_after) THEN
    RAISE EXCEPTION 'the second run changed the row count';
  END IF;
  IF (SELECT count(*) FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'nodes'
        AND column_name = 'unfocused') <> 1 THEN
    RAISE EXCEPTION 'expected exactly one nodes.unfocused';
  END IF;
END $$;
SQL

echo "==> 009_node_unfocused.sql verified"
