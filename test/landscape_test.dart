import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:timezone/data/latest_all.dart' as tzdata;
import 'package:trip_reminder_scheduler/src/app/app.dart';
import 'package:trip_reminder_scheduler/src/app/providers.dart';
import 'package:trip_reminder_scheduler/src/platform/overridable_device_timezone_source.dart';

import 'support/fakes.dart';

/// Every screen in landscape on a phone with a camera cutout: nothing readable
/// or tappable may sit under it.
void main() {
  setUpAll(tzdata.initializeTimeZones);

  // An iPhone 17 Pro in landscape.
  const screen = Size(874, 402);
  const side = 62.0;

  testWidgets('no screen puts text under the camera cutout', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = screen;
    const padding = FakeViewPadding(left: side, right: side, bottom: 20);
    tester.view.padding = padding;
    tester.view.viewPadding = padding;
    addTearDown(tester.view.reset);

    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          sharedPreferencesProvider.overrideWithValue(prefs),
          gatewayProvider.overrideWithValue(FakeNotificationGateway()),
          registryStoreProvider.overrideWithValue(InMemoryRegistryStore()),
          deviceTimezoneSourceProvider.overrideWithValue(
            OverridableDeviceTimezoneSource(FakeDeviceTimezoneSource('UTC')),
          ),
        ],
        child: const TripReminderApp(),
      ),
    );
    await tester.pump(const Duration(seconds: 1)); // let launch recovery run
    await tester.pumpAndSettle();

    final problems = <String>[];
    void check(String name) {
      for (final element in find.byType(Text).hitTestable().evaluate()) {
        final rect = tester.getRect(find.byWidget(element.widget).first);
        if (rect.left < side || rect.right > screen.width - side) {
          final text = element.widget as Text;
          final label = text.data ?? text.textSpan?.toPlainText();
          problems.add('$name: "$label" ${rect.left}..${rect.right}');
        }
      }
    }

    Future<void> tap(Finder finder) async {
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    check('Trips, empty');
    await tap(find.text('Add trip'));
    check('Trip form');
    await tester.scrollUntilVisible(
      find.text('Save & schedule'),
      100,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save & schedule'));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 10)); // past the message
    await tester.pumpAndSettle();
    check('Trips');
    await tap(find.text('Upcoming'));
    check('Upcoming');
    await tap(find.text('Simulate'));
    check('Simulate');
    await tap(find.byTooltip('Log'));
    check('Log');
    expect(find.text('Nothing logged at this level'), findsNothing);

    expect(problems, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });
}
