/// Where the nodes deleted on the server are listed.
///
/// The server keeps a tombstone for every node it deleted, cascaded children
/// included (migration 011). A client reads them to lay its still-pending
/// writes over a fresh server tree with the server's own rules: a pending
/// save of a deleted node is dropped, and a node saved under a deleted parent
/// lands on that parent's nearest live ancestor (see `applyPending`).
abstract interface class NodeTombstoneSource {
  /// The current user's deleted node ids, each mapped to the parent it had
  /// when it was deleted (null for a top-level node).
  ///
  /// Empty when the server does not have the tombstone table yet. Every other
  /// failure, a network error included, is thrown: "no tombstones" must never
  /// stand in for "could not read them".
  Future<Map<String, String?>> getTombstones();
}
