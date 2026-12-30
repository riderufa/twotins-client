import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:messenger/api/api_client.dart';
import 'package:messenger/l10n/strings.dart';
import 'package:messenger/l10n/strings_en.dart';
import 'package:messenger/l10n/strings_ru.dart';
import 'package:messenger/storage/app_db.dart';
import 'package:messenger/ui/error_text.dart';

void main() {
  Locale resolve(List<Locale>? preferred) =>
      S.resolve(preferred, S.supportedLocales);

  test('English is the default, Russian only when preferred', () {
    expect(resolve(null), const Locale('en'));
    expect(resolve(const [Locale('de')]), const Locale('en'));
    expect(resolve(const [Locale('ru', 'RU')]), const Locale('ru'));
    expect(resolve(const [Locale('de'), Locale('ru')]), const Locale('ru'));
    expect(resolve(const [Locale('en', 'GB'), Locale('ru')]),
        const Locale('en'));
  });

  test('Russian minute plurals', () {
    const s = StringsRu();
    String r(int min) => s.errRateLimited(Duration(minutes: min));
    expect(r(1), contains('минуту'));
    expect(r(2), endsWith('2 минуты.'));
    expect(r(5), endsWith('5 минут.'));
    expect(r(11), endsWith('11 минут.'));
    expect(r(21), endsWith('21 минуту.'));
    expect(r(22), endsWith('22 минуты.'));
  });

  test('client_update_required asks to update the app', () {
    final e = ApiException(426, 'client_update_required');
    expect(errorText(const StringsEn(), e), contains('no longer supported'));
    expect(errorText(const StringsRu(), e), contains('больше не поддерживается'));
  });

  test('database version and migration errors never advise deleting or reinstalling',
      () {
    const newer = UnsupportedDbVersion(found: 10, expected: 1);
    final failed = DbMigrationFailed(
      fromVersion: 1,
      toVersion: 2,
      failedVersion: 2,
      cause: StateError('boom'),
    );

    final newerEn = errorText(const StringsEn(), newer)!;
    final newerRu = errorText(const StringsRu(), newer)!;
    final failedEn = errorText(const StringsEn(), failed)!;
    final failedRu = errorText(const StringsRu(), failed)!;

    expect(newerEn.toLowerCase(), contains('update the app'));
    expect(newerEn.toLowerCase(), contains('safe'));
    expect(newerRu.toLowerCase(), contains('обновите приложение'));
    expect(newerRu.toLowerCase(), contains('сообщения на месте'));

    expect(failedEn.toLowerCase(), contains('restart the app'));
    expect(failedEn.toLowerCase(), contains('support'));
    expect(failedEn.toLowerCase(), contains('do not uninstall'));
    expect(failedRu.toLowerCase(), contains('перезапустите приложение'));
    expect(failedRu.toLowerCase(), contains('поддержку'));
    expect(failedRu.toLowerCase(), contains('не удаляйте приложение'));

    for (final text in [newerEn, failedEn]) {
      final lower = text.toLowerCase();
      expect(lower, isNot(contains('delete the database')));
      expect(lower, isNot(contains('reinstall')));
    }
    for (final text in [newerRu, failedRu]) {
      final lower = text.toLowerCase();
      expect(lower, isNot(contains('удалите базу')));
      expect(lower, isNot(contains('переустановите')));
    }
  });
}
