-- Conflicts between devices are resolved by the server, silently.
--
-- Every device keeps an outbox of writes made offline and sends it, oldest
-- first, once it is back online. Two devices can therefore send writes about
-- the same node in any order, long after they were made. Without rules, the
-- write that happens to arrive last wins, a deleted node comes back as soon as
-- an old upsert of it arrives, and a move into a node deleted meanwhile (or a
-- move that closes a loop) is refused for good and lands in the client's
-- "unsent" list.
--
-- The rules, all applied by triggers on `nodes`, all answered with 2xx:
--
-- 1. Last write wins, per row, on the client's `updated_at`. An UPDATE
--    (including the ON CONFLICT branch of a PostgREST upsert) whose
--    `updated_at` is older than the row's is skipped: the row stays as it is.
--    An equal timestamp is applied. An `updated_at` in the future is clamped
--    to `now()`, so a device whose clock runs ahead cannot win forever; the
--    row's own `updated_at` is compared through LEAST(OLD.updated_at, now())
--    for the same reason. LWW works on whole rows: a concurrent edit to a
--    different field of the same node loses to the newer row.
-- 2. Deletion stays a hard DELETE and always wins. An AFTER DELETE trigger
--    records every deleted row in `node_tombstones`, including the children
--    the `parent_id ... ON DELETE CASCADE` takes along (cascaded deletes fire
--    row triggers too). An INSERT of an id that has a tombstone of the same
--    user, and no live row, is skipped. Since a PostgREST upsert is
--    `INSERT ... ON CONFLICT`, and BEFORE INSERT runs before the conflict
--    check, an upsert of a deleted node or of a deleted descendant never
--    resurrects it. A plain UPDATE of a deleted node matches no row anyway.
-- 3. A move or insert under a deleted parent keeps the node and re-parents it
--    to the deleted parent's nearest live ancestor: `node_tombstones.parent_id`
--    is walked up (same user only, cycle- and depth-guarded) until a live node
--    of NEW.user_id is found; if none is, the node goes to the top level. This
--    happens only when the parent has a tombstone of the same user. A parent
--    that is neither live nor tombstoned is left alone, and
--    nodes_guard_parent() raises "does not exist" exactly as before, so an
--    ordering bug in a queue is never silently papered over. A tombstone on
--    the node's own id is checked first: such a node stays deleted.
-- 4. A move that would create a cycle is dropped: the node keeps its current
--    parent and the rest of the write still applies (under rule 1). A
--    brand-new row cannot close a cycle.
--
-- Contract for clients:
--   * `nodes` is unchanged: no new column, no soft-delete flag. `updated_at`
--     (NOT NULL DEFAULT now() since 002) is now the LWW clock.
--   * `node_tombstones (node_id PK, user_id, parent_id, deleted_at)`: RLS lets
--     an authenticated user SELECT their own rows; nobody but the trigger
--     writes it (no write grant to anon or authenticated). New clients read it
--     to lay their pending outbox over the server tree with the same rules.
--   * Stale write, write to a tombstoned node, move into a deleted parent,
--     move that would close a cycle: all 2xx, never an error. The client sees
--     the outcome on its next read of `nodes`.
--
-- Old clients keep working unchanged:
--   * `select()` on `nodes`: no column was added or removed.
--   * Upsert without new columns: there are none. Every client has sent
--     `updated_at` with each row since 002, so LWW has the timestamp it needs;
--     a write the rules drop is answered 2xx, so it leaves the old client's
--     queue like any confirmed write instead of being retried or set aside.
--   * Hard DELETE by id: unchanged; the AFTER trigger only adds tombstones.
--
-- Why triggers and not a column: a soft-delete column would change what a
-- plain `select()` returns to old clients (deleted rows would come back to
-- them), and a version column would need every client to send it.
--
-- Trigger order: BEFORE triggers of one event fire in name order, so
-- nodes_conflict_resolve_trigger ('c') runs before nodes_guard_parent_trigger
-- ('g') and hands it a parent that is already rescued or reverted.
-- nodes_guard_parent() is untouched and stays the final guard: missing parent,
-- foreign owner, cycle.
--
-- Security: nodes_resolve_conflicts() is SECURITY INVOKER; under the caller's
-- RLS it sees exactly their own nodes and tombstones, which is all it needs.
-- Only nodes_record_tombstone() is SECURITY DEFINER, because clients have no
-- write grant on `node_tombstones`. Both pin search_path and filter every
-- statement by the row's user_id.
--
-- No foreign key on node_tombstones.user_id: deleting an auth.users row
-- cascades into `nodes`, whose AFTER DELETE trigger then inserts tombstones
-- that would reference the user being deleted, and account deletion would
-- fail. A deleted user's tombstones stay behind; RLS hides them.
--
-- Idempotent (IF NOT EXISTS, CREATE OR REPLACE, DROP ... IF EXISTS): a second
-- run changes nothing. Rollback: supabase/rollback/011_conflict_resolution_down.sql.
-- Checked against a throwaway database by supabase/scripts/verify_011.sh.

CREATE TABLE IF NOT EXISTS node_tombstones (
  node_id UUID PRIMARY KEY,
  -- No FK to auth.users, see above.
  user_id UUID NOT NULL,
  -- The parent at deletion time; NULL for a top-level node.
  parent_id UUID,
  deleted_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_node_tombstones_user_id ON node_tombstones(user_id);
CREATE INDEX IF NOT EXISTS idx_node_tombstones_parent_id ON node_tombstones(parent_id);

ALTER TABLE node_tombstones ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Users can view own tombstones" ON node_tombstones;
CREATE POLICY "Users can view own tombstones"
  ON node_tombstones FOR SELECT
  USING (auth.uid() = user_id);

-- Supabase's default privileges grant everything on a new public table to
-- anon and authenticated. Clients only ever read their own tombstones.
REVOKE ALL ON node_tombstones FROM PUBLIC, anon, authenticated;
GRANT SELECT ON node_tombstones TO authenticated;

-- Rules 1, 3 and 4, and the INSERT half of rule 2.
CREATE OR REPLACE FUNCTION nodes_resolve_conflicts() RETURNS trigger
LANGUAGE plpgsql
SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
DECLARE
  row_exists BOOLEAN := false;
  current_parent UUID;
  cur UUID;
  next_parent UUID;
  rescued UUID;
  visited UUID[];
  cycle_found BOOLEAN;
BEGIN
  IF TG_OP = 'INSERT' THEN
    SELECT n.parent_id INTO current_parent
    FROM nodes n
    WHERE n.id = NEW.id AND n.user_id = NEW.user_id;
    row_exists := FOUND;

    -- Rule 2: a deleted node stays deleted, whatever an old queue says.
    IF NOT row_exists AND EXISTS (
      SELECT 1 FROM node_tombstones t
      WHERE t.node_id = NEW.id AND t.user_id = NEW.user_id
    ) THEN
      RETURN NULL;
    END IF;
  ELSE
    current_parent := OLD.parent_id;
    row_exists := true;
  END IF;

  -- Rule 1: clamp, then (UPDATE only) drop a write older than the row.
  NEW.updated_at := LEAST(NEW.updated_at, now());
  IF TG_OP = 'UPDATE' THEN
    IF NEW.updated_at < LEAST(OLD.updated_at, now()) THEN
      RETURN NULL;
    END IF;
    IF NEW.parent_id IS NOT DISTINCT FROM OLD.parent_id THEN
      RETURN NEW;
    END IF;
  END IF;

  IF NEW.parent_id IS NULL THEN
    RETURN NEW;
  END IF;

  -- Rule 3: the parent is gone. Only when it has a tombstone of this user;
  -- anything else is left for nodes_guard_parent() to refuse.
  IF NOT EXISTS (
       SELECT 1 FROM nodes n
       WHERE n.id = NEW.parent_id AND n.user_id = NEW.user_id
     )
     AND EXISTS (
       SELECT 1 FROM node_tombstones t
       WHERE t.node_id = NEW.parent_id AND t.user_id = NEW.user_id
     ) THEN
    cur := NEW.parent_id;
    visited := ARRAY[cur];
    rescued := NULL;
    LOOP
      SELECT t.parent_id INTO next_parent
      FROM node_tombstones t
      WHERE t.node_id = cur AND t.user_id = NEW.user_id;
      -- The chain ends (a top-level node, or a link that is neither live nor
      -- tombstoned): no live ancestor, the node goes to the top level.
      EXIT WHEN NOT FOUND OR next_parent IS NULL;
      IF EXISTS (
        SELECT 1 FROM nodes n
        WHERE n.id = next_parent AND n.user_id = NEW.user_id
      ) THEN
        rescued := next_parent;
        EXIT;
      END IF;
      -- A loop in the tombstones, or an absurdly deep chain: give up on it.
      EXIT WHEN next_parent = ANY (visited) OR cardinality(visited) >= 10000;
      visited := visited || next_parent;
      cur := next_parent;
    END LOOP;
    NEW.parent_id := rescued;
    IF NEW.parent_id IS NULL THEN
      RETURN NEW;
    END IF;
  END IF;

  -- Rule 4: only a row that already exists can close a loop. Checked after
  -- the rescue, which may have picked an ancestor that lies under the node.
  IF row_exists THEN
    WITH RECURSIVE ancestors AS (
      SELECT n.id, n.parent_id FROM nodes n
      WHERE n.id = NEW.parent_id AND n.user_id = NEW.user_id
      UNION
      SELECT n.id, n.parent_id FROM nodes n
      JOIN ancestors a ON n.id = a.parent_id
      WHERE n.user_id = NEW.user_id
    )
    SELECT EXISTS (SELECT 1 FROM ancestors WHERE id = NEW.id) INTO cycle_found;
    IF cycle_found THEN
      NEW.parent_id := current_parent;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS nodes_conflict_resolve_trigger ON nodes;
CREATE TRIGGER nodes_conflict_resolve_trigger
  BEFORE INSERT OR UPDATE ON nodes
  FOR EACH ROW EXECUTE FUNCTION nodes_resolve_conflicts();

-- The DELETE half of rule 2. SECURITY DEFINER: clients cannot write the
-- table themselves. Fires for every row a cascade takes along as well.
CREATE OR REPLACE FUNCTION nodes_record_tombstone() RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  INSERT INTO node_tombstones (node_id, user_id, parent_id, deleted_at)
  VALUES (OLD.id, OLD.user_id, OLD.parent_id, now())
  ON CONFLICT (node_id) DO UPDATE SET
    parent_id = EXCLUDED.parent_id,
    deleted_at = EXCLUDED.deleted_at
  WHERE node_tombstones.user_id = OLD.user_id;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS nodes_record_tombstone_trigger ON nodes;
CREATE TRIGGER nodes_record_tombstone_trigger
  AFTER DELETE ON nodes
  FOR EACH ROW EXECUTE FUNCTION nodes_record_tombstone();

-- Self-heal: a node re-created under a tombstoned id while this migration was
-- rolled back is alive, so its stale tombstone goes. A no-op otherwise.
DELETE FROM node_tombstones t
USING nodes n
WHERE n.id = t.node_id AND n.user_id = t.user_id;
