import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../core/models/reschedule_trigger.dart';
import 'providers.dart';
import 'report_error.dart';
import 'screens/simulate_screen.dart';
import 'screens/trips_screen.dart';
import 'screens/upcoming_reminders_screen.dart';

/// Three-tab shell. On first build it runs the launch-time reschedule, so a
/// lost pending set, long absence, or DST shift while the app was closed is
/// reconciled, and the whole schedule handed back to the OS, before the user
/// does anything; thereafter every return to the foreground funnels an
/// [RescheduleTrigger.appResume] through the same coordinator.
class HomeShell extends ConsumerStatefulWidget {
  const HomeShell({super.key});

  @override
  ConsumerState<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends ConsumerState<HomeShell>
    with WidgetsBindingObserver {
  int _index = 0;

  static const List<Widget> _tabs = [
    TripsScreen(),
    UpcomingRemindersScreen(),
    SimulateScreen(),
  ];

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(
        _rescheduleAndRefresh(
          ref.read(schedulerProvider).recoverOnLaunch,
          'running launch-time recovery',
        ),
      );
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    ref.read(loggerProvider).tagged('app').debug('lifecycle', {'state': state});
    // Only a return to the foreground reschedules. The coordinator debounces and
    // de-duplicates, so repeated resumes never storm; and because a reschedule is
    // an idempotent reconcile, a pass with nothing to change costs no OS calls.
    if (state == AppLifecycleState.resumed) {
      unawaited(
        _rescheduleAndRefresh(
          () =>
              ref.read(schedulerProvider).request(RescheduleTrigger.appResume),
          'rescheduling on app resume',
        ),
      );
    }
  }

  /// Runs [reschedule], then refreshes the Upcoming view whether or not it
  /// succeeded, so the view and its fired badges reflect the current registry
  /// and time. A failure is reported through [FlutterError] instead of being
  /// left unhandled, and doesn't stop later triggers from running.
  Future<void> _rescheduleAndRefresh(
    Future<Object?> Function() reschedule,
    String activity,
  ) async {
    try {
      await reschedule();
    } catch (error, stack) {
      reportRescheduleError(error, stack, activity);
    }
    if (mounted) ref.invalidate(upcomingRemindersProvider);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: IndexedStack(index: _index, children: _tabs),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _index,
        onDestinationSelected: (i) => setState(() => _index = i),
        destinations: const [
          NavigationDestination(
            icon: Icon(Icons.flight_takeoff),
            label: 'Trips',
          ),
          NavigationDestination(
            icon: Icon(Icons.notifications_outlined),
            label: 'Upcoming',
          ),
          NavigationDestination(
            icon: Icon(Icons.science_outlined),
            label: 'Simulate',
          ),
        ],
      ),
    );
  }
}
