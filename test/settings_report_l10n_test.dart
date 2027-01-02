import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// gen-l10n fills a key a locale lacks from the English template without a
/// warning, so a missing key shows up as English text inside an otherwise
/// translated screen. These are the Settings group headers, the whole
/// Report-an-issue screen and the onboarding strings that were English in
/// every locale except Russian.
void main() {
  const locales = ['de', 'es', 'fr', 'hi', 'it', 'pt', 'ru', 'th', 'zh'];

  Map<String, dynamic> arb(String locale) =>
      jsonDecode(File('lib/l10n/app_$locale.arb').readAsStringSync())
          as Map<String, dynamic>;

  bool covered(String k) =>
      k.startsWith('report') ||
      k.startsWith('settingsGroup') ||
      k.startsWith('settingsReportIssue') ||
      k.startsWith('relayFeedback') ||
      k.startsWith('settingsZoneAlert') ||
      k.startsWith('settingsAlarm') ||
      k == 'settingsCycleTrackingRowSubHealth' ||
      k == 'profileSetupCycleSub' ||
      k == 'supplementUnreadableField' ||
      k == 'supplementUnreadableFields' ||
      k == 'presentationHeightCm' ||
      k == 'presentationHeightIn' ||
      k == 'presentationWeightLb';

  Set<String> placeholders(String s) =>
      RegExp(r'\{(\w+)\}').allMatches(s).map((m) => m[1]!).toSet();

  final en = arb('en');
  final keys = en.keys.where((k) => !k.startsWith('@') && covered(k)).toList();

  test(
    'feedback allows both external handlers and rules out health uploads',
    () {
      const phrases = {
        'en': ['browser or app', 'without sending health data'],
        'de': ['Browser oder in einer App', 'ohne Daten zu deiner Gesundheit'],
        'es': ['navegador o una app', 'sin enviar datos de salud'],
        'fr': ['navigateur ou une app', 'sans envoyer de données de santé'],
        'hi': ['ब्राउज़र या ऐप', 'सेहत से जुड़ा कोई डेटा नहीं भेजा जाता'],
        'it': ['browser o in un’app', 'senza inviare dati sanitari'],
        'pt': ['navegador ou app', 'sem enviar dados de saúde'],
        'ru': ['браузере или приложении', 'без отправки данных о здоровье'],
        'th': ['เบราว์เซอร์หรือแอป', 'โดยไม่ส่งข้อมูลสุขภาพ'],
        'zh': ['浏览器或应用', '不会发送健康数据'],
      };
      for (final locale in ['en', ...locales]) {
        final sub = arb(locale)['relayFeedbackSub'];
        for (final phrase in ['GitHub Issues', ...phrases[locale]!]) {
          expect(sub, contains(phrase), reason: locale);
        }
      }
    },
  );

  test('the key set under test is not empty', () {
    expect(keys, contains('reportNavTitle'));
    expect(keys, contains('settingsGroupApp'));
    for (final key in [
      'settingsGroupFeedback',
      'settingsReportIssueRowTitle',
      'relayFeedbackSub',
      'relayFeedbackOpenFailed',
    ]) {
      expect(keys, contains(key));
      expect(en[key], isNotEmpty);
    }
  });

  // Values that are the same word as English in that language, on purpose.
  const sameOnPurpose = {
    'de:settingsGroupApp',
    'de:settingsGroupFeedback',
    'de:settingsZoneAlertTargetRowValue',
    'es:settingsGroupApp',
    'es:settingsGroupGeneral',
    'fr:settingsGroupApp',
    'fr:settingsGroupNotifications',
    'fr:settingsZoneAlertTargetRowValue',
    'it:settingsGroupApp',
    'it:settingsGroupFeedback',
    'it:settingsGroupPrivacy',
    'pt:settingsGroupApp',
  };

  for (final locale in locales) {
    test('$locale translates settings, report and onboarding strings', () {
      final l = arb(locale);
      final missing = keys.where((k) => !l.containsKey(k)).toList();
      expect(missing, isEmpty);
      for (final k in keys) {
        expect(l[k], isNotEmpty, reason: '$locale $k');
        expect(
          placeholders(l[k] as String),
          placeholders(en[k] as String),
          reason: '$locale $k',
        );
        if (!sameOnPurpose.contains('$locale:$k')) {
          expect(l[k], isNot(en[k]), reason: '$locale $k is still English');
        }
      }
    });
  }
}
