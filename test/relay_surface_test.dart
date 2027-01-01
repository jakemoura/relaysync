import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openstrap_edge/app.dart';
import 'package:openstrap_edge/data/local_repository.dart';
import 'package:openstrap_edge/models/payloads.dart';
import 'package:openstrap_edge/notify/notification_event.dart';
import 'package:openstrap_edge/notify/notification_prefs.dart';
import 'package:openstrap_edge/notify/notification_service.dart';
import 'package:openstrap_edge/notify/tap_router.dart';
import 'package:openstrap_edge/state/prefs.dart';
import 'package:openstrap_edge/state/app_state.dart';
import 'package:openstrap_edge/state/vitals_only.dart';
import 'package:openstrap_edge/ui2/profile/alarm.dart';
import 'package:openstrap_edge/ui2/app_shell.dart';
import 'package:openstrap_edge/widget/widget_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _OlderSnapshot extends LocalRepository {
  @override
  Future<Map<String, dynamic>> getToday() async => {
    'daily': {'readiness': 74, 'strain': 12.4, 'resting_hr': 53},
    'coach': {'summary': 'old coaching'},
    'hrv': {'rmssd': 47},
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'a complete profile write must not dismiss a pending optional Health step',
    () {
      AppRoute resolve(
        AppRoute raw, {
        bool seen = false,
        bool onboarded = false,
      }) => resolveRoute(
        raw,
        pairingSkipped: false,
        profileSeen: seen,
        onboarded: onboarded,
        profileInProgress: true,
      );
      expect(resolve(AppRoute.shell), AppRoute.profile);
      expect(resolve(AppRoute.shell, seen: true), AppRoute.shell);
      expect(resolve(AppRoute.shell, onboarded: true), AppRoute.shell);
      expect(resolve(AppRoute.failed), AppRoute.failed);
      expect(resolve(AppRoute.welcome), AppRoute.welcome);
    },
  );

  test('a previously selected workout tab cannot reopen on upgrade', () async {
    SharedPreferences.setMockInitialValues({
      Prefs.shellTabV2: ShellDomain.activity.index,
      Prefs.shellTab: 4,
    });
    await Prefs.reload();
    expect(restoredShellTab(), ShellDomain.today);
    expect(Prefs.getInt(Prefs.shellTabV2, -1), ShellDomain.activity.index);
  });

  test(
    'a restored scored day republishes facts, not coach or scores',
    () async {
      SharedPreferences.setMockInitialValues({Prefs.vitalsOnly: false});
      await Prefs.reload();
      VitalsOnlyMode.instance.reloaded();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final written = <String, Object?>{
        'ring_strain_value': '12.4',
        'ring_recovery_value': '74',
        'coach_line': 'old coaching',
        'pending_route': '/ai/morning?id=old',
      };
      messenger.setMockMethodCallHandler(
        const MethodChannel('openstrap/ios_config'),
        (call) async =>
            call.method == 'appGroupIdentifier' ? 'group.test' : null,
      );
      messenger.setMockMethodCallHandler(const MethodChannel('home_widget'), (
        call,
      ) async {
        if (call.method == 'getWidgetData') {
          final args = call.arguments as Map;
          return written[args['id']] ?? args['defaultValue'];
        }
        if (call.method == 'saveWidgetData') {
          final args = call.arguments as Map;
          written[args['id'] as String] = args['data'];
        }
        return true;
      });
      final app = AppState.forTesting()..repo = _OlderSnapshot();
      addTearDown(app.dispose);
      final stored = TodayData.fromJson(await app.repo!.getToday());
      await WidgetService.push(
        stored,
        vitalsOnly: await VitalsOnlyMode.stored(),
      );
      await app.checkPendingSiriRoute();
      expect(written['pending_route'], '');
      expect(app.screenRequest.value, isNull);
      expect(screenForRoute('/ai/morning?id=old'), isNull);
      expect(written['ring_recovery_value'], '');
      expect(written['ring_strain_value'], '');
      written['pending_route'] = kRouteAlarm;
      await app.checkPendingSiriRoute();
      expect(app.screenRequest.value, kRouteAlarm);
      expect(screenForRoute(app.screenRequest.value!), isA<AlarmScreen>());
      expect(written['pending_route'], '');
      await WidgetService.refresh(app.repo);
      // Even a direct push with a stale cached flag must respect the product.
      await WidgetService.push(stored, vitalsOnly: false);
      expect(written['ring_recovery_value'], '');
      expect(written['ring_strain_value'], '');
      expect(written['vitals_only'], isTrue);
      expect(written['readiness'], -1);
      expect(written['strain'], -1.0);
      expect(written['coach_line'], '');
      expect(written['hrv'], 47);
      expect(written['rhr'], 53);
    },
  );

  test(
    'old notification and shortcut destinations cannot open hidden screens',
    () {
      for (final route in [
        kRouteAiMorning,
        kRouteAiEvening,
        kRouteBreathing,
        kRouteJournalCompose,
        kRouteWater,
        kRouteMeds,
        kRouteHabits,
        kRouteRecap,
        workoutSuggestionRoute('old'),
        activitySuggestionRoute('old', 'nap'),
        '/workouts',
        '/fitness-age',
        '/plans',
        '/cycle',
        '/goals',
      ]) {
        expect(screenForRoute(route), isNull, reason: route);
      }
      expect(screenForRoute(kRouteAlarm), isA<AlarmScreen>());
    },
  );

  test(
    'restored score and reminder preferences cannot override RelaySync',
    () async {
      SharedPreferences.setMockInitialValues({
        Prefs.vitalsOnly: false,
        'notif_recovery': true,
        'notif_reminders': true,
      });
      await Prefs.reload();
      VitalsOnlyMode.instance.reloaded();
      expect(VitalsOnlyMode.instance.on, isTrue);
      expect(await VitalsOnlyMode.stored(), isTrue);
      final prefs = await NotificationPrefs.load();
      bool fires(
        NotifCategory category,
        String route, [
        NotifPriority priority = NotifPriority.normal,
      ]) => prefs.shouldFireOs(
        NotificationEvent(
          dedupeKey: 'test',
          category: category,
          priority: priority,
          title: 'fixture',
          body: '',
          date: '2026-01-01',
          route: route,
        ),
        720,
      );
      expect(fires(NotifCategory.recovery, kRouteRecovery), isFalse);
      expect(fires(NotifCategory.reminders, kRouteSteps), isFalse);
      expect(fires(NotifCategory.reminders, kRouteWorkoutIdle), isFalse);
      expect(fires(NotifCategory.device, '/today'), isTrue);
      expect(
        fires(NotifCategory.reminders, kRouteAlarm, NotifPriority.critical),
        isTrue,
      );
      expect(
        (await SharedPreferences.getInstance()).getBool(Prefs.vitalsOnly),
        isFalse,
      );
    },
  );

  test('only the alarm safety slot can be armed after upgrade', () {
    for (final id in [
      NotificationService.idMorningBrief,
      NotificationService.idEveningBrief,
      NotificationService.idWeeklyRecap,
      NotificationService.idJournalLog,
      NotificationService.idStillness,
      NotificationService.idWaterBase,
      NotificationService.idMedsBase,
      NotificationService.idHabitsBase,
    ]) {
      expect(NotificationService.maySchedule(id), isFalse, reason: '$id');
    }
    expect(
      NotificationService.maySchedule(NotificationService.idAlarmNightCheck),
      isTrue,
    );
  });

  testWidgets(
    'upgrade removes stale prompts but keeps alarms and other slots',
    (t) async {
      IOSFlutterLocalNotificationsPlugin.registerWith();
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('flutter_timezone'),
        (call) async => 'UTC',
      );
      final retired = {
        NotificationService.idMorningBrief,
        NotificationService.idEveningBrief,
        NotificationService.idJournalLog,
        NotificationService.idWeeklyRecap,
        NotificationService.idWaterBase + 1,
        NotificationService.idMedsBase,
        NotificationService.idHabitsBase,
      };
      final pending = {
        ...retired,
        NotificationService.idAlarmNightCheck,
        NotificationService.idLowBattery,
        9001,
      };
      final cancelled = <int>[];
      t.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('dexterous.com/flutter/local_notifications'),
        (call) async {
          switch (call.method) {
            case 'initialize':
              return true;
            case 'pendingNotificationRequests':
              return [
                for (final id in pending) {'id': id},
              ];
            case 'cancel':
              cancelled.add(call.arguments as int);
              pending.remove(call.arguments);
              return null;
            default:
              fail('unexpected OS action ${call.method}');
          }
        },
      );
      await NotificationService.instance.init();
      await t.pump();
      expect(cancelled, unorderedEquals(retired));
      expect(pending, {
        NotificationService.idAlarmNightCheck,
        NotificationService.idLowBattery,
        9001,
      });
      await NotificationService.instance.cancelRetiredPrompts();
      expect(cancelled.length, retired.length);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );
}
