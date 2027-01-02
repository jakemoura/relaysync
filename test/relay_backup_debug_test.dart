import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart'
    show RenderParagraph, RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/l10n/app_localizations.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/units_controller.dart';
import 'package:openstrap_edge/support/issue_report.dart';
import 'package:openstrap_edge/sync/file_log.dart';
import 'package:openstrap_edge/telemetry/telemetry_service.dart';
import 'package:openstrap_edge/ui2/profile/data.dart';
import 'package:openstrap_edge/ui2/profile/profile.dart';
import 'package:openstrap_edge/ui2/profile/relay_settings.dart';
import 'package:openstrap_edge/ui2/screens/relay_home.dart';
import 'package:openstrap_edge/ui2/ui2.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import 'backup/backup_support.dart';
import 'support/bundled_fonts.dart';

Future<void> _capture(WidgetTester t, String name) async {
  const output = String.fromEnvironment('BACKUP_RENDERS');
  if (output.isEmpty) return;
  final frame = t.renderObject<RenderRepaintBoundary>(
    find.byKey(const Key('capture')),
  );
  await t.runAsync(() async {
    final image = await frame.toImage(pixelRatio: 2);
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    await File('$output/$name.png').writeAsBytes(png!.buffer.asUint8List());
    image.dispose();
  });
}

Future<void> _waitFor(WidgetTester t, bool Function() ready) async {
  for (var i = 0; i < 400 && !ready(); i++) {
    await t.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await t.pump(const Duration(milliseconds: 16));
  }
  expect(ready(), isTrue);
  await t.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final ios = TargetPlatformVariant.only(TargetPlatform.iOS);
  late BackupEnv env;
  late AppState app;
  setUpAll(() async {
    await loadFonts();
    env = await BackupEnv.create('relay_backup_debug.db');
    await env.seedData();
    await File((await FileLog.path())!).writeAsString(
      'synthetic sync serial=TEST-STRAP optical=123 temperature=31.5',
    );
  });
  tearDownAll(() => env.dispose());
  setUp(() async {
    await Prefs.reload();
    app = AppState.forTesting()
      ..initialized = true
      ..deviceId = 'test-install';
    final telemetry = TelemetryService.instance;
    expect(telemetry.enabled, isFalse);
    telemetry.record(kind: 'error', message: 'synthetic local event');
  });
  tearDown(() {
    debugReportStorageStep = null;
    TelemetryService.instance.debugResetOutbox();
    app.dispose();
  });

  Future<AppLocalizations> open(
    WidgetTester t,
    String lang, {
    Future<ShareResult> Function(File, Rect)? share,
  }) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(320, 568);
    t.view.padding = const FakeViewPadding(top: 20, bottom: 16);
    t.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(t.view.reset);
    addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
    await t.pumpWidget(
      RepaintBoundary(
        key: const Key('capture'),
        child: MultiProvider(
          providers: [
            ChangeNotifierProvider.value(value: app),
            ChangeNotifierProvider(
              create: (_) => UnitsController.seed(UnitSystem.metric),
            ),
          ],
          child: MaterialApp(
            debugShowCheckedModeBanner: false,
            locale: Locale(lang),
            theme: buildTheme(
              lang == 'de' ? Brightness.light : Brightness.dark,
            ),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: share == null
                ? const RelayHome()
                : DataScreen(section: DataSection.backup, shareLogs: share),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    if (share == null) {
      t.state<RelayHomeState>(find.byType(RelayHome)).showSettings();
      await t.pumpAndSettle();
      final row = find.text('Backup & Debug');
      await t.scrollUntilVisible(
        row,
        180,
        scrollable: find
            .descendant(
              of: find.byType(RelaySettings),
              matching: find.byType(Scrollable),
            )
            .first,
      );
      await Scrollable.ensureVisible(t.element(row), alignment: .45);
      await t.pumpAndSettle();
      await _capture(t, 'settings-en');
      await t.tap(row);
      await t.pumpAndSettle();
    }
    final screen = find.byType(DataScreen);
    expect(t.widget<DataScreen>(screen).section, DataSection.backup);
    final l = AppLocalizations.of(t.element(screen))!;
    final title = find.widgetWithText(NavBar, l.relayBackupDebug);
    expect(title, findsOneWidget);
    expect(
      t
          .renderObject<RenderParagraph>(find.text(l.relayBackupDebug))
          .didExceedMaxLines,
      isFalse,
    );
    final action = find.text(l.relayCollectLogs);
    await t.scrollUntilVisible(
      action,
      160,
      scrollable: find.byType(Scrollable).first,
    );
    await Scrollable.ensureVisible(t.element(find.text(l.relayDiagnostics)));
    await t.pumpAndSettle();
    final node = find.semantics.byLabel(
      '${l.relayCollectLogs}. ${l.relayCollectLogsSub}',
    );
    expect(node, findsOneWidget);
    expect(
      node.evaluate().single.getSemanticsData().hasAction(
        ui.SemanticsAction.tap,
      ),
      isTrue,
    );
    expect(
      t.getSize(find.widgetWithText(SetRow, l.relayCollectLogs)).height,
      greaterThanOrEqualTo(44),
    );
    expect(
      t
          .renderObject<RenderParagraph>(find.text(l.relayCollectLogsSub))
          .didExceedMaxLines,
      isFalse,
    );
    return l;
  }

  void visible(WidgetTester t, String message) {
    final text = find.text(message);
    final bounds = t.getRect(text);
    expect(
      bounds.top,
      greaterThanOrEqualTo(t.getBottomLeft(find.byType(NavBar)).dy),
    );
    expect(
      bounds.bottom,
      lessThanOrEqualTo(t.getBottomLeft(find.byType(ListView)).dy),
    );
    expect(text.hitTestable(at: const Alignment(0, .95)), findsOneWidget);
    expect(t.getSemantics(text).flagsCollection.isLiveRegion, isTrue);
  }

  test(
    'local diagnostics sweep stale files without export or network access',
    () async {
      final stale = File('${env.root.path}/tmp/openstrap_report_1.zip')
        ..writeAsStringSync('old');
      stale.setLastModifiedSync(
        DateTime.now().subtract(const Duration(hours: 1)),
      );
      final steps = <ReportStorageStep>[];
      debugReportStorageStep = (step) async => steps.add(step);
      var clients = 0;
      final file = await HttpOverrides.runZoned(
        () => collectDebugLogs(app),
        createHttpClient: (_) {
          clients++;
          throw StateError('Network disabled');
        },
      );
      expect(clients, 0);
      expect(steps, [ReportStorageStep.zip]);
      expect(stale.existsSync(), isFalse);
      expect(file.parent.path, stale.parent.path);
      checkArchive(file);
    },
  );

  Future<void> respond(WidgetTester t, String label) async {
    await t.pumpAndSettle();
    final button = find.widgetWithText(BigButton, label);
    await Scrollable.ensureVisible(t.element(button), alignment: .5);
    await t.pumpAndSettle();
    expect(button.hitTestable(), findsOneWidget);
    expect(t.getRect(button).bottom, lessThanOrEqualTo(552));
    t.semantics.tap(find.semantics.byLabel(label));
    await t.pumpAndSettle();
  }

  Future<void> shareFromSettings(WidgetTester t) async {
    final calls = <MethodCall>[];
    const channel = MethodChannel('dev.fluttercommunity.plus/share');
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
      call,
    ) async {
      calls.add(call);
      return 'synthetic';
    });
    var clients = 0;
    final l = await open(t, 'en');
    await HttpOverrides.runZoned(
      () async {
        await t.tap(find.text('Collect logs'));
        await respond(t, l.dataExportShare);
        await _waitFor(
          t,
          () => find.text(l.dataFilesShared(1)).evaluate().isNotEmpty,
        );
      },
      createHttpClient: (_) {
        clients++;
        throw StateError('Network disabled');
      },
    );
    expect(clients, 0);
    expect(calls.single.method, 'shareFiles');
    final args = calls.single.arguments as Map;
    expect(args['originWidth'], greaterThan(0));
    expect(args['originHeight'], greaterThan(0));
    checkArchive(File((args['paths'] as List).single as String));
    visible(t, l.dataFilesShared(1));
    await t.pumpWidget(const SizedBox.shrink());
  }

  Future<void> checkRecovery(WidgetTester t, String lang) async {
    final gate = Completer<ShareResult>();
    final files = <File>[];
    final l = await open(
      t,
      lang,
      share: (zip, origin) async {
        files.add(zip);
        return switch (files.length) {
          1 => gate.future,
          2 => throw StateError('private-path'),
          3 => const ShareResult('', ShareResultStatus.dismissed),
          _ => const ShareResult('saved', ShareResultStatus.success),
        };
      },
    );
    final action = find.text(l.relayCollectLogs);
    final failure = find.text(l.relayCollectLogsFailed);
    final success = find.text(l.dataFilesShared(1));
    SetRow row(String text) =>
        t.widget<SetRow>(find.widgetWithText(SetRow, text));
    await _capture(t, 'collect-$lang');
    final original = row(l.relayCollectLogs).onTap!;
    final steps = <ReportStorageStep>[];
    debugReportStorageStep = (step) async => steps.add(step);
    await t.tap(action);
    original();
    await t.pumpAndSettle();
    final paragraphs = [
      l.relayLogsPrivacyTitle,
      l.relayLogsContents,
      l.relayLogsSensitive,
      l.relayLogsSharing,
    ];
    for (final (index, copy) in paragraphs.indexed) {
      final text = find.text(copy);
      if (index > 0) {
        await Scrollable.ensureVisible(t.element(text), alignment: .5);
        await t.pumpAndSettle();
      }
      expect(t.getRect(text).top, greaterThanOrEqualTo(20));
      expect(t.getRect(text).bottom, lessThanOrEqualTo(552));
      expect(t.renderObject<RenderParagraph>(text).didExceedMaxLines, isFalse);
      expect(text.hitTestable(), findsOneWidget);
      expect(find.semantics.byLabel(copy), findsOneWidget);
      expect(
        t.getBottomLeft(text).dy,
        lessThan(t.getTopLeft(find.text(l.dataExportShare)).dy),
      );
      if (index > 0) await _capture(t, 'disclosure-$lang-$index');
    }
    await Scrollable.ensureVisible(t.element(find.text(l.actionCancel)));
    await t.pumpAndSettle();
    await _capture(t, 'disclosure-$lang-4');
    await respond(t, l.actionCancel);
    expect(steps, isEmpty);
    expect(files, isEmpty);
    expect(failure, findsNothing);
    expect(success, findsNothing);
    await t.tap(action);
    await respond(t, l.dataExportShare);
    await _waitFor(t, () => files.isNotEmpty);
    expect(steps, [ReportStorageStep.zip]);
    debugReportStorageStep = null;
    expect(row(l.relayCollectLogs).onTap, isNull);
    await t.scrollUntilVisible(
      find.text(l.dataBackUpNow),
      -100,
      scrollable: find.byType(Scrollable).first,
    );
    await t.pumpAndSettle();
    expect(row(l.dataBackUpNow).onTap, isNull);
    checkArchive(files.single);
    gate.complete(ShareResult.unavailable);
    await t.pumpAndSettle();
    visible(t, l.relayCollectLogsFailed);
    await _capture(t, 'failure-$lang');
    expect(row(l.relayCollectLogs).onTap, isNotNull);
    Future<void> retry() async {
      expect(action.hitTestable(), findsOneWidget);
      t.semantics.tap(
        find.semantics.byLabel(
          '${l.relayCollectLogs}. ${l.relayCollectLogsSub}',
        ),
      );
      await respond(t, l.dataExportShare);
      await _waitFor(t, () => row(l.relayCollectLogs).onTap != null);
    }

    await retry();
    visible(t, l.relayCollectLogsFailed);
    expect(find.textContaining('private-path'), findsNothing);
    await retry();
    expect(failure, findsNothing);
    expect(success, findsNothing);
    debugReportStorageStep = (step) async =>
        throw const FileSystemException('private-path');
    await retry();
    visible(t, l.relayCollectLogsFailed);
    expect(files, hasLength(3));
    debugReportStorageStep = null;
    await retry();
    expect(failure, findsNothing);
    visible(t, l.dataFilesShared(1));
    expect(files, hasLength(4));
    expect(files.where((f) => f.existsSync()), orderedEquals(files.skip(2)));
    await _capture(t, 'success-$lang');
    await t.pumpWidget(const SizedBox.shrink());
  }

  // The storage gate chains writes on one process-wide Future. Keep the
  // real ZIP operations together so no write awaits a discarded test clock.
  testWidgets(
    'Backup & Debug discloses ZIP contents before consent, locks storage and recovers at 200% in EN and DE',
    (t) async {
      await shareFromSettings(t);
      await checkRecovery(t, 'en');
      await checkRecovery(t, 'de');
    },
    variant: ios,
  );
}

void checkArchive(File file) {
  final zip = ZipDecoder().decodeBytes(file.readAsBytesSync());
  final names = zip.files.map((f) => f.name);
  expect(
    names,
    unorderedEquals([
      'logs/sync.log',
      'meta.json',
      'device.json',
      'state.json',
      'manifest.json',
      'logs/telemetry.json',
      'user.txt',
    ]),
  );
  String read(String path) => utf8.decode(zip.findFile(path)!.content);
  expect(
    read('logs/sync.log'),
    contains('serial=TEST-STRAP optical=123 temperature=31.5'),
  );
  expect(jsonDecode(read('meta.json'))['installId'], 'test-install');
  expect(read('logs/telemetry.json'), contains('synthetic local event'));
  final manifest = jsonDecode(read('manifest.json')) as Map;
  expect(
    (manifest['files'] as List).map((item) => item['path']),
    unorderedEquals(names),
  );
  expect(manifest.containsKey('rawDays'), isFalse);
}
