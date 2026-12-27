import 'package:flutter_test/flutter_test.dart';
import 'package:priority_lists/data/repositories/shared_preferences_card_page_repository.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('round-trips the pages under the signed-in user', () async {
    final repo =
        SharedPreferencesCardPageRepository(currentUserId: () => 'alice');

    await repo.save({'a': 'a1', 'b': 'b2'});

    expect(await repo.load(), {'a': 'a1', 'b': 'b2'});
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getString(SharedPreferencesCardPageRepository.keyFor('alice')),
      isNotNull,
    );
  });

  test("each user reads only their own pages", () async {
    String? user = 'alice';
    final repo = SharedPreferencesCardPageRepository(currentUserId: () => user);
    await repo.save({'a': 'a1'});

    user = 'bob';
    expect(await repo.load(), isNull);
    await repo.save({'b': 'b1'});
    expect(await repo.load(), {'b': 'b1'});

    user = 'alice';
    expect(await repo.load(), {'a': 'a1'});
  });

  test('without a signed-in user nothing is read or written', () async {
    final repo = SharedPreferencesCardPageRepository(currentUserId: () => null);

    await repo.save({'a': 'a1'});

    expect(await repo.load(), isNull);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys(), isEmpty);
  });

  test('a value it cannot read back is treated as nothing stored', () async {
    SharedPreferences.setMockInitialValues({
      SharedPreferencesCardPageRepository.keyFor('alice'): 'not json',
    });
    final repo =
        SharedPreferencesCardPageRepository(currentUserId: () => 'alice');

    expect(await repo.load(), isNull);
  });
}
