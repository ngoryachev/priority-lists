import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/repositories/shared_preferences_activity_filter_repository.dart';
import 'package:priority_lists/domain/models/activity_event.dart';
import 'package:shared_preferences/shared_preferences.dart';

const key = SharedPreferencesActivityFilterRepository.key;

void main() {
  group('SharedPreferencesActivityFilterRepository', () {
    test('nothing stored hides nothing', () async {
      SharedPreferences.setMockInitialValues({});
      expect(
        await SharedPreferencesActivityFilterRepository().loadHidden(),
        isEmpty,
      );
    });

    test('round-trips the hidden types', () async {
      SharedPreferences.setMockInitialValues({});
      final repository = SharedPreferencesActivityFilterRepository();

      await repository.saveHidden({
        ActivityAction.prioritized,
        ActivityAction.moved,
      });

      expect(await repository.loadHidden(), {
        ActivityAction.prioritized,
        ActivityAction.moved,
      });
    });

    test('stores the names as a JSON list', () async {
      SharedPreferences.setMockInitialValues({});
      await SharedPreferencesActivityFilterRepository().saveHidden({
        ActivityAction.moved,
        ActivityAction.prioritized,
      });

      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString(key), '["prioritized","moved"]');
    });

    test('the second save replaces the first, and empty clears it', () async {
      SharedPreferences.setMockInitialValues({});
      final repository = SharedPreferencesActivityFilterRepository();

      await repository.saveHidden({ActivityAction.prioritized});
      await repository.saveHidden({ActivityAction.deleted});
      expect(await repository.loadHidden(), {ActivityAction.deleted});

      await repository.saveHidden({});
      expect(await repository.loadHidden(), isEmpty);
    });

    test('broken JSON hides nothing', () async {
      SharedPreferences.setMockInitialValues({key: '["prioritized"'});
      expect(
        await SharedPreferencesActivityFilterRepository().loadHidden(),
        isEmpty,
      );
    });

    test('a JSON value that is not a list hides nothing', () async {
      for (final raw in ['{"a":1}', '42', '"prioritized"', 'null']) {
        SharedPreferences.setMockInitialValues({key: raw});
        expect(
          await SharedPreferencesActivityFilterRepository().loadHidden(),
          isEmpty,
          reason: raw,
        );
      }
    });

    test('a value of another type under the key hides nothing', () async {
      SharedPreferences.setMockInitialValues({key: 7});
      expect(
        await SharedPreferencesActivityFilterRepository().loadHidden(),
        isEmpty,
      );
    });

    test('items that are not strings are skipped', () async {
      SharedPreferences.setMockInitialValues({
        key: '[1, null, {"x": "moved"}, "prioritized"]',
      });
      expect(await SharedPreferencesActivityFilterRepository().loadHidden(), {
        ActivityAction.prioritized,
      });
    });

    test('unknown names are ignored, so new types start visible', () async {
      SharedPreferences.setMockInitialValues({
        key: '["prioritized","teleported"]',
      });
      expect(await SharedPreferencesActivityFilterRepository().loadHidden(), {
        ActivityAction.prioritized,
      });
    });

    test('a storage that cannot be opened hides nothing', () async {
      final repository = SharedPreferencesActivityFilterRepository(
        prefs: () async => throw Exception('no storage'),
      );
      expect(await repository.loadHidden(), isEmpty);
    });
  });
}
