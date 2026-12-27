import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/repositories/synced_card_page_repository.dart';
import 'package:priority_lists/domain/repositories/card_page_repository.dart';

class _Memory implements CardPageRepository {
  Map<String, String>? pages;
  _Memory([this.pages]);

  @override
  Future<Map<String, String>?> load() async => pages;

  @override
  Future<void> save(Map<String, String> pages) async => this.pages = pages;
}

class _Failing implements CardPageRepository {
  @override
  Future<Map<String, String>?> load() => throw StateError('offline');

  @override
  Future<void> save(Map<String, String> pages) => throw StateError('offline');
}

class _Hanging implements CardPageRepository {
  @override
  Future<Map<String, String>?> load() => Completer<Map<String, String>?>().future;

  @override
  Future<void> save(Map<String, String> pages) =>
      Completer<void>().future;
}

void main() {
  test("the server's pages win and are copied to the device", () async {
    final local = _Memory({'a': 'old'});
    final repo = SyncedCardPageRepository(
      remote: _Memory({'a': 'new'}),
      local: local,
    );

    expect(await repo.load(), {'a': 'new'});
    expect(local.pages, {'a': 'new'});
  });

  test('a server that cannot be read falls back to the device', () async {
    final repo = SyncedCardPageRepository(
      remote: _Failing(),
      local: _Memory({'a': 'here'}),
    );

    expect(await repo.load(), {'a': 'here'});
  });

  test('a server that never stored anything falls back to the device',
      () async {
    final repo = SyncedCardPageRepository(
      remote: _Memory(),
      local: _Memory({'a': 'here'}),
    );

    expect(await repo.load(), {'a': 'here'});
  });

  test('a server slower than the timeout falls back to the device',
      () async {
    final repo = SyncedCardPageRepository(
      remote: _Hanging(),
      local: _Memory({'a': 'here'}),
      remoteTimeout: const Duration(milliseconds: 50),
    );

    expect(await repo.load(), {'a': 'here'});
  });

  test('a save reaches the device even when the server fails', () async {
    final local = _Memory();
    await expectLater(
      SyncedCardPageRepository(remote: _Failing(), local: local)
          .save({'a': 'a1'}),
      throwsStateError,
    );
    expect(local.pages, {'a': 'a1'});

    final remote = _Memory();
    final both = _Memory();
    await SyncedCardPageRepository(remote: remote, local: both)
        .save({'b': 'b1'});
    expect(remote.pages, {'b': 'b1'});
    expect(both.pages, {'b': 'b1'});
  });
}
