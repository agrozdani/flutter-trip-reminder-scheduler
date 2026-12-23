# Handoff

Open items for whoever works on this repo next. Remove an item once it's resolved, and add anything you leave open, with how sure you are.

## Known issues (found in review, not reproduced)
- **Possible double fire at launch.** A process's first run reschedules every reminder. If one comes due between computing the schedule and the call that schedules it, the gateway's 2 s clamp (`flutter_notification_gateway.dart`) schedules it again. The window is under a second.
- **13+ reminders in the same minute spill into the next one.** Spacing (`ScheduleEngine._applyMicroOffsets`) is 5 s per reminder, so the 13th lands on the next minute and can share an exact instant with a reminder set for that minute.
- **Unreadable stored trips can't be recovered in the app.** `PrefsTripStore.load()` throws on purpose so nothing is overwritten. The Trips tab shows the error, and nothing can be added until the data is cleared.

## Known issues (reproduced in unit tests, not fixed)
- **A registry that can't be read loads as empty, and what it tracked is never cancelled.** Decoding is all-or-nothing, so any failure makes `PrefsRegistryStore.load()` return an empty registry. That includes a single reminder carrying an enum name this build doesn't know. Every record carries the last run's trigger, so renaming any `RescheduleTrigger` value in an update is enough. The next run reschedules and records everything wanted, so the schedule heals itself. But a reminder still pending that no current trip produces is never cancelled: worst case, an update that also changes how ids are derived leaves every old reminder firing next to its replacement. Reproduced in scratch tests that aren't kept in the suite. Not fixed, by decision: cancelling whatever the OS lists as pending would also cancel notifications that an app built on this demo schedules through the same plugin. If revisited, tag this app's reminders (a payload) and sweep only those. A format change should come with a `schemaVersion` migration rather than leaving the registry unreadable.
- **Deleting a trip inside a same-minute group's spacing window cancels a sibling.** Trips A, B and C fire at :00, :05 and :10. Delete A at :03: B's offset drops to +0, which has passed, so the diff cancels B 2 s before it fires, and it doesn't fire that day. Any change to a group's members inside its window does the same (a live-location change that moves one out of the minute, for one). The window is 5 s per later member. A fix would keep a still-pending reminder whose new instant spacing alone moved into the past, at the cost of two reminders sharing an instant once.
- **With a live location set, a day can fire twice, or be lost, when the home-zone date rolls over.** "Today" is the home-zone date, and only today uses the live zone. Home Auckland, destination United States, live zone London: on 12 June the 12th fires at 09:00 London (08:00Z). At 12:30Z the 13th has begun in Auckland, so the 12th is recomputed in New York (13:00Z), still ahead, and scheduled again. With other zones the recomputed instant has passed and the pending reminder is cancelled instead. Predates PR #6; deciding which zone a day keeps once it has passed is a design question.

## Known issues (reproduced on an iOS 27.0 simulator, not fixed)
- **Without notification permission, the app says reminders were scheduled when none were.** `flutter_local_notifications` 23 ignores iOS's "not authorized" error, so every `zonedSchedule` call succeeds and the registry records reminders iOS doesn't hold. Allowing notifications in Settings and returning to the app doesn't schedule them either: the process has already handed everything over, and the diff finds nothing to change. The next launch does. With version 22.3.1 on iOS 27 the call threw, so the form said the reminders could not be scheduled and the next resume scheduled them. A fix would check the permission before a run and count a run without it as failed.

## Toolchain
- **`android.newDsl=false` and `android.builtInKotlin=false` stop working in AGP 10.** AGP 9.3.1 warns about both. Flutter 3.50's app template still sets them, so they stay until Flutter's template drops them.

## Logging: open by decision
- **The log lives in memory only.** It goes with the process, so the launch after a crash can't show what led up to it. A file sink would need `path_provider`; not added, to keep the dependencies as they are.
- **Errors print twice on the console.** `installErrorLogging` keeps Flutter's own handlers, so a reported or uncaught error is printed by them and by `ConsoleLogSink`. The in-app log holds it once.
- **Release builds print trip ids, zones and countries to the platform log.** Fine for a demo; an app with a real location source should redact the live zone or raise the release console's level (see the README).

## Not verified on a device
- **Force-stop recovery on Android 14 or older.** Checked only on an API 36 emulator with the plugin's boot receiver removed, which stands in for the older behaviour.
- **The trip form on iOS, and the controller fixes from PR #6.** On an API 36 emulator, a Back pressed during a save and a date picker tapped during a save were each checked against builds from before and after their fix (Save, then the second input, 10–60 ms apart). On iOS, that a held Back also blocks the edge swipe comes from Flutter's `ModalRoute.popGestureEnabled`, not from a run. The controller fixes are covered by unit tests only.
- **Logging on iOS.** Checked on an API 36 emulator in a release build only: `adb logcat -s flutter` showed the start, permission, launch and run entries, and the in-app log screen rendered them. Whether iOS release builds print to the unified log was not checked. The `exactAlarms.denied` warning was not seen, since the emulator grants the permission.
- **Recording a run that fails partway.** Unit tests only: no device run produced a partial failure (some `zonedSchedule` calls succeeding, then one throwing).
