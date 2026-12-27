import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../data/services/sync_service.dart';

/// A small app-bar icon for the outbox: offline, syncing, or changes not yet
/// sent. Takes no room when everything is sent, or when there is no
/// [SyncService] (no local database, tests).
class SyncStatusIndicator extends StatelessWidget {
  const SyncStatusIndicator({super.key});

  @override
  Widget build(BuildContext context) {
    final sync = context.read<SyncService?>();
    if (sync == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: Listenable.merge([sync.status, sync.unsentCount]),
      builder: (context, _) {
        final unsent = sync.unsentCount.value;
        final (IconData, String)? look = switch (sync.status.value) {
          SyncStatus.synced => null,
          SyncStatus.offline => (
              Icons.cloud_off,
              'Offline — changes saved on this device',
            ),
          SyncStatus.syncing => (Icons.sync, 'Syncing…'),
          SyncStatus.unsent => (
              Icons.cloud_upload_outlined,
              'Changes not yet sent',
            ),
        };
        if (look == null) return const SizedBox.shrink();
        final (icon, message) = look;
        final tooltip = unsent > 0
            ? '$message ($unsent refused by the server)'
            : message;
        return Tooltip(
          message: tooltip,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: Icon(icon, semanticLabel: tooltip),
          ),
        );
      },
    );
  }
}
