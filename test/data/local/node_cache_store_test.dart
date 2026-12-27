import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/local/node_cache_store.dart';
import 'package:sembast/sembast_io.dart';
import 'package:sembast/sembast_memory.dart';

import '../../support/node_cache_fakes.dart';

void main() {
  late Database db;
  late NodeCacheStore store;
  var dbCount = 0;

  setUp(() async {
    db = await databaseFactoryMemory.openDatabase('cache_${dbCount++}.db');
    store = NodeCacheStore(db);
  });

  tearDown(() => db.close());

  Map<String, String> titles(Iterable<dynamic> nodes) => {
        for (final n in nodes) n.id as String: n.title as String,
      };

  test('every field survives the round trip', () async {
    final original = fullNode();
    await store.replaceAll('alice', [original]);

    final loaded = (await store.load('alice')).single;
    expect(loaded.id, original.id);
    expect(loaded.parentId, original.parentId);
    expect(loaded.title, original.title);
    expect(loaded.description, original.description);
    expect(loaded.priority, original.priority);
    expect(loaded.position, original.position);
    expect(loaded.colorPreset, original.colorPreset);
    expect(loaded.mark, original.mark);
    expect(loaded.unfocused, original.unfocused);
    expect(loaded.createdAt, original.createdAt);
    expect(loaded.updatedAt, original.updatedAt);
  });

  test('an empty cache loads as an empty list', () async {
    expect(await store.load('nobody'), isEmpty);
  });

  test('each user has a tree of their own', () async {
    await store.replaceAll('alice', [node('a1'), node('a2')]);
    await store.replaceAll('bob', [node('b1')]);
    await store.putAll('bob', [node('b2')]);
    await store.deleteSubtree('bob', 'a1');

    expect(titles(await store.load('alice')).keys, unorderedEquals(['a1', 'a2']));
    expect(titles(await store.load('bob')).keys, unorderedEquals(['b1', 'b2']));
  });

  test('replaceAll drops nodes missing from the new list and reports changes',
      () async {
    await store.replaceAll('alice', [node('keep'), node('gone')]);

    final changed =
        await store.replaceAll('alice', [node('keep', title: 'renamed')]);

    expect(changed, isTrue);
    expect(titles(await store.load('alice')), {'keep': 'renamed'});
    expect(
      await store.replaceAll('alice', [node('keep', title: 'renamed')]),
      isFalse,
      reason: 'the same list again changes nothing',
    );
  });

  test('replaceAll writes nothing when its guard says no', () async {
    await store.replaceAll('alice', [node('old')]);

    final changed =
        await store.replaceAll('alice', [node('new')], onlyIf: () => false);

    expect(changed, isFalse);
    expect(titles(await store.load('alice')).keys, ['old']);
  });

  test('putAll inserts and overwrites without touching other nodes', () async {
    await store.replaceAll('alice', [node('a'), node('b')]);

    await store.putAll('alice', [node('b', title: 'B'), node('c')]);

    expect(titles(await store.load('alice')), {'a': 'a', 'b': 'B', 'c': 'c'});
  });

  test('deleteSubtree removes the node and everything under it', () async {
    await store.replaceAll('alice', [
      node('root'),
      node('child', parentId: 'root'),
      node('grandchild', parentId: 'child'),
      node('sibling'),
    ]);

    await store.deleteSubtree('alice', 'root');

    expect(titles(await store.load('alice')).keys, ['sibling']);
  });

  test('the cache survives closing and reopening its file', () async {
    final dir = await Directory.systemTemp.createTemp('node_cache_store_test');
    addTearDown(() => dir.delete(recursive: true));
    final path = '${dir.path}/cache.db';

    final first = await databaseFactoryIo.openDatabase(path);
    await NodeCacheStore(first).replaceAll('alice', [node('a'), node('b')]);
    await NodeCacheStore(first).deleteSubtree('alice', 'b');
    await first.close();

    final second = await databaseFactoryIo.openDatabase(path);
    addTearDown(second.close);
    expect(titles(await NodeCacheStore(second).load('alice')).keys, ['a']);
  });
}
