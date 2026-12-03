import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/repositories/shared_preferences_priority_filter_repository.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final key = SharedPreferencesPriorityFilterRepository.keyFor('user-1');

  group('SharedPreferencesPriorityFilterRepository', () {
    test('round-trips every level, the last save winning', () async {
      SharedPreferences.setMockInitialValues({});
      final repository = SharedPreferencesPriorityFilterRepository();
      for (final level in [1, 2, 3, 4]) {
        await repository.save('user-1', level);
        expect(await repository.load('user-1'), level);
      }
    });

    test('keeps each user apart', () async {
      SharedPreferences.setMockInitialValues({});
      final repository = SharedPreferencesPriorityFilterRepository();
      await repository.save('user-1', 1);
      expect(await repository.load('user-2'), isNull);

      await repository.save('user-2', 3);
      expect(await repository.load('user-1'), 1);
      expect(await repository.load('user-2'), 3);
    });

    test('nothing stored reads back as null', () async {
      SharedPreferences.setMockInitialValues({});
      expect(
        await SharedPreferencesPriorityFilterRepository().load('user-1'),
        isNull,
      );
    });

    for (final corrupt in <Object>['2', 2.5, true, <String>['2'], 0, 5, -1]) {
      test('a corrupt value reads back as null: $corrupt', () async {
        SharedPreferences.setMockInitialValues({key: corrupt});
        expect(
          await SharedPreferencesPriorityFilterRepository().load('user-1'),
          isNull,
        );
      });
    }
  });
}
