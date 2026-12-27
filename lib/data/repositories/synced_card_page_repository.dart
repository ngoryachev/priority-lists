import '../../domain/repositories/card_page_repository.dart';

/// The card pages on the server, with this device's copy as a fallback — the
/// same arrangement as `SyncedLastNodeRepository`.
///
/// The server's answer wins and is mirrored into [local]. [local] answers when
/// the server fails, takes longer than [remoteTimeout] (offline with an
/// expired token, gotrue spends seconds retrying the refresh before a request
/// even starts), or has never stored anything.
class SyncedCardPageRepository implements CardPageRepository {
  final CardPageRepository remote;
  final CardPageRepository local;
  final Duration remoteTimeout;

  SyncedCardPageRepository({
    required this.remote,
    required this.local,
    this.remoteTimeout = const Duration(seconds: 3),
  });

  @override
  Future<Map<String, String>?> load() async {
    try {
      final pages = await remote.load().timeout(remoteTimeout);
      if (pages != null) {
        try {
          await local.save(pages);
        } catch (_) {
          // The copy is best-effort; the answer is still the server's.
        }
        return pages;
      }
    } catch (_) {
      // Fall through to the local copy.
    }
    return local.load();
  }

  /// Both are written; the local write goes first so a failing server does not
  /// cost the device its own copy. The server's failure is still reported.
  @override
  Future<void> save(Map<String, String> pages) async {
    await local.save(pages);
    await remote.save(pages);
  }
}
