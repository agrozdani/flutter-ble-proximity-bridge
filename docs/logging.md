# Logging and debugging

Every layer of the bridge (Dart, Kotlin, Swift) writes the same kind of log
line, so a run on two phones can be read as one story: what Dart asked for,
what native did, what Herald delivered, what the pipeline decided and why,
and what reached the UI.

- Dart: [`lib/src/logging/`](../lib/src/logging/) (`Log`, `LoggingSetup`)
- Android: [`BridgeLog.kt`](../android/app/src/main/kotlin/com/example/ble_proximity_bridge/BridgeLog.kt)
- iOS: [`BridgeLog.swift`](../ios/Runner/BridgeLog.swift)
- Collecting and merging: [`tool/devlogs.dart`](../tool/devlogs.dart)
- In the app: the **Logs** button (receipt icon) in the app bar

## The line format

```text
2026-11-16 10:15:03.123 I native.pipeline [BLE.BLESensor.DelegateQueue] frame 1A2B3C4D ios st=1 col=2 rev=18 OFFLINE v3 via=5F2A0C11 → frame recorded; reported GONE [newest rev=17 online (read 4.1s ago)]
└──── local wall clock ─┘ │ └─ origin.component ┘ └─ thread / queue ──────────┘ └─ message
                          level: D(ebug) I(nfo) W(arn) E(rror)
```

- **Origin** is `dart` or `native`. Native lines name the thread (Android)
  or dispatch queue (iOS) they were logged on: `main`, `frame-sender`,
  Herald's queues.
- **Peer ids** are always upper-case hex, at least 8 digits, the same form
  the UI shows (`Peer 1A2B3C4D`). Grep for an id to follow one peer
  through both devices' logs.
- **`self=`** marks this device's own id (the Dart `identity` line, native
  `start` lines, every `payload` line). `tool/devlogs.dart merge` uses it to
  tag each id with the device it belongs to.
- **Payloads** are described the same way on both platforms:
  `1A2B3C4D android st=2 col=3 rev=17 online v3` (peer id, sender's
  platform, status code, color index, revision, offline flag, protocol
  version).
- Stack traces follow on indented lines. They belong to the line above
  them: the in-app viewer keeps them with it (and its level), and
  `tool/devlogs.dart merge` keeps them from a log file, from `flutter run`
  output and from a logcat capture.

The format is defined once in
[`log_line.dart`](../lib/src/logging/log_line.dart) and pinned by
[`test/log_test.dart`](../test/log_test.dart); the Kotlin and Swift
`describe` and `peerHex` helpers are pinned against each other by the
native unit tests.

## Where lines go

| | Dart lines | Native lines |
|---|---|---|
| Console | printed (`flutter run` shows them; logcat tag `flutter` on Android). On iOS with a stderr console, native writes them there and Dart does not print them (below) | logcat tag `BPB` (Android); iOS: stderr when launched with `OS_ACTIVITY_DT_MODE` (`flutter run` on a device, Xcode's test runner), otherwise os_log category `BPB` (below) |
| `flutter run` | yes | yes: logcat on Android, stderr on an iOS device, echoed by Dart on the iOS simulator (below) |
| Log file on the device | yes (sent to native) | yes |
| In-app viewer | yes | yes (sent to Dart) |

**The log file** is the complete record of a run, written by native:

| Platform | Path | Pulled by |
|---|---|---|
| Android | `files/logs/bridge.log` in the app's data dir | `adb exec-out run-as com.example.ble_proximity_bridge cat files/logs/bridge.log` (debug builds) |
| iOS | `Documents/logs/bridge.log` in the app container | `xcrun devicectl device copy from ... --domain-type appDataContainer` |

Each launch starts a new file; the previous two are kept as `bridge.1.log`
and `bridge.2.log`, and a file is also rotated if it passes 4 MB. Writes are
synchronous, so the lines before a crash are on disk. Dart lines are sent to
native one at a time as they are logged, not batched, so in the file they
sit next to the native lines of the calls they describe.

**How native lines reach `flutter run`**, from the Flutter tool's source
(`flutter_tools` 3.50.4):

- Android: the tool shows every logcat line from the app's process, so
  `BPB` lines appear on their own. It learns the process id only once it
  connects to the Dart VM; the first few native lines of a launch (the log
  header) are in logcat and the file but not in `flutter run`. logcat cuts
  an entry off at about 4 KB (on a Pixel Tablet, Android 17, `flutter run`
  had the first 4062 characters of a 6086-character line), so the native
  logger sends a stack trace one line per entry and a longer line in
  pieces of 1300 characters, the later ones starting with an indent and
  `…`; `flutter run` then showed that line whole, in five pieces.
  `tool/devlogs.dart merge` joins such pieces back into one line, so the
  line in a capture matches the same line in the log file. The log file and the in-app
  viewer hold it as one line.
- iOS device (iOS 17 or later), Xcode 26 or later, debug and profile: the
  tool launches the app with `xcrun devicectl device process launch
  --terminate-existing --console --environment-variables
  {"OS_ACTIVITY_DT_MODE": "enable"}` (in
  debug, and in profile with `--ios-profile-debugger`, also
  `--start-stopped`, then LLDB attaches) and prints what that console
  outputs (`core_devices.dart`, `_launchAppCommand`). `OS_ACTIVITY_DT_MODE`
  mirrors every os_log message to the app's stderr, `.debug` included, as
  `<time> Runner[pid:tid] [BPB] <line>`. But the tool drops console lines
  with that prefix unless the message starts with `flutter:` or an engine
  tag like `[INFO:` (`_ignorePatterns`; with `-v` they show as trace
  lines). That is why os_log lines never showed in `flutter run` on a
  device. So when `OS_ACTIVITY_DT_MODE` is set, the native logger writes
  each line to stderr as it is, instead of to os_log, and the tool shows it
  once (see `BridgeLog.Console`).
- VS Code: the Dart extension (3.146.0 checked) runs `flutter
  debug_adapter` for Flutter apps, unless `dart.customFlutterDapPath` is
  set. That adapter runs `flutter run --machine`, which prints native lines
  as plain text like Dart's `flutter:` lines, and passes plain text on as
  DAP `output` events (`flutter_adapter.dart`, `handleStdout`); the Debug
  Console shows those.
- If the tool cannot launch with LLDB, or `FLUTTER_LLDB_DEBUGGING=false`,
  it has Xcode run the app instead, through Xcode's scripting `debug`
  command (`bin/xcode_debug.js`; the Runner scheme sets no environment
  variables). The app then gets no `OS_ACTIVITY_DT_MODE` and logs to os_log,
  and `flutter run` shows Dart lines only. With
  `--dart-define=LOG_ECHO_NATIVE=true` it showed each native line once
  (as `flutter: ...`), launch header included.
- iOS simulator: the tool launches with `simctl launch` (no console, no
  `OS_ACTIVITY_DT_MODE`) and only shows os_log messages from the app's main
  executable, and debug builds put the app's code in `Runner.debug.dylib`
  (checked: the lines are in the simulator's log, sent from that dylib). So
  the native logger tells Dart (in its `configure` answer) to print native
  lines there.

The first `native.log` lines of each launch say which way lines go:
`console stderr (OS_ACTIVITY_DT_MODE=enable, SIGPIPE off)` under `flutter
run` on a device, `stderr (OS_ACTIVITY_DT_MODE=YES, SIGPIPE off)` under
Xcode's test runner (tool/ios_ui_test.sh), `console os_log` otherwise.
Checked on an iPad (iPad8,11, iOS 27.2.1, Xcode 27.2, Flutter 3.47.9) and
an iOS 26.4 simulator, 2026-11-16:

| Launch | Console | Native lines shown |
|---|---|---|
| `flutter run` (debug) on the iPad | stderr | once each, launch header included; also after a hot restart. Dart lines too, once each, written by native |
| `flutter run --profile` on the iPad | stderr | once each, launch header included (see below) |
| `flutter debug_adapter` (what VS Code runs), debug, on the iPad | stderr | once each as DAP `output` events (`console` before the app starts, `stdout` after); also after a hot restart |
| VS Code, F5, debug, on the iPad | stderr | once each in the Debug Console, launch header included |
| Xcode's Run button, debug, on the iPad | os_log | once each in Xcode's console, launch header included |
| `flutter run` with `FLUTTER_LLDB_DEBUGGING=false` (Xcode runs the app) | os_log | not in `flutter run`, even with `-v`; once each with `LOG_ECHO_NATIVE=true` |
| XCUITest profile build on the iPad | stderr | not shown by xcodebuild; the log file is complete |
| `devicectl device process launch`, no console | os_log | nowhere live; in the log file |
| `flutter run` on the simulator | os_log | once each, printed by Dart (`flutter: ...`) |

While the variable is set our lines are not in os_log, so Console.app and
`log stream` do not see them; the log file has them all.

**A console nobody reads.** A write to stderr waits until someone reads it.
Under Xcode's test runner 1 MB went out in 51 ms, and after `flutter run`
and its devicectl were killed the app kept running (it wrote a 2 KB line
every 5 s for the 2 min 40 s it was watched). But with the Mac's devicectl
console process paused (`kill -STOP`; `flutter run` on the iPad,
2026-11-16), the app took about 1.2 MB of native log lines and then stood
still, Dart and the UI included, for the 3 min 16 s until the process was
resumed: the logger wrote to stderr on the thread that logged, here the
main thread, and Dart stopped answering with it (its VM service too).
Dart's own `print` waited the same way: with the console paused again,
1500 printed lines of 1 KB went out and the next ones did not, until the
resume.

So with a stderr console, nothing in the logging system writes to it on a
thread of the app:

- The native logger only queues a line (`BridgeLog.ConsoleWriter`); one
  background queue does the writing. Up to 256 KB wait for the reader.
  Lines beyond that are left out of the console (never of the log file)
  until the queue is half empty, and the next line is preceded by
  `W native.log [console] N line(s) left out of this console, ...`. A burst
  faster than the reader does the same: 2.4 MB logged within a second left
  lines out although `flutter run` was reading. At the rate this app logs
  (about 0.5 KB a second in the mock run watched) no line was left out.
- Dart does not print its lines there. Native says so in its `configure`
  answer (`printsDart`), Dart marks each line it forwards as `printed` or
  not, and native writes the unprinted ones to the console through the same
  queue. In `flutter run` these lines have no `flutter:` prefix; the few
  Dart logs before the answer arrives (the `dart start` header) are printed
  by Dart and have it. Each line still shows once.

Checked on the iPad with the same paused console: 1.2 MB of native lines
and 1 MB of Dart log lines went through the logger while the app kept
running (Dart answered and mock sightings kept arriving for the 56 s the
console stayed paused), and after the resume `flutter run` showed four
notes (705 lines left out) and went on with live lines. What can still wait on a console
nobody reads is anything else that writes to stderr or os_log from the
app: a plain `print`/`debugPrint` outside `Log`, Flutter's own error dump,
and Herald's logging (at `fault` only its faults; `HERALD_LOG=debug` is
verbose). On Android this does not arise: liblog sends an entry to logd on
a non-blocking socket and drops it when logd is overloaded (AOSP main,
`system/logging/liblog/logd_writer.cpp`).

SIGPIPE is ignored in the app in every launch checked (`SIG_IGN` before
the logger starts, under `flutter run`, Xcode's test runner and a plain
devicectl launch); the console's fd also has `F_SETNOSIGPIPE` set, shown
as `SIGPIPE off` in the `console` line, in case that changes. Problems
with the log file itself (it cannot be opened or written) are logged as
errors, so they reach the console.

In profile the tool shows console output only after devicectl prints
`Waiting for the application to terminate` (`launchAppAndStreamLogs`), and
without `--start-stopped` the app may already be logging by then. The
launch header did show in the profile run checked, but lines written that
early are not guaranteed to.

VS Code's Debug Console (F5 on the iPad, debug, 2026-11-16) showed each
native line once without a `flutter:` prefix, from the launch header and
`console stderr` line on. Xcode's Run button
(debug, on the iPad, same day) gave the app no `OS_ACTIVITY_DT_MODE`: it
logged `console os_log`, and Xcode's console showed each native line once,
as an os_log entry (category `BPB`, library `Runner.debug.dylib`).

`d` (detach) in `flutter run` does not leave the app running on this path:
the tool's shutdown hook runs `devicectl device process terminate` on it.
`flutter attach` to a debug app whose `flutter run` was killed found two
advertised VM services and stopped ("There are multiple Dart VM Services
available", then "connection to device ended too early"); with
`--device-vmservice-port` it attached and hot-restarted the app, but showed
none of the app's lines, Dart or native, though the log file has them.

## Levels and switches

Debug and profile builds log at debug level; release builds at info. Build
switches (`flutter run --dart-define=NAME=value`):

| Switch | Values | Default |
|---|---|---|
| `LOG_LEVEL` | `debug` `info` `warn` `error` | `debug`; `info` in release |
| `HERALD_LOG` | `off` `fault` `info` `debug` | `fault`; `off` in release |
| `LOG_ECHO_NATIVE` | `true` | off; Dart echoes on its own only on the iOS simulator. Set it only for a console that shows no native lines (such as `flutter run` when Xcode runs the app, above): under a normal `flutter run` on Android or an iOS device each native line would print twice |

Herald's own logging is separate from ours. It goes to logcat (tags like
`Sensor::BLE.ConcreteBLEReceiver`) / os_log (subsystem `Sensor`), and to
Herald's own `log.txt` (Android: `Android/media/<package>/Sensor/log.txt`; iOS:
`Documents/log.txt`), not to `bridge.log`. Its Android file stamps lines in
UTC, its iOS file in local time (seen side by side on a Pixel and an iPad:
both files start at their Herald host's start, 5 hours apart on the
Pixel). At `fault` it only logs what
Herald treats as an error or an unexpected state (around 60 places in its
iOS source); `debug` logs every scan, connection and read and is very
verbose. Some faults are expected with this bridge: it reuses one Herald
host across stop/start, so lines like `start, transmitter already enabled to
follow bluetooth state` or `stop denied, already stopped` are normal, and on
a simulator `scan failed, bluetooth is not powered on` is too.

## Components

| Component | What it tells you |
|---|---|
| `dart.app` | Launch header (build mode, OS, levels), lifecycle changes (`resumed`, `paused`, ...) |
| `dart.bridge` | `identity self=...`; every `start #n` / `stop #n` (n is the generation), each step of the handshake with timings, supersession, failures, phase changes |
| `dart.channel` | Every method call to native: `→ start ...`, `← start ok 12ms` / `← ... failed code: message` |
| `dart.events` | `ready`, `gone`, unknown event types, stream errors, undecodable events |
| `dart.peers` | `+` a peer appeared, `~` its status/color/device/distance bucket changed, `-` removed (goodbye; on Android also because its device has a new id; or evicted after 20 s of silence, 90 s on Android) |
| `dart.status` | This device's status/color changes and whether they were pushed |
| `dart.permissions` | Android permission results, per permission |
| `dart.stats` | Every 15 s while not idle: phase, events received (`+since last/total`), the peer list with age |
| `dart.flutter` / `dart.dart` | Uncaught framework / async errors with stack |
| `native.log` | Header: pid, app version, device, OS, file path; configuration |
| `native.method` | Every method call native received, and every rejection with its code |
| `native.service` / `native.controller` | Android service lifecycle (created, start command `#n`, superseded, destroyed); iOS controller start/stop |
| `native.activity` / `native.app` | Flutter engine attached; Android activity destroyed (the service may live on) |
| `native.host` | Herald host built / resumed / rebuilt, quiesced, stopped (or left running because a start raced in) |
| `native.frame` | Goodbye/hello frames sent, with the payload and (Android) how long the blocking send took |
| `native.payload` | Every change to what this device broadcasts, with its new revision |
| `native.pipeline` | Herald callbacks and what `FrameOverrides` decided (below) |
| `native.ble` | Bluetooth state from Herald, iOS authorization, Android permissions at start |
| `native.emit` | Every sighting sent to Dart with RSSI → median → smoothed → bucket and the cutoff set; `gone`, `ready`, errors |
| `native.sink` | Dart subscribing/cancelling, the Android parked-sink handoff, events dropped because nobody listened |
| `native.mock` | Mock source started |
| `native.stats` | Every 15 s while a source or host is up: mode, host, Bluetooth state, sink, our payload, Herald callback counts, events sent to Dart; then one line per known peer |
| `native.crash` | Uncaught exception (Android: any thread; iOS: Objective-C exceptions only) |

## The pipeline line

The one most bugs are found with. Each Herald callback that carries a
payload is logged with where it came from, what it said, what
`FrameOverrides` decided, what was reported, and what it was compared
with:

```text
<source> <payload> [rssi=..] via=<Herald target> → <verdict>; <outcome> [<what was remembered>]
```

- **source**: `read` (fresh GATT read), `frame` (goodbye/hello pushed by the
  peer), `cached` (Herald's stored copy, with an RSSI reading, or relayed).
- **via**: Herald's id for the remote device. On Android it is the
  Bluetooth address; Herald for iOS assigns its own random UUID (shown
  shortened), so it only matches Herald's own logs.
- **outcome**: `reported as a sighting`, `reported GONE`, `nothing
  reported`, or `stopped, so not reported` (the bridge is stopped but the
  decision is still recorded).

| Verdict | Meaning |
|---|---|
| `frame recorded` | A goodbye/hello frame now outvotes cached copies (30 s; 5 s for an iPhone's goodbye) |
| `dropped: older than the newest revision` | A frame or read older than one already seen (late goodbye, overtaken read, stale relay) |
| `accepted` | Taken as it is |
| `accepted; ends the frame's override` | A fresh read replaced the frame |
| `accepted: newer than the frame, which it ends` | Herald's copy is newer than the frame |
| `ignored: the peer's goodbye frame outvotes it` | A cached online copy of a peer that said goodbye |
| `replaced by the peer's hello frame` | A cached (often offline) copy of a peer that said hello |
| `replaced by the newest payload (it is older)` | A cached copy older than the newest online payload |
| `accepted: older, but the goodbye ran out ...` | Readings after a goodbye expired: likely a restart whose hello was lost |
| `ignored: older than a read that said offline` | A relayed copy older than a fresh offline read |

On Android, a read that returns a new id from a device last read under
another id gets its own line before the usual one: `read <payload> via=<address> →
replaces <old id>, read from that device 89.5s ago; <old id> reported GONE`.
The old id is removed in Dart with `removed: its device has a new id`
([android.md](android.md#a-new-id-from-the-same-device)).

To keep the volume down, the most common case, a cached payload accepted
as it is while running, is not logged by the pipeline; `native.emit` logs
that sighting with its distance. Frames, departures and every override
are logged at info; plain accepted reads, own payloads, relays and detects
at debug.

## The stats lines

```text
I native.stats [main] mode=BLE host=up bt=?/adapter on sink=on self=1A2B3C4D st=3 col=0 rev=4 online | herald: read=1 cached=14 detect=1 readAccepted=1 cachedAccepted=14 | to dart: peer=+14/120
I native.stats [main]   peer 0B5EAFE7 smooth=-71.4 n=12 → 1.5m last sample 1.0s ago | newest rev=9 online (read 6.2s ago)
I dart.stats phase=running mock=false gen=3 events peer=+15/121 gone=+0/0 ready=+0/1 error=+0/0 | peers=1: 0B5EAFE7 Near -71dBm busy/3 android seen 0.4s ago
```

- `herald:` counts the callbacks since the last line (`read`, `frame`,
  `cached`, `shared`, `detect`, `rssiOnly`, `malformed`, `own`,
  `ownPrevious`: a payload with one of this device's earlier ids, see
  [architecture.md](architecture.md#known-limitations)) and each verdict; `whileStopped` counts callbacks after a stop, `replaced` (Android)
  old ids retired because their device now has a new one.
- `to dart: peer=+14/120` is events sent since the last line / in total;
  `nosink` counts events dropped because Dart was not listening. Compare
  with `dart.stats events`: native's sent count and Dart's received count
  should match (the two timers are not in step, so compare totals). After
  a stop native may be one or two ahead: an event native sent as Dart
  cancelled is dropped, so that it can't reach the next session
  (`ProximityEventChannel`).
- `bt=` is the last Bluetooth state Herald reported (`?` until it reports
  one: it does so when the state changes) and, on Android, what the
  adapter says right now. iOS has no second source: check the
  `native.ble authorization` line.
- A stopped host that hears nothing logs no stats line.

## Collecting logs

`tool/devlogs.dart` finds Android devices and emulators (adb), iPhones and
iPads (devicectl, Xcode 15+) and booted simulators:

```bash
dart run tool/devlogs.dart devices
```

**Live, while testing.** `flutter run` per device, each in its own terminal,
with a copy of the output:

```bash
flutter run -d <device-id> 2>&1 | tee logs/live/<label>.log
```

For Android, the whole logcat of the app's process (also Herald's lines and
anything Android's Bluetooth stack logs for the app; it re-attaches when the
app restarts):

```bash
dart run tool/devlogs.dart logcat -d <serial>
```

For an iPhone that is not under `flutter run` (a profile or release build,
or launched from the home screen), new lines of its log file every few
seconds:

```bash
dart run tool/devlogs.dart follow -d <udid>
```

**After a test.** Pull everything from every connected device, and merge:

```bash
dart run tool/devlogs.dart pull
```

This writes `logs/<date-time>/`: one `<label>.log` per device (its launches
in order), the raw files (including Herald's `log.txt`, Android's crash
buffer, and the app's iOS crash reports), and `merged.log`, one timeline of
all devices:

```text
10:15:03.120 Pixel-7      I native.frame [frame-sender] sending goodbye 0B5EAFE7 android st=3 col=0 rev=5 OFFLINE v3 to recent peers
10:15:03.180 Andis-iPhone I native.pipeline [BLE.BLESensor.DelegateQueue] frame 0B5EAFE7«Pixel-7» android ... → frame recorded; reported GONE [...]
10:15:03.182 Andis-iPhone I dart.peers - 0B5EAFE7«Pixel-7» removed: goodbye (listed for 42.0s)
```

Any files can be merged, pulled or captured, in any mix; a line that
appears in two of them (a pulled file and a `flutter run` capture of the
same device, given the same label) is kept once, while a line that one
file holds twice (the same event twice within a millisecond) stays two:

```bash
dart run tool/devlogs.dart merge --level I phone=logs/x/Pixel-7.log phone=logs/live/pixel.log ipad=logs/x/iPad.log
```

The times are each device's wall clock. Phones normally set theirs from
the network, but nothing synchronizes them with each other, so ordering
across devices is only as good as their clocks agree.

Pulling needs: on Android a debug build (`run-as`); on iOS the device
unlocked and reachable by devicectl (cable, or the same network), and a
development-signed build.

**In the app.** The Logs screen shows the last 5000 lines from both sides,
filterable by level, origin and text, with a button to copy what is shown
(on iOS, Universal Clipboard pastes it on the Mac). It follows new lines
until you scroll back; the button at the top (pause / arrow down) stops and
resumes following. Once the 5000 lines are full, every new line drops the
oldest, so the list still moves up while you read back. Use it when the
phones are away from the computer, e.g. for distance tests.

## Debugging playbook

| Symptom | Look at |
|---|---|
| A peer never appears | Its sender: `native.payload` / `native.host started` (is it broadcasting?). The receiver: `native.ble` (`bluetooth state off`, iOS `authorization DENIED`, Android `permissions ... DENIED`), `native.stats herald:` (no `detect`/`read`/`cached` at all means Herald hears nothing), `native.pipeline ... own payload` (both devices using the same id) |
| A peer appears on one device only | Both devices' `native.stats herald:` counts; the silent side's `native.ble` and Herald's faults in logcat / `log.txt` |
| A peer flickers or vanishes | `dart.peers -` says why: `goodbye` or `evicted: silent for ...`. Before an eviction, `native.stats` shows how long ago its last sample was. On an Android receiver, `herald: none` for most of each minute with Herald `taskConnectDevice, connect timeout` warnings in between is Herald's scan cycle ([android.md](android.md#herald-listens-in-bursts)) |
| A stopped peer lingers (ghost) | The receiver's `native.pipeline` lines for that id after the sender's `native.frame sending goodbye`: was the frame received (`frame ... reported GONE`)? Are later cached copies `ignored: the peer's goodbye frame outvotes it`, or `accepted`? |
| A restarted peer stays hidden | Receiver: `ignored: the peer's goodbye frame outvotes it` until the frame runs out, then `accepted: older, but the goodbye ran out`; or a `read ... online` |
| A status change does not show | Sender: `native.payload broadcast now ... rev=N`. Receiver: a `read` with that revision within ~15 s, then `dart.peers ~ ... status` |
| The distance looks wrong | `native.emit`: raw `rssi`, `median`, `smooth`, which cutoff set (`iosCutoffs` / `androidCutoffs`, chosen by the sender's platform) and the bucket |
| Start hangs or fails | `dart.bridge start #n ...` with timings; `failed ... (no ready event)` means no `ready` within 10 s: look for `native.service start command #n ... superseded`, `start failed: ...`, `foreground promotion failed`, `native.emit error` |
| The UI does not update | `native.stats to dart` vs `dart.stats events`; `native.sink` (`Dart is not listening`, `sink=OFF`) |
| Android stops in the background | `native.service destroyed`, then `dart.events stream error` and on resume `dart.bridge app resumed after a failure: retrying start` |
| A crash | `native.crash` / `dart.flutter` / `dart.dart` lines at the end of the file; Android `logcat-crash.txt`, iOS `.ips` crash reports from `pull` |
