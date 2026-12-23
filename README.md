# Flutter Trip Reminder Scheduler

![Flutter](https://img.shields.io/badge/Flutter-3.x-02569B?logo=flutter&logoColor=white)
![Platforms](https://img.shields.io/badge/platforms-Android%20%7C%20iOS-555)
![Tests](https://img.shields.io/badge/tests-101%20passing-3DA639)
![License](https://img.shields.io/badge/license-MIT-blue)

A reference implementation of **timezone-aware local notification scheduling** for
recurring reminders that *travel with the user*. You define a trip — a home zone, a
destination, dates, and a daily reminder time — and the engine schedules reminders
that fire at the right wall-clock time in the right zone for each day: your home zone
before you leave and after you get back, the destination zone while you're away.

The interesting part is not the UI. It is the scheduling engine: a **pure,
framework-agnostic Dart core** that resolves a wall-clock time + an IANA zone into an
absolute UTC instant (handling the days that don't exist and the days that happen
twice), reconciles a desired schedule against what's already persisted without
duplicating, and funnels nine kinds of "something changed, reschedule" events
through one debounced, serialized entry point. The Flutter app on top is deliberately
minimal.

> This repo is extracted and fully sanitized from a production travel-health app. The
> scheduling ideas are the substance worth publishing; the medical domain, backend,
> encryption, and real geolocation are gone (see
> [What is deliberately NOT here](#what-is-deliberately-not-here)).

## Why naive scheduling breaks

The obvious approach — keep a `DateTime` for "09:00 tomorrow" and hand it to the OS —
is wrong in two ordinary situations:

- **Travel.** "09:00" is a *wall-clock* intention. `09:00` in New York and `09:00` in
  Tokyo are 14 hours apart as absolute instants. A reminder stored as a naive local
  `DateTime` either fires at the wrong moment after you cross zones, or silently
  assumes the phone's current zone for a day you'll spend somewhere else.
- **Daylight saving.** Twice a year a wall-clock hour either **doesn't exist**
  (spring-forward skips 02:00→03:00) or **happens twice** (fall-back repeats
  01:00–01:59). A `DateTime` has no opinion about either; the OS will do *something*,
  just not necessarily the something you want.

The fix is to treat the **absolute instant** (a UTC epoch) as the source of truth, and
to compute that instant deliberately from `(wall-clock time, IANA zone, calendar day)`
using the real zone-transition history. That computation, and everything that has to
happen around it to stay correct over time, is what this project is about.

## What this project demonstrates

| Pattern | Problem it solves | Where |
|---|---|---|
| Schedule absolute instants, never wall-clock | "09:00" is a different instant in every zone and across DST; a stored `DateTime` drifts | [`wall_clock.dart`](lib/src/core/wall_clock.dart), [`scheduled_reminder.dart`](lib/src/core/models/scheduled_reminder.dart) |
| Resolution cascade that reports its provenance | "Which zone?" has several fallible answers; callers must know *which* won and *how much* to trust it | [`timezone_resolver.dart`](lib/src/core/timezone_resolver.dart) |
| Per-occurrence zone selection (the travel-aware core) | Each day picks home / destination / live-location-today by context | [`schedule_engine.dart` → `candidatesFor`](lib/src/core/schedule_engine.dart) |
| Explicit DST gap/overlap handling | Spring-forward times don't exist; fall-back times exist twice | [`wall_clock.dart`](lib/src/core/wall_clock.dart) |
| Idempotent reconciliation against a registry | Repeated reschedules must converge, not pile up duplicates | [`schedule_engine.dart` → `reconcile`](lib/src/core/schedule_engine.dart), [`reminder_registry.dart`](lib/src/core/models/reminder_registry.dart) |
| Deterministic ids + collision offsets + a cap | Stable ids make diffs possible; same-minute reminders get nudged apart; iOS caps pending at ~64 | [`schedule_engine.dart`](lib/src/core/schedule_engine.dart) |
| One debounced, serialized, de-duplicated entry point | Many triggers; uncoordinated they race and duplicate work | [`reschedule_coordinator.dart`](lib/src/core/reschedule_coordinator.dart) |
| Launch-time recovery | The OS can lose pending notifications while the registry survives; the app can sit idle across a DST change | [`launch_recovery.dart`](lib/src/core/launch_recovery.dart) |
| A test seam by design | Every timezone / travel / DST scenario is reproducible with no GPS, network, or device clock | [`ports/`](lib/src/core/ports), [`test/`](test) |
| Structured logging, injected like a port | A reminder that misfires was decided launches earlier; each run has to say what it decided and why | [`logging.dart`](lib/src/core/logging.dart) |

## The hard problem: reminders that travel with you

A single trip produces one reminder per day across a window: an optional pre-trip
buffer, the trip itself, an optional post-trip buffer. The non-obvious requirement is
that **each day chooses its own timezone**:

- **Home days** (the buffers, before departure and after return) use the **home zone**.
- **Destination days** (between the start and end dates) use the **destination zone**,
  resolved from a country name through the resolver — so the schedule is built for
  where you *will be*, not where you are now.
- **Today**, if a high-confidence **live-location** signal says you're somewhere else,
  that live zone *overrides* the phase. You're in transit through Dubai on the way to
  Bangkok? Today's reminder uses Dubai; future days still use Bangkok.

```mermaid
sequenceDiagram
    participant E as ScheduleEngine
    participant R as TimezoneResolver
    Note over E,R: resolve three candidate zones once per trip
    E->>R: resolveHomeZone(homeIana)
    E->>R: resolveForDestination(country)
    E->>R: resolveForCurrentZone()
    loop each day in [start − pre, end + post]
        alt day is "today" AND live location is high-confidence
            E->>E: zone = live location  (override)
        else destination day
            E->>E: zone = destination zone
        else home / buffer day
            E->>E: zone = home zone
        end
        E->>E: WallClock.toInstant(zone, date, reminderTime)
        E->>E: drop it if the instant is already in the past
    end
```

The whole selection is a pure function of `(trip, now)` plus three injected sources, so
the test [`per_day_zone_selection_test.dart`](test/per_day_zone_selection_test.dart)
pins every branch with no GPS and no real clock.

## Background concepts

The collapsible sections below summarize the timekeeping concepts the rest of the
document assumes. Skip them if they're familiar.

<details>
<summary><b>IANA timezones</b> — what an id like <code>Europe/London</code> actually is</summary>

<br/>

An **IANA timezone** (e.g. `America/New_York`, `Africa/Lagos`, `Asia/Kolkata`) is not
a fixed UTC offset — it's a *named set of rules* describing how a region's offset has
changed over history, including when daylight saving starts and ends. `Europe/London`
is UTC+0 in January and UTC+1 in July. `Asia/Kolkata` is a permanent UTC+05:30.
`Pacific/Apia` sits west of the date line at UTC+13.

Because the offset depends on the *instant*, you cannot reduce a zone to a number. The
[`timezone`](https://pub.dev/packages/timezone) package ships the IANA database and a
`TZDateTime` type that knows the full transition history, which is what makes correct
conversion possible. This project never hard-codes an offset; it always asks the zone.

</details>

<details>
<summary><b>Wall-clock time vs. absolute instant</b> — the distinction the whole design rests on</summary>

<br/>

A **wall-clock time** is what a clock on the wall reads: "09:00 on March 31st". It is
*ambiguous on its own* — it means a different moment in every zone, and (around DST) it
can be ambiguous or impossible even within one zone.

An **absolute instant** is a single point on the universal timeline, best represented
as a UTC epoch (milliseconds since 1970). It is unambiguous everywhere.

Scheduling must ultimately be in absolute instants — the OS fires an alarm at a moment,
not at "whenever a clock somewhere reads 09:00". So the reminder a user *expresses*
(a wall-clock time) has to be *resolved* against a concrete zone and date to get the
instant. This repo keeps the wall-clock time zone-free in
[`ReminderTime`](lib/src/core/models/reminder_time.dart) and only ever turns it into an
instant through [`WallClock.toInstant`](lib/src/core/wall_clock.dart). The persisted
truth is the resulting UTC instant.

</details>

<details>
<summary><b>DST gaps and overlaps</b> — the days that don't exist and the days that happen twice</summary>

<br/>

When a zone springs forward, the clock jumps (e.g. New York, 2024-03-10: `02:00 → 03:00`).
The wall-clock times `02:00`–`02:59` **never happen** that day — a *gap*. A reminder set
for `02:30` has no literal instant.

When a zone falls back, the clock repeats (New York, 2024-11-03: `02:00 → 01:00`). The
wall-clock times `01:00`–`01:59` happen **twice** — an *overlap*. A reminder set for
`01:30` is *ambiguous*: there are two instants it could mean.

Neither case can be left to chance. This project resolves a **gap** by accepting the
forward shift (a `02:30` reminder fires at the shifted `03:30` rather than vanishing),
and an **overlap** by deliberately choosing the *later*, standard-time occurrence so the
answer is always consistent. Both rules are spelled out in
[`wall_clock.dart`](lib/src/core/wall_clock.dart) and tested against real transitions in
[`dst_test.dart`](test/dst_test.dart).

</details>

## Architecture at a glance

```mermaid
flowchart TB
    subgraph UI["UI · Riverpod  (lib/src/app)"]
        Screens["Screens<br/>Trips · Upcoming · Simulate"]
        TC["TripsController"]
    end

    subgraph Service["Application service (Flutter-free)"]
        RS["ReminderScheduler<br/>load → reconcile → apply → persist"]
    end

    subgraph CoreLayer["Pure core · ZERO Flutter imports  (lib/src/core)"]
        RC["RescheduleCoordinator<br/>debounce · serialize · dedup"]
        EN["ScheduleEngine<br/>per-day zones · offsets · cap · diff"]
        TR["TimezoneResolver<br/>cascade + provenance"]
        WC["WallClock<br/>DST-safe instant"]
        LR["LaunchRecovery"]
    end

    subgraph Ports["Ports · interfaces the core depends on"]
        NG["NotificationGateway"]
        RST["RegistryStore"]
        DTS["DeviceTimezoneSource"]
        LZS["LocationZoneSource"]
        CZM["CountryZoneMap"]
    end

    subgraph Plat["Platform adapters  (lib/src/platform)"]
        FLN["FlutterNotificationGateway → flutter_local_notifications"]
        Prefs["PrefsRegistryStore / PrefsTripStore → shared_preferences"]
        FTZ["FlutterTimezoneDeviceSource → flutter_timezone"]
        Man["ManualLocationZoneSource (UI-driven)"]
        Map["SmallCountryZoneMap (~12 entries)"]
    end

    Screens --> TC --> RS
    RS --> RC
    RS --> EN
    EN --> TR
    EN --> WC
    RS --> LR
    RS --> NG
    RS --> RST
    TR --> DTS & LZS & CZM
    NG -.implemented by.-> FLN
    RST -.-> Prefs
    DTS -.-> FTZ
    LZS -.-> Man
    CZM -.-> Map
```

The dependency rule points inward: **UI → service → core**, and the core depends only
on the **ports** (narrow interfaces). The platform plugins sit entirely behind those
ports, which is the whole reason the engine and resolver can be unit-tested with fakes
and no device. `ReminderScheduler` lives under `lib/src/app/` but imports no Flutter —
it is the seam between "decide what to schedule" (pure) and "tell the OS" (adapter).

### The reschedule / reconcile flow

```mermaid
sequenceDiagram
    participant Trig as Trigger<br/>(edit · tz · location · cold start · …)
    participant Co as RescheduleCoordinator
    participant Sch as ReminderScheduler
    participant En as ScheduleEngine
    participant Ga as NotificationGateway
    participant St as RegistryStore

    Trig->>Co: request(trigger)
    Note over Co: debounce 300 ms · coalesce burst<br/>keep highest-priority trigger
    Co->>Co: dedup window (high-priority bypasses)
    Co->>Sch: _perform(trigger)
    Sch->>St: load persisted registry
    Sch->>En: reconcile(registry, trips, now)
    Note over En: build each trip's days → sort →<br/>micro-offset collisions → drop the past → cap 64 → diff
    En-->>Sch: plan{ toSchedule, toCancel, unchanged } + new registry
    Sch->>Ga: cancel(stale ids)
    Sch->>Ga: schedule(new / changed, or all on a process's first run)
    Sch->>St: save(new registry)
```

## Timezone handling strategy

The resolver ([`timezone_resolver.dart`](lib/src/core/timezone_resolver.dart)) answers
"which zone?" through an ordered cascade and **returns its provenance**, never a bare
string. Each result carries `{ iana, source, confidence, fallbackReason }`
([`ResolvedZone`](lib/src/core/models/resolved_zone.dart)):

| Tier | Source | Confidence |
|---|---|---|
| 1 | live location (the "today" override) | high |
| 2 | device system timezone | medium |
| 3 | last-known persisted zone | low |
| 4 | country heuristic (country → IANA map) | medium, or **low** for multi-zone countries |
| 5 | device-locale country | fallback |
| 6 | UTC | fallback |

A trip's **home zone** takes a different path: the user chose it explicitly, so a
valid id resolves directly as `userChosen` at *high* confidence — an explicit choice
outranks any inferred signal — and only an invalid id falls into the cascade (with the
location tier disabled). Destination days likewise skip the live-location tier: you are
scheduling for a place you are not yet at.

Two design choices matter here. First, a country that spans multiple zones (United
States, Brazil, Australia) resolves at *lower confidence* and says so — the schedule
view surfaces that, so a `low`-confidence `America/New_York` for "United States" is
visibly hedged. Second, the resolver depends only on three injected ports, so every
tier is reproducible in [`resolver_cascade_test.dart`](test/resolver_cascade_test.dart)
without touching a device.

## DST handling strategy

All DST logic lives in one short pure function,
[`WallClock.toInstant`](lib/src/core/wall_clock.dart):

- **Gap (spring-forward).** The `timezone` package normalizes a non-existent wall time
  forward; we detect that the wall time we got back differs from the one we asked for
  and *accept* the shift. A reminder for a skipped `02:30` fires at `03:30` rather than
  disappearing.
- **Overlap (fall-back).** We build the candidate for the *later*, standard-time
  occurrence — the wall clock read as UTC minus the offset that takes effect at the
  zone's next transition — and accept it only if it **round-trips back to exactly the
  requested wall time** and lands after the first occurrence. That verification
  deliberately chooses the **later** occurrence so an ambiguous time always resolves the
  same way. Reading the offset from the real next transition, rather than probing a
  fixed hour ahead, keeps it correct for transitions of any size: Lord Howe Island's
  30-minute shift as well as two-hour fall-backs. Building from `DateTime.utc(...)`
  keeps the result independent of the host device's own offset.

[`dst_test.dart`](test/dst_test.dart) verifies both against real 2024 transitions in
both hemispheres (New York and Sydney), a sub-hour one (Lord Howe), and a two-hour
fall-back (Córdoba, 1991), plus a control that an unambiguous time is returned
untouched. These tests are the actual proof of correctness — see
[Common pitfalls](#common-pitfalls) for why a simulator can't be.

## Key engineering decisions

- **The core is pure Dart with zero Flutter imports.** This is the headline claim. It
  is what lets the genuinely tricky logic — cascade, DST math, reconciliation diff,
  debounce — be tested as plain functions. The only non-SDK packages the core touches
  are `timezone` and `clock`, both pure Dart.
- **Time is injected, never read ambiently in the hot path.** The engine and recovery
  take `now` as a parameter; the coordinator reads `package:clock`'s ambient clock,
  which `fakeAsync` overrides in tests. Nothing in the core calls `DateTime.now()`
  directly (the UI uses it only for the trip form's default dates, its date-picker
  range, and trip ids).
- **Deterministic notification ids.** An id is a stable hash of `(tripId, dayIndex)`
  ([`ScheduleEngine.deterministicId`](lib/src/core/schedule_engine.dart)), so the same
  day always maps to the same id across runs — the precondition for diffing instead of
  cancel-everything-and-re-add.
- **Reconciliation returns an explicit three-way diff.** `{ toSchedule, toCancel,
  unchanged }` makes idempotence *testable*: identical inputs yield empty schedule and
  cancel lists.
- **Riverpod for the thin UI.** It doubles as lightweight dependency injection (the
  ports are provided once and overridden with fakes in tests), and it keeps the widgets
  dumb — they render `state` and call controller methods, never touching a plugin.
- **One orchestrator, many triggers.** Every reschedule reason routes through
  `ReminderScheduler.request` → the coordinator, so there is exactly one place where a
  schedule actually happens.

## Tradeoffs

- **Pick the later occurrence on fall-back.** Choosing standard time over daylight time
  for an ambiguous wall-clock is a *policy*, not a law. It's consistent and documented;
  an app that would rather fire at the first occurrence would change one branch and one
  test.
- **A 64 cap, soonest-first.** Capping to fit iOS's pending limit means a very long or
  very dense schedule loses its furthest-out reminders until the next reschedule tops
  the queue back up. That's the right trade for a phone, but it is a trade.
- **Explicit diff vs. reschedule-everything.** The diff is more code than "cancel all,
  add all," and it must keep the registry honest about what the OS holds (see the
  OS-cleared path). In return you get idempotence and far fewer redundant OS calls.
  The one deliberate exception is a process's first run, which hands over the whole
  set (up to 64 calls): a loss the OS can't report can only be healed by asking
  again.
- **Country → single representative zone.** The demo map returns one primary zone per
  country and lowers confidence for multi-zone ones, rather than asking the user to
  disambiguate. A production app would refine by region/state (and say so).

## Common pitfalls

- **Storing wall-clock `DateTime` values.** The root mistake. Store the **instant**; keep the
  wall-clock time as zone-free intent and resolve it per day.
- **Assuming a zone is an offset.** `Europe/London` is not "+0"; it's +0 or +1 depending
  on the instant. Always resolve against the date.
- **Letting the gap/overlap "just happen."** Without explicit handling, a spring-forward
  reminder can silently vanish and a fall-back reminder can fire an hour off. Decide a
  policy and test it.
- **Trusting the registry blindly.** The registry records what you asked the OS to
  schedule, not what it still holds. If the OS loses its pending set while the registry
  survives, a plain diff would conclude "nothing changed" and reschedule nothing. The
  OS-cleared path detects this (the registry still expects future reminders, the OS
  reports zero pending) and forces a full resync. Where the OS can't report a loss at
  all (see [Platform realities](#platform-realities)), the first run of each process
  resyncs unasked.
- **Believing the simulator.** An iOS simulator **cannot change the device clock or
  timezone** (it has no setting for either), so you cannot reproduce a real DST crossing
  on it by hand. An Android emulator can (`adb shell cmd alarm set-timezone Asia/Tokyo`),
  but one crossing tried by hand says little about the next. That is exactly why the DST
  math is a pure function with unit tests, and why the app has a "simulate device timezone
  change" control that drives the injected source instead of the real clock.

## Platform realities

| Reality | How the design accommodates it |
|---|---|
| **iOS caps pending local notifications at ~64.** | The engine caps the desired set at 64, soonest-first ([`schedule_engine.dart`](lib/src/core/schedule_engine.dart)), and launch-time recovery periodically replenishes the queue. |
| **Android 12+ gates exact alarms.** | The manifest declares `SCHEDULE_EXACT_ALARM` (≤ API 32) and `USE_EXACT_ALARM` (33+); the bootstrap requests the permission, and scheduling uses `AndroidScheduleMode.exactAllowWhileIdle` ([`flutter_notification_gateway.dart`](lib/src/platform/flutter_notification_gateway.dart)). Google Play restricts `USE_EXACT_ALARM` — see [Adapting it for your own app](#adapting-it-for-your-own-app). |
| **Android clears scheduled alarms on reboot.** | `RECEIVE_BOOT_COMPLETED` + the plugin's boot receiver re-arm them from the plugin's own saved copy. Independently, [`launch_recovery.dart`](lib/src/core/launch_recovery.dart) resyncs whenever the registry still expects future reminders but the OS reports none pending. |
| **Android's pending list is the plugin's record, not the OS's.** | iOS reports what the notification center actually holds; on Android the plugin answers from that same saved copy, since `AlarmManager` can't be queried. So the OS-cleared check only sees a loss the plugin knows about. A force-stop clears the alarms and leaves the copy intact: Android 15+ re-sends `BOOT_COMPLETED` when the app is next opened and the boot receiver re-arms them, but on Android 14 and older nothing does. So the first reschedule of every process hands the whole desired set back to the OS rather than only the diff, and every launch runs one ([`reminder_scheduler.dart`](lib/src/app/reminder_scheduler.dart)). Ids are deterministic, so that overwrites what survived instead of duplicating it. |
| **iOS takes no reminders without permission, and the plugin doesn't say so.** | The plugin ignores iOS's "not authorized" error, so the gateway checks the permission itself and fails the run. The app then says the reminders weren't scheduled, and the first resume after notifications are allowed schedules them ([`flutter_notification_gateway.dart`](lib/src/platform/flutter_notification_gateway.dart)). |
| **Cancelling also dismisses.** | The plugin's `cancel` removes a delivered notification as well as a pending one, so reconciliation never cancels a reminder whose instant has passed; it just drops it from the registry. |
| **`flutter_local_notifications` uses `java.time`.** | Core-library desugaring is enabled in [`android/app/build.gradle.kts`](android/app/build.gradle.kts), without which the Android build fails. |
| **Apps sit idle for days, across DST.** | Launch recovery distinguishes cold start (≥ 6 h), periodic replenish (≥ 20 days), and a DST shift (stored zone's offset differs now). |
| **Background execution is limited.** | The design does no background work — it reschedules at launch and on foreground triggers, and relies on the OS to fire already-scheduled instants. |

## Logging and diagnostics

A reminder that fires twice, or never, was usually decided a few launches earlier. So
each decision that matters writes a structured entry: a stable event name plus
key/value fields, not a sentence
([`logging.dart`](lib/src/core/logging.dart)). Captured from a release build on an
Android emulator, a relaunch after adding a trip. Nothing looked wrong (`reason=none`,
all 8 pending), yet the process's first run still handed all 8 back to the OS:

```text
2026-11-15T07:16:02.294698Z I app start build=release platform=android
2026-11-15T07:16:02.616529Z I bootstrap permissions platform=android notifications=true exactAlarms=true canScheduleExact=true
2026-11-15T07:16:02.629741Z I scheduler launch reason=none registered=8 pending=8 lastScheduleAt=2026-11-15T07:15:46.955328Z lastZone=America/New_York
2026-11-15T07:16:02.962194Z I scheduler run.done run=1 trigger=appResume handOver=true trips=1 toCancel=0 toSchedule=8 cancelled=0 scheduled=8 unchanged=8 registered=8 took=31ms
```

- **One facade, injected like the ports.** Components take a `Logger` and default to
  `Logger.silent`, so the core stays pure Dart and a test asserts on what was logged
  by passing a `LogBuffer`. `tagged('engine')` names the component; every tag shares
  one sequence number, so a gap means entries were lost.
- **Two sinks.** `LogBuffer` keeps the latest 1000 entries at every level for the
  in-app log. [`ConsoleLogSink`](lib/src/platform/console_log_sink.dart) prints
  through `debugPrint`: debug and up in debug builds, info and up otherwise. A crash
  reporter, a file, or a backend is one more `LogSink`.
- **Logging never throws.** A value whose `toString` throws is shown as a
  placeholder, and a sink that throws is skipped while the others still get the
  entry.
- **Errors nothing else caught.** `installErrorLogging`
  ([`report_error.dart`](lib/src/app/report_error.dart)) sends `FlutterError.onError`
  and `PlatformDispatcher.onError` to the log, then on to the handlers already there.

To read it: the Simulate tab's log icon, or `adb logcat -s flutter` on Android
(release builds too).

| Tag · event | Level | When |
|---|---|---|
| `scheduler launch` | info | Every launch: the recovery reason found, and how many reminders the registry and the OS each hold |
| `scheduler run.done` · `run.failed` | info · error | Every reschedule: its trigger, whether it handed everything over, the cancels and schedules planned and made, how long it took. A failure adds the stage it stopped in: `load`, `reconcile`, `apply`, or `save` |
| `coordinator skipped` | info | A low-priority trigger dropped inside the dedup window |
| `engine zone.home.fallback` · `zone.destination.fallback` | warning | A trip's home zone or destination didn't resolve to what it asked for |
| `engine cap` | warning | More future reminders than the cap of 64; the furthest are dropped |
| `engine spacing.spill` | warning | Same-minute spacing pushed a reminder into the next minute |
| `gateway schedule.clamped` | warning | A reminder came due mid-run and was scheduled 2 s out; one that had already fired fires again |
| `registry load.unreadable` | error | The stored registry couldn't be decoded and was replaced by an empty one |
| `bootstrap permissions` · `exactAlarms.denied` | info · warning | What each permission request returned; with exact alarms denied, Android rejects every schedule |
| `trips add` · `remove` · `load.failed` · `save.failed` | info · error | Trip changes, and stored trips that couldn't be read or written |
| `error flutter` · `uncaught` | error | Errors Flutter reported, and errors nothing caught |

At debug level: each trip's three candidate zones (`engine zones`), a reminder moved
over a spring-forward gap (`engine dst.gap`), every trigger request, the OS's pending
count, and lifecycle changes. The log lives in memory only and goes with the process.

## Requirements & setup

Toolchain: **Flutter 3.50 or newer** (Dart 3.14+); built and tested with Flutter 3.50.4 /
Dart 3.14.4. Android Studio / SDK for Android, with SDK Platform 37 installed
(`flutter_local_notifications` 23 requires `compileSdk 37`); Xcode for iOS. The project
builds with AGP 9.3.1 and Gradle 9.5.0, the oldest versions Flutter 3.50 accepts without
a deprecation warning.

```bash
flutter pub get
flutter run        # runs on an emulator/simulator (no real GPS or clock needed)
```

iOS dependencies are managed by **Swift Package Manager** (there is no `Podfile`);
Flutter resolves them automatically on the first `flutter run` / build, so there is
no separate `pod install` step.

## Running the demo

1. **Add a trip** (Trips tab → *Add trip*): choose a home zone, a destination country,
   dates, a daily reminder time, and optional buffer days. Saving schedules the
   reminders.
2. **Inspect the schedule** (Upcoming tab): every scheduled reminder with its resolved
   fire time, IANA zone, resolution **source**, and **confidence** — this screen is the
   window into what the engine decided (it mirrors the persisted registry). A reminder
   whose instant has passed stays listed, dimmed and badged **fired** — display state
   derived at render time (the app has no delivery receipt, and the registry is never
   mutated for the UI) — until the next reconcile prunes it.
3. **Exercise the hard paths** (Simulate tab):
   - *Simulate "I'm in zone X today"* sets a high-confidence live signal; watch only
     today's reminder switch zones on the Upcoming screen. If the reminder time has
     already passed in that zone today, today's reminder is dropped instead.
   - *Simulate a device timezone change* overrides the zone the resolver's device tier
     reports and re-runs the scheduler with the `timezoneChanged` trigger (a
     low-priority trigger, so it is skipped if another reschedule ran in the last 5 s).
     The schedule deliberately stays put — home and destination days keep their trip
     zones, and only a high-confidence live-location signal can override today; the
     device tier is the resolver's fallback for when a trip's own zones can't resolve.
   - *Force a DST-transition reschedule* re-runs the scheduler with that trigger.

4. **Read what it decided** (Simulate tab → log icon): every launch, reschedule,
   fallback, and error this process logged, newest first. Filter by level, or copy
   the entries shown, with stack traces, into a bug report.

Because the location and device-timezone sources are injectable, none of this needs a
real GPS fix or a changed device clock.

## Repository layout

```
lib/
  main.dart                         App entry: build async singletons, inject, run
  src/
    core/                           Pure Dart — ZERO Flutter imports
      models/                       Immutable value types + enums
      ports/                        Narrow interfaces the core depends on
      timezone_resolver.dart        Provenance-carrying resolution cascade
      wall_clock.dart               DST-safe wall-clock → absolute instant
      schedule_engine.dart          Per-day zones, offsets, cap, reconciliation diff
      reschedule_coordinator.dart   Debounce / serialize / de-duplicate triggers
      launch_recovery.dart          Cold-start / OS-cleared / periodic / DST decision
      logging.dart                  Structured log records, Logger, in-app buffer
    platform/                       Adapters: plugins behind the ports
    app/                            Riverpod UI + ReminderScheduler orchestrator
test/                               Deterministic unit tests (no clock/GPS/OS)
```

## Where to start reading

Ordered from the most approachable to the most involved.

- **See it decide.** Run the app, add a trip, open the Upcoming tab. Then read
  [`schedule_engine.dart` → `candidatesFor`](lib/src/core/schedule_engine.dart) — the
  per-day zone selection is the heart of the project.
- **The instant math.** [`wall_clock.dart`](lib/src/core/wall_clock.dart) and its tests
  [`wall_clock_to_instant_test.dart`](test/wall_clock_to_instant_test.dart) +
  [`dst_test.dart`](test/dst_test.dart).
- **Provenance.** [`timezone_resolver.dart`](lib/src/core/timezone_resolver.dart) with
  [`resolver_cascade_test.dart`](test/resolver_cascade_test.dart).
- **Convergence.** [`schedule_engine.dart` → `reconcile`](lib/src/core/schedule_engine.dart)
  and [`reconciliation_test.dart`](test/reconciliation_test.dart).
- **Funneling triggers.** [`reschedule_coordinator.dart`](lib/src/core/reschedule_coordinator.dart)
  and [`trigger_coordinator_test.dart`](test/trigger_coordinator_test.dart).
- **Recovery + wiring.** [`launch_recovery.dart`](lib/src/core/launch_recovery.dart),
  [`reminder_scheduler.dart`](lib/src/app/reminder_scheduler.dart), and the end-to-end
  [`scheduler_integration_test.dart`](test/scheduler_integration_test.dart).

## Testing

```bash
flutter test
```

The 101 tests need no device, radio, or network — fakes are injected through the ports,
platform channels are mocked, and scheduling time is controlled with `package:clock` /
`fakeAsync`.

- [`resolver_cascade_test.dart`](test/resolver_cascade_test.dart) — each tier wins under
  the right conditions and outranks the tiers below it, UTC when all fail, provenance
  is correct, multi-zone country degrades confidence.
- [`wall_clock_to_instant_test.dart`](test/wall_clock_to_instant_test.dart) — conversion
  across zones incl. a half-hour offset and a date-line case.
- [`dst_test.dart`](test/dst_test.dart) — spring-forward gap and fall-back overlap in
  both hemispheres, plus a sub-hour (Lord Howe, 30-minute) transition and a two-hour
  fall-back (Córdoba, 1991).
- [`per_day_zone_selection_test.dart`](test/per_day_zone_selection_test.dart) — home vs.
  destination vs. today-override, with "today" taken as the home-zone date.
- [`reconciliation_test.dart`](test/reconciliation_test.dart) — no duplicates on re-run,
  exact-id reschedule on edit, exact-id cancel on removal, an already-fired reminder
  pruned without a cancel, the cap (soonest first, across trips), collision spacing
  (including a run that lands between two spaced reminders leaving the later one
  alone), and no patterned id collisions across trips.
- [`trigger_coordinator_test.dart`](test/trigger_coordinator_test.dart) — debounce,
  serialize (a mid-run request waits its turn), dedup, high-priority bypass, an
  OS-cleared resync never coalesced away, and recovery from a failed run.
- [`launch_recovery_test.dart`](test/launch_recovery_test.dart) — OS-cleared (ahead of
  the idle-time checks, but not when every reminder has simply fired), cold start,
  periodic, DST-shift detection.
- [`scheduler_integration_test.dart`](test/scheduler_integration_test.dart) — the
  orchestrator end to end over fakes, including OS-cleared full resync and a new
  process's first run: it hands back every reminder even when nothing looks wrong,
  still cancels what is no longer wanted, and is owed again if it fails; a run that
  fails partway still records the cancels and schedules it made; trips that can't be
  read cancel nothing.
- [`notification_gateway_test.dart`](test/notification_gateway_test.dart) — the gateway
  hands the plugin a UTC wall time, so the platform can't re-resolve a fall-back
  reminder to the other occurrence; a reminder that comes due mid-run is scheduled two
  seconds out instead of aborting the run, and logs a warning saying so; without
  notification permission on iOS, scheduling fails instead of looking successful.
- [`trip_form_screen_test.dart`](test/trip_form_screen_test.dart) — a double tap on
  *Save* adds the trip once and returns to the home shell; a failed reschedule still
  closes the form, and says the reminders weren't scheduled; *Back* is held while a
  save is in flight, so it can't pop the home shell or lose that message, and nothing
  can be opened over the form while it saves; a finger already down when *Save* is
  pressed can still open a picker or go *Back*, and the save then closes the form all
  the same, never the home shell; its zone pickers fit a 320 dp screen with text at
  200%; a trip added over unreadable stored trips is not saved.
- [`trips_controller_test.dart`](test/trips_controller_test.dart) — a trip added
  before the stored trips have loaded is appended to them, not saved over them; two
  deletes close together both stick; stored trips that can't be read are reported,
  never saved over.
- [`trips_screen_test.dart`](test/trips_screen_test.dart) — a failed delete says
  whether the trip went: kept when it couldn't be saved, deleted when only the
  reschedule failed.
- [`logging_test.dart`](test/logging_test.dart) — an entry is one line of stable
  `key=value` pairs, which later changes to its fields can't rewrite; logging never
  throws, whatever a value or sink does; the buffer keeps the newest entries and
  counts the rest; the console prints from its level up, with the stack trace.
- [`log_events_test.dart`](test/log_events_test.dart) — a reschedule logs what it did
  and a de-duplicated repeat says why; a run that fails partway logs the stage it
  stopped in and what it had done; launch logs its recovery reason against what the
  OS reports; the engine warns when a zone falls back and when the cap drops
  reminders; an unreadable registry is logged as an error; reported and uncaught
  errors reach the log, and the handlers already installed still run.
- [`log_screen_test.dart`](test/log_screen_test.dart) — the log screen shows entries
  as they're written, filters by level, copies what it shows, clears, and fits a
  320 dp screen with text at 200%.
- [`simulate_screen_test.dart`](test/simulate_screen_test.dart) — the Simulate tab's
  zone pickers fit a 320 dp screen with text at 200%.
- [`home_shell_test.dart`](test/home_shell_test.dart) — a failed launch-time or
  resume reschedule is reported rather than left unhandled, and the Upcoming view
  still refreshes, as it does after a successful resume.
- [`landscape_test.dart`](test/landscape_test.dart) — on a phone with a camera cutout,
  no screen puts text under it in landscape.
- [`fired_reminders_provider_test.dart`](test/fired_reminders_provider_test.dart) — the
  Upcoming screen's "fired" badge state flips within a second of each fire instant,
  driven by a single re-armed timer rather than polling.

## Adapting it for your own app

This is a **reference implementation**, not a published package. Points to address when
building on it:

- **Change the identifiers.** `com.example.trip_reminder_scheduler` (Android application
  id) and `com.example.tripReminderScheduler` (iOS bundle id) are placeholders; set your
  own before shipping.
- **Check the exact-alarm permission against store policy.** Google Play allows
  `USE_EXACT_ALARM` only when an app's core function is an alarm/timer or a calendar.
  If yours isn't, drop it and either declare `SCHEDULE_EXACT_ALARM` for every API level
  or schedule with an inexact `AndroidScheduleMode`. `SCHEDULE_EXACT_ALARM` alone isn't
  enough: Android 14+ no longer pre-grants it to most newly installed apps targeting
  API 33+, and while it's denied the plugin rejects every `exactAllowWhileIdle`
  schedule with `exact_alarms_not_permitted`. Check `canScheduleExactNotifications()`
  before scheduling and fall back to `inexactAllowWhileIdle` when it returns false.
- **Swap the adapters, keep the core.** Replace
  [`ManualLocationZoneSource`](lib/src/platform/manual_location_zone_source.dart) with a
  real GPS + reverse-geocoding implementation of `LocationZoneSource`; replace
  [`SmallCountryZoneMap`](lib/src/platform/small_country_zone_map.dart) with a full
  dataset (and add region/state refinement). The engine and resolver don't change.
- **Carry your own content.** Reminders here are generic ("Trip reminder"). Pass real
  titles/bodies through `ReminderScheduler`'s content builders, or extend the model.
- **Persist however you like.** The bundled `RegistryStore` adapter is plain
  `shared_preferences` JSON; point it at a database or an encrypted store by writing
  one adapter.
- **Decide what your logs may hold.** Entries carry trip ids, zones, and country
  names, and release builds print info and up to the platform log. With a real
  location source the live zone is location data: redact it, or raise the release
  console's level. To ship logs off the device, or keep them across launches, write
  a `LogSink` for your crash reporter or a file.

## What is deliberately NOT here

Non-goals that mark the boundary of this implementation:

- **No backend, accounts, or sync** — no GraphQL/Amplify/Cognito, no login.
- **No encryption** — the source app used an encrypted Hive box; this uses plain
  `shared_preferences` so the scheduling logic stays the focus.
- **No real geolocation** — the live-location source is a UI-driven fake; there is no
  GPS, reverse geocoding, or background location.
- **No background processing** — no background fetch / background geolocation; the
  design reschedules at launch and on foreground triggers only.
- **No domain content** — no medical/medication, surveys, or study logic; reminders are
  generic.
- **No localization, app badges, analytics, or branding.**

## License

MIT — see [LICENSE](LICENSE). Uses the open-source
[`timezone`](https://pub.dev/packages/timezone),
[`flutter_local_notifications`](https://pub.dev/packages/flutter_local_notifications),
[`flutter_timezone`](https://pub.dev/packages/flutter_timezone),
[`flutter_riverpod`](https://pub.dev/packages/flutter_riverpod),
[`material_ui`](https://pub.dev/packages/material_ui),
[`shared_preferences`](https://pub.dev/packages/shared_preferences), and
[`clock`](https://pub.dev/packages/clock) packages, fetched as dependencies rather than
vendored here.
