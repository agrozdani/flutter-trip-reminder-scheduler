import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:trip_reminder_scheduler/src/app/app.dart';
import 'package:trip_reminder_scheduler/src/app/home_shell.dart';
import 'package:trip_reminder_scheduler/src/app/providers.dart';
import 'package:trip_reminder_scheduler/src/app/screens/trip_form_screen.dart';
import 'package:trip_reminder_scheduler/src/core/models/scheduled_reminder.dart';
import 'package:trip_reminder_scheduler/src/core/ports/notification_gateway.dart';
import 'package:trip_reminder_scheduler/src/platform/overridable_device_timezone_source.dart';
import 'package:trip_reminder_scheduler/src/platform/prefs_trip_store.dart';

import 'support/fakes.dart';

void main() {
  setUpAll(tzdata.initializeTimeZones);

  // The app over fakes, opened on the trip form with Save scrolled into view,
  // unless [scrollToSave] is false.
  Future<SharedPreferences> pumpForm(
    WidgetTester tester,
    NotificationGateway gateway, {
    Map<String, Object> stored = const {},
    bool scrollToSave = true,
  }) async {
    SharedPreferences.setMockInitialValues(stored);
    final prefs = await SharedPreferences.getInstance();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          gatewayProvider.overrideWithValue(gateway),
          registryStoreProvider.overrideWithValue(InMemoryRegistryStore()),
          deviceTimezoneSourceProvider.overrideWithValue(
            OverridableDeviceTimezoneSource(FakeDeviceTimezoneSource('UTC')),
          ),
        ],
        child: const TripReminderApp(),
      ),
    );
    await tester.pump(const Duration(seconds: 1)); // let launch recovery run

    await tester.tap(find.text('Add trip'));
    await tester.pumpAndSettle();
    if (scrollToSave) {
      await tester.ensureVisible(find.text('Save & schedule'));
      await tester.pumpAndSettle();
    }
    return prefs;
  }

  testWidgets('a double tap on Save adds the trip once and pops once', (
    tester,
  ) async {
    final prefs = await pumpForm(tester, FakeNotificationGateway());
    final save = find.text('Save & schedule');

    // The second tap lands while the first save is still awaiting the 300 ms
    // debounced reschedule.
    await tester.tap(save);
    await tester.pump(const Duration(milliseconds: 120));
    await tester.tap(save, warnIfMissed: false);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();

    expect(await PrefsTripStore(prefs).load(), hasLength(1));
    expect(
      find.byType(HomeShell),
      findsOneWidget,
      reason: 'the form popped once, back to the home shell',
    );

    // Dispose the provider graph so no timer outlives the test.
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a failed reschedule still closes the form and says so', (
    tester,
  ) async {
    final prefs = await pumpForm(tester, _RejectingGateway());

    final reported = <FlutterErrorDetails>[];
    final onError = FlutterError.onError;
    FlutterError.onError = reported.add;
    try {
      await tester.tap(find.text('Save & schedule'));
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
    } finally {
      FlutterError.onError = onError;
    }

    // The trip is persisted before the reschedule runs, so the form must not
    // sit there with Save disabled, inviting a second copy of the trip.
    expect(await PrefsTripStore(prefs).load(), hasLength(1));
    expect(find.byType(TripFormScreen), findsNothing);
    expect(find.textContaining('could not be scheduled'), findsOneWidget);
    expect(reported.single.exception, isA<PlatformException>());

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('Back waits for a save in flight instead of racing it', (
    tester,
  ) async {
    final prefs = await pumpForm(tester, FakeNotificationGateway());

    // Back lands while the save is awaiting the debounced reschedule. Were the
    // form to start closing now, the save's own pop a moment later would take
    // the home shell with it. It's the system Back (Android's button or
    // gesture): the app bar's can't be tapped while the form saves.
    await tester.tap(find.text('Save & schedule'));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(
      find.byType(TripFormScreen),
      findsOneWidget,
      reason: 'Back is held until the save has finished',
    );

    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.byType(TripFormScreen), findsNothing);
    expect(find.byType(HomeShell), findsOneWidget);
    expect(await PrefsTripStore(prefs).load(), hasLength(1));

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'Back during a save that then fails still ends with the message',
    (tester) async {
      await pumpForm(
        tester,
        _RejectingGateway(after: const Duration(seconds: 2)),
      );

      final reported = <FlutterErrorDetails>[];
      final onError = FlutterError.onError;
      FlutterError.onError = reported.add;
      try {
        await tester.tap(find.text('Save & schedule'));
        await tester.pump(const Duration(milliseconds: 100));
        await tester.binding.handlePopRoute(); // the system Back
        // Frame by frame, so a Back that got through would finish its exit
        // transition and dispose the form well before the reschedule fails.
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump();
        await tester.pump(const Duration(seconds: 3));
        await tester.pumpAndSettle();
      } finally {
        FlutterError.onError = onError;
      }

      expect(reported.single.exception, isA<PlatformException>());
      expect(find.byType(HomeShell), findsOneWidget);
      expect(find.textContaining('could not be scheduled'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('nothing opens over the form while it saves', (tester) async {
    final prefs = await pumpForm(tester, FakeNotificationGateway());

    // A picker opened while the save awaits its debounced reschedule would
    // take the save's pop, leaving the form open with Back held for good.
    await tester.tap(find.text('Save & schedule'));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text('Start date'), warnIfMissed: false);
    await tester.pump();
    expect(find.byType(DatePickerDialog), findsNothing);

    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(find.byType(TripFormScreen), findsNothing);
    expect(find.text('Trip saved and reminders scheduled'), findsOneWidget);
    expect(await PrefsTripStore(prefs).load(), hasLength(1));

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'a picker opened by a finger already down does not trap the form',
    (tester) async {
      final prefs = await pumpForm(tester, FakeNotificationGateway());

      // The form stops taking taps once Save is pressed, but a finger that was
      // already on the row still completes its tap when it lifts.
      final held = await tester.startGesture(
        tester.getCenter(find.text('Start date')),
      );
      await tester.tap(find.text('Save & schedule'));
      await tester.pump(const Duration(milliseconds: 50));
      await held.up();
      await tester.pump();
      expect(find.byType(DatePickerDialog), findsOneWidget);

      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(find.byType(DatePickerDialog), findsNothing);
      expect(find.byType(TripFormScreen), findsNothing);
      expect(find.byType(HomeShell), findsOneWidget);
      expect(await PrefsTripStore(prefs).load(), hasLength(1));

      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('Back lifted in the same frame as Save keeps the home shell', (
    tester,
  ) async {
    final prefs = await pumpForm(tester, FakeNotificationGateway());

    // No frame between the two, so Back isn't held yet and closes the form.
    // The save must not then pop the home shell underneath it.
    final held = await tester.startGesture(
      tester.getCenter(find.byType(BackButton)),
    );
    await tester.tap(find.text('Save & schedule'));
    await held.up();
    // Frame by frame, so the save finishes while the form is still closing.
    for (var i = 0; i < 60; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    await tester.pumpAndSettle();
    expect(find.byType(TripFormScreen), findsNothing);
    expect(find.byType(HomeShell), findsOneWidget);
    expect(await PrefsTripStore(prefs).load(), hasLength(1));

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the zone pickers fit a narrow screen with large text', (
    tester,
  ) async {
    // 320 dp wide, as on an iPhone SE (1st generation), with text at 200%.
    tester.view.physicalSize = const Size(960, 2400);
    tester.view.devicePixelRatio = 3;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    // Both pickers sit at the top of the form, so they're laid out on opening.
    await pumpForm(tester, FakeNotificationGateway(), scrollToSave: false);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a trip added over unreadable stored trips is not saved', (
    tester,
  ) async {
    final reported = <FlutterErrorDetails>[];
    final onError = FlutterError.onError;
    FlutterError.onError = reported.add;
    late SharedPreferences prefs;
    try {
      prefs = await pumpForm(
        tester,
        FakeNotificationGateway(),
        stored: {'trips_v1': 'not json'},
      );
      await tester.tap(find.text('Save & schedule'));
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
    } finally {
      FlutterError.onError = onError;
    }

    // Launch recovery and the save both report the unreadable trips.
    expect(reported, hasLength(2));
    expect(
      find.byType(TripFormScreen),
      findsOneWidget,
      reason: 'stays open, Save enabled again, nothing overwritten',
    );
    expect(find.text('The trip could not be saved'), findsOneWidget);
    expect(prefs.getString('trips_v1'), 'not json');

    await tester.pumpWidget(const SizedBox());
  });
}

/// A gateway whose OS rejects every schedule, as Android does while the
/// exact-alarm permission is denied — optionally only [after] a delay.
class _RejectingGateway extends FakeNotificationGateway {
  _RejectingGateway({this.after = Duration.zero});

  final Duration after;

  @override
  Future<void> schedule(
    ScheduledReminder reminder, {
    required String title,
    required String body,
  }) => Future.delayed(
    after,
    () => throw PlatformException(code: 'exact_alarms_not_permitted'),
  );
}
