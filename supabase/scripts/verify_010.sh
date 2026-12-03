#!/usr/bin/env bash
# Runs 010_priority_filter.sql for real against a throwaway Postgres container
# and asserts what it did.
#
# Pushing to main applies pending migrations to production data, so this one
# has to be right the first time. The container is created here, never
# published to a port, and removed on exit — nothing outside Docker is touched.
#
#   supabase/scripts/verify_010.sh
#
# What it checks, after running 001-009 and seeding two view states:
#   * `priority_filter` is a SMALLINT, nullable, without a default, and NULL on
#     every row that was there before
#   * last_node_id, card_pages, updated_at and the row count are untouched
#   * a PostgREST-shaped upsert of one column leaves the others alone, in both
#     directions — including an old client's, which does not know the new one
#   * either kind of client can insert a user's first row
#   * 0, 5 and -1 are rejected; 1-4 and NULL are accepted
#   * a second run of the file changes no rows and adds no second column or
#     constraint
#
# It stubs `auth.users` and `auth.uid()` rather than running the whole Supabase
# stack, exactly like verify_009.sh: the migration runs as `postgres` and so
# bypasses RLS anyway, and what it needs from the schema is `user_view_state`.
set -euo pipefail

cd "$(dirname "$0")/.."

readonly image="postgres:16"
readonly container="priority-lists-verify-010-$$"

cleanup() { docker rm -f "$container" >/dev/null 2>&1 || true; }
trap cleanup EXIT

echo "==> starting $container ($image)"
docker run --rm -d --name "$container" \
  -e POSTGRES_PASSWORD=verify-010 "$image" >/dev/null

# Over TCP: while it initialises, the image runs a temporary server that listens
# on the socket only and is shut down again before the real one starts.
for _ in $(seq 1 60); do
  if docker exec "$container" pg_isready -h 127.0.0.1 -U postgres -q; then break; fi
  sleep 1
done
docker exec "$container" pg_isready -h 127.0.0.1 -U postgres -q

psql() {
  docker exec -i "$container" \
    psql -U postgres -d postgres -v ON_ERROR_STOP=1 -q "$@"
}

run_file() {
  echo "==> applying $1"
  psql --single-transaction <"$1"
}

echo "==> stubbing the Supabase bits 001-009 lean on"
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
  volumes/db/init/008_node_mark.sql \
  volumes/db/init/009_node_unfocused.sql; do
  run_file "$file"
done

echo "==> seeding two view states"
psql <<'SQL'
SET client_min_messages TO warning;

-- The last two have no view state yet; they are for the inserts further down.
INSERT INTO auth.users (id) VALUES
  ('11111111-1111-1111-1111-111111111111'),
  ('22222222-2222-2222-2222-222222222222'),
  ('33333333-3333-3333-3333-333333333333'),
  ('44444444-4444-4444-4444-444444444444');

INSERT INTO user_view_state (user_id, last_node_id, card_pages, updated_at)
VALUES
  ('11111111-1111-1111-1111-111111111111', 'node-a', '{"node-a": "node-b"}', '2026-01-01'),
  ('22222222-2222-2222-2222-222222222222', NULL, '{}', '2026-01-02');

-- What the rows looked like before the column existed, to compare against.
CREATE TABLE verify_before AS
SELECT user_id, last_node_id, card_pages, updated_at FROM user_view_state;
SQL

run_file volumes/db/init/010_priority_filter.sql

echo "==> checking what it did"
psql <<'SQL'
SET client_min_messages TO warning;
DO $$
DECLARE
  offenders TEXT;
  col RECORD;
BEGIN
  -- The column itself: SMALLINT, nullable, no default.
  SELECT data_type, is_nullable, column_default INTO col
  FROM information_schema.columns
  WHERE table_schema = 'public' AND table_name = 'user_view_state'
    AND column_name = 'priority_filter';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'user_view_state.priority_filter was not added';
  END IF;
  IF col.data_type <> 'smallint' THEN
    RAISE EXCEPTION 'priority_filter is % and not smallint', col.data_type;
  END IF;
  IF col.is_nullable <> 'YES' THEN
    RAISE EXCEPTION 'priority_filter is not nullable';
  END IF;
  IF col.column_default IS NOT NULL THEN
    RAISE EXCEPTION 'priority_filter defaults to %', col.column_default;
  END IF;

  -- Nobody has chosen a filter yet.
  IF EXISTS (SELECT 1 FROM user_view_state WHERE priority_filter IS NOT NULL) THEN
    RAISE EXCEPTION 'the migration chose a filter for somebody';
  END IF;

  -- Everything else about those rows survived untouched.
  SELECT string_agg(b.user_id::TEXT, ', ') INTO offenders
  FROM verify_before b
  LEFT JOIN user_view_state s ON s.user_id = b.user_id
  WHERE s.user_id IS NULL
     OR s.last_node_id IS DISTINCT FROM b.last_node_id
     OR s.card_pages <> b.card_pages
     OR s.updated_at <> b.updated_at;
  IF offenders IS NOT NULL THEN
    RAISE EXCEPTION 'the migration disturbed: %', offenders;
  END IF;
  IF (SELECT count(*) FROM user_view_state) <> (SELECT count(*) FROM verify_before) THEN
    RAISE EXCEPTION 'the migration changed the row count';
  END IF;
END $$;
SQL

echo "==> checking that a write of one column leaves the others alone"
psql <<'SQL'
SET client_min_messages TO warning;

-- What PostgREST sends for `upsert` with `Prefer: resolution=merge-duplicates`:
-- the conflict update assigns only the columns that were in the payload. First
-- a new client's choice of filter.
INSERT INTO user_view_state (user_id, priority_filter, updated_at)
VALUES ('11111111-1111-1111-1111-111111111111', 1, now())
ON CONFLICT (user_id) DO UPDATE SET
  user_id = EXCLUDED.user_id,
  priority_filter = EXCLUDED.priority_filter,
  updated_at = EXCLUDED.updated_at;

DO $$
DECLARE
  s user_view_state;
BEGIN
  SELECT * INTO s FROM user_view_state
  WHERE user_id = '11111111-1111-1111-1111-111111111111';
  IF s.priority_filter IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'the filter was not written';
  END IF;
  IF s.last_node_id IS DISTINCT FROM 'node-a'
     OR s.card_pages <> '{"node-a": "node-b"}'::jsonb THEN
    RAISE EXCEPTION 'writing the filter disturbed the position or the pages';
  END IF;
END $$;

-- Then the two writes a client that does not know the column makes.
INSERT INTO user_view_state (user_id, last_node_id, updated_at)
VALUES ('11111111-1111-1111-1111-111111111111', 'node-c', now())
ON CONFLICT (user_id) DO UPDATE SET
  user_id = EXCLUDED.user_id,
  last_node_id = EXCLUDED.last_node_id,
  updated_at = EXCLUDED.updated_at;

DO $$
DECLARE
  s user_view_state;
BEGIN
  SELECT * INTO s FROM user_view_state
  WHERE user_id = '11111111-1111-1111-1111-111111111111';
  IF s.last_node_id IS DISTINCT FROM 'node-c' THEN
    RAISE EXCEPTION 'the position was not written';
  END IF;
  IF s.priority_filter IS DISTINCT FROM 1
     OR s.card_pages <> '{"node-a": "node-b"}'::jsonb THEN
    RAISE EXCEPTION 'writing the position disturbed the filter or the pages';
  END IF;
END $$;

INSERT INTO user_view_state (user_id, card_pages, updated_at)
VALUES ('11111111-1111-1111-1111-111111111111', '{"node-c": "node-d"}', now())
ON CONFLICT (user_id) DO UPDATE SET
  user_id = EXCLUDED.user_id,
  card_pages = EXCLUDED.card_pages,
  updated_at = EXCLUDED.updated_at;

DO $$
DECLARE
  s user_view_state;
BEGIN
  SELECT * INTO s FROM user_view_state
  WHERE user_id = '11111111-1111-1111-1111-111111111111';
  IF s.card_pages <> '{"node-c": "node-d"}'::jsonb THEN
    RAISE EXCEPTION 'the pages were not written';
  END IF;
  IF s.priority_filter IS DISTINCT FROM 1
     OR s.last_node_id IS DISTINCT FROM 'node-c' THEN
    RAISE EXCEPTION 'writing the pages disturbed the filter or the position';
  END IF;
END $$;

-- A user's first row, from either kind of client.
INSERT INTO user_view_state (user_id, priority_filter, updated_at)
VALUES ('33333333-3333-3333-3333-333333333333', 2, now());
INSERT INTO user_view_state (user_id, last_node_id, updated_at)
VALUES ('44444444-4444-4444-4444-444444444444', 'node-x', now());

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM user_view_state
    WHERE user_id = '33333333-3333-3333-3333-333333333333'
      AND priority_filter = 2 AND last_node_id IS NULL AND card_pages = '{}'::jsonb
  ) THEN
    RAISE EXCEPTION 'a first row holding only the filter is wrong';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM user_view_state
    WHERE user_id = '44444444-4444-4444-4444-444444444444'
      AND priority_filter IS NULL AND last_node_id = 'node-x'
  ) THEN
    RAISE EXCEPTION 'a first row from an old client is wrong';
  END IF;
END $$;
SQL

echo "==> checking which values are accepted"
psql <<'SQL'
SET client_min_messages TO warning;
DO $$
DECLARE
  value SMALLINT;
  accepted BOOLEAN;
BEGIN
  FOREACH value IN ARRAY ARRAY[0, 5, -1]::SMALLINT[] LOOP
    BEGIN
      UPDATE user_view_state SET priority_filter = value
      WHERE user_id = '22222222-2222-2222-2222-222222222222';
      accepted := true;
    EXCEPTION WHEN check_violation THEN
      accepted := false;
    END;
    IF accepted THEN
      RAISE EXCEPTION 'the column accepted %', value;
    END IF;
  END LOOP;

  -- NULL last, so the row ends up as it started.
  FOREACH value IN ARRAY ARRAY[1, 2, 3, 4, NULL]::SMALLINT[] LOOP
    UPDATE user_view_state SET priority_filter = value
    WHERE user_id = '22222222-2222-2222-2222-222222222222';
    IF (SELECT priority_filter FROM user_view_state
        WHERE user_id = '22222222-2222-2222-2222-222222222222')
       IS DISTINCT FROM value THEN
      RAISE EXCEPTION 'the column did not keep %', coalesce(value::TEXT, 'NULL');
    END IF;
  END LOOP;
END $$;

-- The rows as they stand, to compare the second run against.
CREATE TABLE verify_after AS
SELECT user_id, last_node_id, card_pages, updated_at, priority_filter
FROM user_view_state;
SQL

run_file volumes/db/init/010_priority_filter.sql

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
    (SELECT user_id, last_node_id, card_pages, updated_at, priority_filter FROM user_view_state
     EXCEPT
     SELECT user_id, last_node_id, card_pages, updated_at, priority_filter FROM verify_after)
    UNION ALL
    (SELECT user_id, last_node_id, card_pages, updated_at, priority_filter FROM verify_after
     EXCEPT
     SELECT user_id, last_node_id, card_pages, updated_at, priority_filter FROM user_view_state)
  ) diff;
  IF drifted <> 0 THEN
    RAISE EXCEPTION 'the second run changed % row(s)', drifted;
  END IF;
  IF (SELECT count(*) FROM user_view_state) <> (SELECT count(*) FROM verify_after) THEN
    RAISE EXCEPTION 'the second run changed the row count';
  END IF;
  IF (SELECT count(*) FROM information_schema.columns
      WHERE table_schema = 'public' AND table_name = 'user_view_state'
        AND column_name = 'priority_filter') <> 1 THEN
    RAISE EXCEPTION 'expected exactly one user_view_state.priority_filter';
  END IF;
  -- Any CHECK on the table, not just the named one: 007 declares none.
  IF (SELECT count(*) FROM pg_constraint
      WHERE conrelid = 'user_view_state'::regclass AND contype = 'c') <> 1 THEN
    RAISE EXCEPTION 'expected exactly one CHECK on user_view_state';
  END IF;
END $$;
SQL

echo "==> 010_priority_filter.sql verified"
