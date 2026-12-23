# Flutter ↔ Native BLE Proximity Bridge

![Flutter](https://img.shields.io/badge/Flutter-3.x-02569B?logo=flutter&logoColor=white)
![Platforms](https://img.shields.io/badge/platforms-Android%20%7C%20iOS-555)
![BLE](https://img.shields.io/badge/BLE-Herald%202.2.0-3DA639)
![License](https://img.shields.io/badge/license-MIT-blue)

A reference implementation of a **production-quality bridge between Flutter and
native BLE code** on Android and iOS. Each device broadcasts a small status
payload (an emoji status + a color) over Bluetooth Low Energy; nearby devices
discover each other and show a live list with smoothed distance estimates.

The project demonstrates the full path from Dart to Kotlin/Swift over platform
channels: a binary wire format shared byte-for-byte across both native
platforms, RSSI smoothed into displayable distance estimates, and the lifecycle
and threading handling that real BLE integrations require.

The BLE transport is the open-source [Herald](https://heraldprox.io) library
(Apache 2.0). Everything else — the channel design, the payload codec, the
distance pipeline, the threading and lifecycle handling — is implemented in
this repository and documented as reusable patterns.

## What this project demonstrates

The focus is the bridge itself rather than the demo UI on top of it. Each
pattern below addresses a problem that arises when native BLE sits behind a
Flutter interface, paired with an implementation that can be adapted directly.

| Pattern | Problem it solves | Where |
|---|---|---|
| Command channel + event stream split | Two-way bridge without tangling request/response and push semantics | [channel-contract.md](docs/channel-contract.md) |
| Ready handshake with replay | Dart must not race native initialization; late subscribers must not miss the signal | [architecture.md](docs/architecture.md) |
| Pending-sink handoff | Flutter can subscribe before the Android service exists | [android.md](docs/android.md) |
| Locked sink + main-thread delivery | BLE callbacks arrive on worker threads; Flutter sinks are main-thread-only and can detach at any time | both platform docs |
| Symmetric binary payload codec | One 16-byte wire format encoded/decoded identically in Kotlin and Swift | [channel-contract.md](docs/channel-contract.md) |
| Median → Kalman → bucket distance pipeline | Raw RSSI is far too noisy to display directly | [architecture.md](docs/architecture.md) |
| Single long-lived BLE host | BLE stacks neither stop cleanly on demand nor survive rebuild races | [architecture.md](docs/architecture.md#stopping-is-a-protocol-problem) |
| Protocol-level goodbye/hello | A stopped peripheral can't disconnect its centrals — peers would see a ghost | [architecture.md](docs/architecture.md#stopping-is-a-protocol-problem) |
| Frame-over-cache precedence | The BLE library keeps reporting the payload it last *read*, which would overrule a goodbye/hello that just arrived | [architecture.md](docs/architecture.md#stopping-is-a-protocol-problem) |
| Payload revisions | Arrival order can't tell an old payload from a new one: frames arrive late, relays hold old copies | [channel-contract.md](docs/channel-contract.md#wire-payload-ble) |
| Foreground service for background BLE | Android kills background scanning without one | [android.md](docs/android.md) |
| Bluetooth background modes | iOS suspends a backgrounded app's BLE work without them | [ios.md](docs/ios.md) |
| Transport-agnostic mock source | The full bridge runs on simulators with zero Bluetooth | [architecture.md](docs/architecture.md) |

## The hard problem: stopping cleanly

Most BLE examples stop at scan, connect, read a characteristic. The harder
problem — and the one this project is largely built around — is stopping
cleanly.

When a device stops, it should disappear from every other device's list. It
does not. Herald holds GATT connections between iPhones open, and a
`CBPeripheralManager` (iOS) has no API to disconnect a central already
connected to it. A stopped Herald stack keeps answering payload reads over
the surviving link, and the peer on the other end re-reads the payload on a
timer and reports every successful read. Peers therefore continue to see a
"stopped" iPhone, with its last status — a ghost peer that lingers
indefinitely.

```mermaid
sequenceDiagram
    participant A as Peer A (stopping)
    participant B as Peer B (still watching)

    Note over A,B: A and B hold a live GATT connection
    A->>A: user taps Stop
    Note over A: the radio cannot disconnect B,<br/>so the link survives
    loop with no goodbye
        B->>A: re-read payload over the live link
        A-->>B: unchanged payload (the stopped stack still answers)
        Note over B: every read counts as a sighting —<br/>A lingers as a ghost peer
    end
    rect rgb(223, 240, 216)
        A->>B: goodbye frame (offline flag)<br/>via Herald immediateSendAll
        B->>B: emit {type:"gone"} → remove A immediately
    end
```

The solution is to treat "stopped" as a protocol state rather than a radio
state: the device flags its payload offline and pushes a goodbye frame to its
peers, with payload re-reads and staleness eviction as fallbacks for peers the
frame does not reach — including every Android receiver, since Herald 2.2.0
for Android does not deliver these frames. The full reasoning — including why
the Herald host must be reused rather than rebuilt, and the limits of each
net — is in
[architecture.md → Stopping is a protocol problem](docs/architecture.md#stopping-is-a-protocol-problem).

## Background concepts

The two collapsible sections below summarize the Bluetooth Low Energy and
platform-channel concepts that the rest of the document assumes. Skip them if
the material is already familiar and continue to
[Architecture at a glance](#architecture-at-a-glance).

<details>
<summary><b>Bluetooth Low Energy concepts</b> — central/peripheral roles, GATT, RSSI, and why RSSI isn't distance</summary>

<br/>

**Central and peripheral.** In BLE, a *peripheral* advertises its presence and
serves data, while a *central* scans for advertisements, connects, and reads
data — a heart-rate strap is a peripheral, the phone reading it is a central.
In this application every device acts as **both simultaneously**: advertising
itself and scanning for others. Herald runs both roles concurrently.

```mermaid
flowchart LR
    subgraph PA["Phone A"]
        A1["Peripheral<br/>advertises service UUID<br/>serves 16-byte payload"]
        A2["Central<br/>scans + connects<br/>reads payload + RSSI"]
    end
    subgraph PB["Phone B"]
        B1["Peripheral<br/>advertises service UUID<br/>serves 16-byte payload"]
        B2["Central<br/>scans + connects<br/>reads payload + RSSI"]
    end
    A2 -. reads .-> B1
    B2 -. reads .-> A1
```

**GATT and the payload.** Once connected, devices exchange data through **GATT**
(Generic Attribute Profile): a peripheral exposes *services*, each containing
*characteristics* — named values that can be read, written, or subscribed to.
Herald abstracts most of this away. The relevant term is *payload*: the small
block of bytes a peer serves to any device that reads it. Here the payload is a
fixed **16 bytes** — a peer id, a status, a color, the originating platform, a
flags byte, and a protocol version.

**Service UUID as a discovery filter.** A BLE service is identified by a UUID.
This project uses the *session id* as the advertised service UUID, so a central
only discovers peripherals advertising that same UUID. Devices sharing a session
id find each other; devices with different ids are mutually invisible. This
scopes discovery to devices running the app in the same session.

**RSSI is signal strength, not distance.** Each time a central detects a
peripheral it receives an **RSSI** value (Received Signal Strength Indicator, in
dBm — a negative number such as `-65`). Shorter distances tend to produce a
stronger (less negative) signal, which makes RSSI the only distance cue BLE
provides. It is also **highly noisy**: reflections, a hand over the antenna,
body shadowing, and radio-chip differences move it by several dB at a *fixed*
distance. Two devices 30 cm apart can briefly report the same RSSI as two
devices 3 m apart. For that reason the app never displays raw meters — it
smooths RSSI heavily and maps the result to coarse buckets (*Immediate / Near /
Medium / Far*). RSSI alone does not support metre- or centimetre-level distance.
See [Distance estimation](docs/architecture.md#distance-estimation).

</details>

<details>
<summary><b>Platform channels</b> — MethodChannel vs EventChannel, and the contract across the language boundary</summary>

<br/>

Dart cannot call Kotlin or Swift directly. The two sides exchange
**asynchronous messages** over named **platform channels**, with the Flutter
engine serializing arguments through a standard codec (ints, doubles, strings,
bools, lists, maps). Two channel types exist, each suited to a different
interaction shape.

```mermaid
flowchart LR
    Dart["Dart"]
    Native["Native · Kotlin / Swift"]
    Dart -- "MethodChannel · commands<br/>start · stop · updateStatus · forgetPeer" --> Native
    Native -- "EventChannel · push stream<br/>ready · peer · gone" --> Dart
```

- **`MethodChannel` — request/response.** Dart invokes a named method and awaits
  a single result or error. Suited to **commands** ("start", "stop", "update
  status"): low frequency, each call expects a reply.
- **`EventChannel` — one-way stream.** Native pushes events, Dart listens.
  Suited to **telemetry** (a peer was seen, a peer left): high frequency,
  bursty, fire-and-forget, started and stopped with the BLE stack.

Routing both shapes through a single mechanism leads to either polling or
synthetic "responses", so this bridge uses **one of each**: a MethodChannel for
outbound commands and an EventChannel for the inbound stream. See
[the two-channel design](docs/architecture.md#the-two-channel-design).

**There is no compile-time checking across the boundary.** The channel name
`"ble_proximity_bridge/methods"`, the method name `"start"`, and the argument
key `"sessionId"` are plain strings that must match on both sides; a mismatch
surfaces only at runtime. The safeguards are a single constants file per
language, the [contract document](docs/channel-contract.md), and a Dart test
that pins the wire names ([channel-contract test](test/proximity_method_channel_test.dart)).

> **On Pigeon.** [Pigeon](https://pub.dev/packages/pigeon) code-generates
> type-safe channel bindings and is the appropriate choice for most production
> apps. The channels here are written by hand deliberately: seeing the
> underlying mechanics — the sink lifecycle, the codec edge cases, the
> threading — makes Pigeon's generated output legible rather than opaque.

</details>

## Why Herald

[Herald](https://heraldprox.io) is an open-source (Apache 2.0) BLE proximity
library, originally built for COVID-19 contact tracing — a context that demanded
reliable phone-to-phone detection across iOS and Android, including in the
background. That heritage maps directly onto the requirements of a proximity
app. Building equivalent functionality on raw `CoreBluetooth` / Android BLE — or
on a scanner-oriented package such as `flutter_blue_plus` — means reimplementing
the parts Herald already provides:

- **Symmetric central + peripheral** running at once, so every device both
  advertises and discovers — the half that single-role examples omit.
- **Continuous RSSI** sampling tied to a peer's payload, not a single reading at
  connect time.
- **A payload-supplier abstraction** (`PayloadDataSupplier`) — a clear seam for
  injecting a custom [16-byte format](docs/channel-contract.md#wire-payload-ble).
- **Payload sharing / relay** to work around iOS background advertising limits:
  a backgrounded iPhone stops advertising its service UUID in the normal packet,
  so two iPhones may not see each other directly — an Android device in range
  can relay payloads between them (Herald's `didShare`).

Herald is used strictly as the **transport**; the bridge, codec, and distance
logic are built on top. Replacing it with a different BLE library would affect
only the native host classes — the channel contract and the entire Dart side
are unaffected.

## Architecture at a glance

```mermaid
flowchart LR
    subgraph Flutter["Flutter · Dart"]
        direction TB
        UI["UI (Riverpod widgets)"]
        BC["BridgeController<br/>lifecycle + handshake"]
        PC["PeersController<br/>aggregate + evict"]
        MC["ProximityMethodChannel"]
        EC["ProximityEventChannel"]
        UI --> BC
        BC --> MC
        EC --> BC
        BC --> PC
        PC --> UI
    end

    subgraph Native["Native · Kotlin / Swift"]
        direction TB
        Dispatch["MainActivity / AppDelegate<br/>channel registration + dispatch"]
        Host["ProximityService / ProximityController<br/>host + sightings"]
        Pipeline["PayloadPipeline<br/>Herald delegate + FrameOverrides"]
        Codec["StatusPayloadSupplier<br/>16-byte codec"]
        Dist["DistanceEstimator<br/>median → Kalman → bucket"]
        Mock["MockPeerSource"]
        Herald["Herald SensorArray"]
        Dispatch --> Host
        Herald --> Pipeline
        Pipeline --> Host
        Mock --> Host
        Host --> Dist
        Herald <--> Codec
    end

    MC -- "ble_proximity_bridge/methods" --> Dispatch
    Host -- "ble_proximity_bridge/events" --> EC
```

The system divides into four layers:

1. **UI + state (Riverpod).** Widgets render whatever the controllers hold and
   never touch a channel directly.
2. **Bridge wrappers.** `ProximityMethodChannel` / `ProximityEventChannel` are
   thin typed wrappers over the raw channels, keeping the string names in one
   place and allowing tests to inject fakes.
3. **The channels.** One `MethodChannel` carries commands out (`start`, `stop`,
   `updateStatus`, `forgetPeer`); one `EventChannel` streams events back
   (`ready` handshake, `peer` sightings, `gone` goodbyes).
4. **Native host + transport.** The host feeds both the real Herald stack and
   the mock source through the **same** sighting pipeline, so everything
   downstream — distance estimation, threading, event encoding, Dart state,
   UI — is identical regardless of transport. This is what makes mock mode a
   genuine exercise of the whole bridge rather than a bypass of it.

## The start handshake

`start` returning `true` indicates only that the native side **accepted** the
request — BLE initialization continues asynchronously. Dart must not push a
status update into a half-initialized stack, so readiness is signaled
explicitly with a `ready` event, and Dart waits for it (with a timeout) before
proceeding.

```mermaid
sequenceDiagram
    participant BC as BridgeController (Dart)
    participant N as Native host

    BC->>N: subscribe to EventChannel
    Note over BC,N: onListen — native stores the event sink
    BC->>N: start(sessionId, peerId, mock)  [MethodChannel]
    N-->>BC: {type:"ready"}  [EventChannel]
    BC->>N: updateStatus(status, color)  [MethodChannel]
    Note over BC: phase = running
```

Dart subscribes **before** calling `start` so the `ready` event cannot be
missed, and native **re-sends** `ready` to any late subscriber (e.g. after a
hot restart, or when the app is reopened while native kept running). The handshake is therefore race-proof from both ends; the full
treatment, including the ordering analysis, is in
[architecture.md → The ready handshake](docs/architecture.md#the-ready-handshake).

## Requirements & setup

| Platform | Minimum OS | Real BLE? | Runs mock mode? |
|---|---|---|---|
| Android phone | 7.0 (API 24, Flutter's default `minSdk`; Herald itself supports API 21+) | ✅ yes | ✅ yes |
| Android emulator | — | ❌ no BLE radio | ✅ yes |
| iPhone | iOS 15.5+ | ✅ yes | ✅ yes |
| iOS simulator | — | ❌ no Bluetooth at all | ✅ yes |

Toolchain: **Flutter 3.50 or later** (Dart SDK `^3.14.0`; the Material widgets
come from the `material_ui` package, which replaces the deprecated
`package:flutter/material.dart`), Xcode 26 or later (builds with Xcode 27) /
CocoaPods for iOS, Android Studio / SDK for Android (SDK Platform 37
installed; `permission_handler` requires `compileSdk 37`). The project builds with AGP
9.3.1 and Gradle 9.5.0, the oldest versions Flutter 3.50 accepts without a
deprecation warning.

```bash
flutter pub get
flutter run            # Android: also runs on an emulator (mock mode)
```

For iOS, install pods once (Flutter usually does this on the first build):

```bash
cd ios && pod install
```

> **Note for iOS builds:** the `Podfile`'s `post_install` hook patches two
> Herald 2.2.0 source files during `pod install`: a crash fix for
> `immediateSendAll` (which this bridge uses for its goodbye/hello frames), and
> a rewrite of one statistics file that trips the Swift 6.3 (Xcode 26.4)
> type-checker. Both are idempotent and do nothing once Herald changes the
> code. Details in [ios.md → The Herald patches](docs/ios.md#the-herald-patches).

## Running the demo

**Mock mode (no hardware, any simulator or emulator).** In debug builds the
**Mock peers** toggle is on by default: press **Start** and three synthetic
peers appear with drifting distance estimates — no Bluetooth, no permissions.
Because the mock source feeds the real bridge pipeline, this exercises the
channels, codec path, threading, and Dart state end to end.

**Real BLE (two physical devices).** Run the app on **two phones**, switch the
mock toggle off, and press **Start** on both. Grant the Bluetooth permissions
when prompted. Both devices use the same demo session id (`kDemoSessionId`) and
discover each other automatically — select different statuses and colors,
observe them propagate, then move the devices apart and watch the distance
bucket change.

**Logs.** Dart, Kotlin and Swift all log in one line format, shown by
`flutter run`, written to a log file on each device and viewable in the app
(the receipt icon). After a test, `dart run tool/devlogs.dart pull` copies
the logs from every connected device and merges them into one timeline. See
[docs/logging.md](docs/logging.md), which also has a debugging playbook.

## Repository layout

```
lib/src/bridge/      Channel names (the contract) + typed channel wrappers
lib/src/logging/     Log line format, Dart logger, wiring to the native logger
lib/src/models/      Peer, sighting events, broadcast status
lib/src/providers/   Riverpod: bridge lifecycle, peer aggregation, status
lib/src/ui/          Example UI: status picker, peer list, permissions, log viewer
android/.../         MainActivity, ProximityService, codec, estimator, mock   ┐ mirror
ios/Runner/          AppDelegate, ProximityController, codec, estimator, mock  ┘ each other
docs/                Architecture, channel contract, platform deep-dives, logging
test/                Event decoding + channel contract + bridge + log format tests
tool/devlogs.dart    Pulls, follows and merges the logs of connected devices
```

The Android and iOS folders are deliberate mirrors: `ProximityService.kt` ↔
`ProximityController.swift`, `StatusPayloadSupplier.kt` ↔ `.swift`,
`DistanceEstimator.kt` ↔ `.swift`, and so on. Reading a file on one platform
indicates what to look for on the other.

## Where to start reading

Each entry lists the files to read in order for a given topic, arranged from the
most approachable to the most involved.

- **Run the demo.** Run mock mode, then read
  [`home_screen.dart`](lib/src/ui/home_screen.dart) for how the UI drives
  start/stop and renders the peer list.
- **Dart → native commands.** Follow
  [`channel_names.dart`](lib/src/bridge/channel_names.dart) →
  [`proximity_method_channel.dart`](lib/src/bridge/proximity_method_channel.dart)
  → [`bridge_provider.dart`](lib/src/providers/bridge_provider.dart) → the
  `handleStart` dispatch in
  [`MainActivity.kt`](android/app/src/main/kotlin/com/example/ble_proximity_bridge/MainActivity.kt)
  / [`AppDelegate.swift`](ios/Runner/AppDelegate.swift).
- **Native → Dart events.** Read
  [`proximity_event_channel.dart`](lib/src/bridge/proximity_event_channel.dart)
  and [`bridge_event.dart`](lib/src/models/bridge_event.dart), then
  [`PayloadPipeline.kt`](android/app/src/main/kotlin/com/example/ble_proximity_bridge/PayloadPipeline.kt)
  / [`PayloadPipeline.swift`](ios/Runner/PayloadPipeline.swift), which turns
  Herald's callbacks into sightings, and the `emit`/sink handling in
  [`ProximityService.kt`](android/app/src/main/kotlin/com/example/ble_proximity_bridge/ProximityService.kt)
  / [`ProximityController.swift`](ios/Runner/ProximityController.swift).
- **Payload encoding.** Compare
  [`StatusPayloadSupplier.kt`](android/app/src/main/kotlin/com/example/ble_proximity_bridge/StatusPayloadSupplier.kt)
  and [`StatusPayloadSupplier.swift`](ios/Runner/StatusPayloadSupplier.swift)
  against the [wire format table](docs/channel-contract.md#wire-payload-ble).
- **Distance estimation.**
  [`DistanceEstimator`](android/app/src/main/kotlin/com/example/ble_proximity_bridge/DistanceEstimator.kt)
  and [`KalmanFilter1D`](android/app/src/main/kotlin/com/example/ble_proximity_bridge/KalmanFilter1D.kt),
  explained in [Distance estimation](docs/architecture.md#distance-estimation).
- **Lifecycle, threading, and clean shutdown.** [architecture.md](docs/architecture.md):
  the ready handshake, the threading model, lifecycle, and the
  [stop-is-a-protocol-problem](docs/architecture.md#stopping-is-a-protocol-problem)
  discussion, plus the platform deep-dives ([Android](docs/android.md),
  [iOS](docs/ios.md)).

## Testing

```bash
flutter test
```

```bash
cd android && ./gradlew :app:testDebugUnitTest
```

The iOS unit tests live in the `RunnerTests` target (`ios/RunnerTests/`); run
them from Xcode, or with `xcodebuild test -workspace ios/Runner.xcworkspace
-scheme Runner` and a simulator `-destination`.

The Dart tests cover the parts of the bridge that can be verified without a
radio:

- [`proximity_method_channel_test.dart`](test/proximity_method_channel_test.dart)
  pins the channel contract — each wrapper method invokes the agreed method name
  with the agreed argument keys. This is the closest the bridge has to a
  cross-language interface check.
- [`bridge_controller_test.dart`](test/bridge_controller_test.dart) drives the
  full Dart half end to end with the native side faked: the start sequence
  (subscribe → start → await ready → push status), peer ingestion, the immediate
  goodbye path, clean stop/restart, a rejected start, an event stream that
  errors mid-handshake or once running, a stop that cancels a start
  mid-handshake, a start issued while a stop is still tearing down, and a
  status change made while the handshake is finishing.
- [`peers_controller_test.dart`](test/peers_controller_test.dart) covers the
  peer list: the eviction window on each platform, and the UI throttle, which
  still shows the last reading of a burst, also when a read without a reading
  follows it.
- [`home_screen_test.dart`](test/home_screen_test.dart) lays the home screen
  out where its cards do not fit (a phone in landscape, a tablet with its
  keyboard up, an accessibility text size): nothing overflows, Start and the
  peer list can be scrolled to, and the end of a long list stays above the
  home indicator. In landscape nothing sits under the camera cutout. Peer
  tiles fit at iOS's first and largest accessibility text sizes.
- [`log_screen_test.dart`](test/log_screen_test.dart) covers when the Logs
  screen follows new lines and when it leaves the reader alone: scrolling back
  stops following, a new line does not interrupt a drag, a changed filter keeps
  the newest line in view, and the last line shows whatever the lines before it
  look like.
- [`bridge_event_test.dart`](test/bridge_event_test.dart) covers event decoding
  and its edge cases — including integer-typed measurements being widened to
  `double` (defensive: the codec itself preserves native `Double`s).
- [`proximity_event_channel_test.dart`](test/proximity_event_channel_test.dart)
  checks that an event native sent as Dart unsubscribed does not turn up in the
  next session.
- [`log_test.dart`](test/log_test.dart) pins the log line format shared with
  the native loggers and `tool/devlogs.dart`: formatting, finding a line
  behind the prefixes logcat and `flutter run` add, peer ids in hex, and
  level filtering.
- [`devlogs_merge_test.dart`](test/devlogs_merge_test.dart) covers
  `tool/devlogs.dart merge`, and
  [`flutter_tools_console_filter_test.dart`](test/flutter_tools_console_filter_test.dart)
  checks that our lines pass the console filter of the installed Flutter SDK.

The native tests cover the native logic that needs no radio either, with the
same cases on both platforms:

- `StatusPayloadSupplierTest.kt` / `StatusPayloadSupplierTests` (Swift) pin the
  16-byte wire format against one shared set of golden bytes: each encoder
  must produce its own platform's bytes exactly, and each decoder is run on
  the other platform's, so the Kotlin and Swift codecs are checked against
  each other rather than only against themselves. They also cover when the
  payload revision changes (including revisions that set the flags byte's top
  bit and the wrap to 0), and the status hand-over to a rebuilt host's
  supplier.
- `FrameOverridesTest.kt` / `FrameOverridesTests` (Swift) cover which payload
  wins: a goodbye/hello frame over a cached payload until the next fresh read
  or its timeout (shorter for a goodbye from an iPhone), and the newest
  revision over stale frames, reads and relayed copies. They also pin that only
  frames and reads keep a revision remembered, the periodic sweep, and the
  verdict each decision reports for the log.
- `PayloadPipelineTest.kt` / `PayloadPipelineTests` (Swift) drive the pipeline
  through Herald's own delegate callbacks (on iOS through the `SensorDelegate`
  protocol, as Herald calls them): how each callback is classified, the
  self-sighting guard (this device's current and earlier ids), and that frames
  and reads are recorded while stopped.
- `OwnPeerIdHistoryTest.kt` / `OwnPeerIdHistoryTests` (Swift) cover the
  earlier ids a device keeps across launches: which id counts as earlier, how
  long and how many are kept, and that unreadable storage is ignored.
- `DistanceEstimatorTest.kt` / `DistanceEstimatorTests` (Swift) cover the
  expiry of the distance models of peers that walked away.

## Adapting it for your own app

This is a **reference implementation**, not a published package. Points to
address when building on it:

- **Change the identifiers.** The `com.example.ble_proximity_bridge` application
  id / bundle id is a placeholder; set your own before shipping.
- **Mint real session ids.** The demo hard-codes one shared `kDemoSessionId` so
  every install finds every other. A real app mints a UUID per
  room/group/pairing and distributes it out of band.
- **Persist peer identity if required, and the revision counter with it.** Peer
  ids are random per launch; persist one if peers must be recognized across
  restarts. The payload revision counter (`RevisionCounter` in
  `StatusPayloadSupplier.kt` / `.swift`) starts again in every process, which
  is only safe because the id changes with it. Under a persisted id, persist
  the counter's last value too and continue from it: otherwise peers that
  still remember the previous launch take the new one's payloads for older
  ones and ignore them, its goodbye included, for up to about a minute.

Deliberate non-goals, which mark the boundaries of the implementation: no
persisted peer identity (besides the log files, the bridge keeps only the ids
this device started with across launches, at most 64, each until 30 minutes
after it was replaced, so that relayed copies of them are dropped), no
retry/backoff beyond resume-retry, and
no Pigeon (the channels are hand-written to remain legible). The full list is in
[architecture.md → What is deliberately not here](docs/architecture.md#what-is-deliberately-not-here).
Known limitations — mostly inherited from Herald 2.2.0, such as relayed
payloads briefly resurrecting a stopped iPhone, or Android hearing peers only
about once a minute near other Apple devices — are listed in
[architecture.md → Known limitations](docs/architecture.md#known-limitations).

## Documentation

- [Architecture](docs/architecture.md) — bridge design, data flow, lifecycle, threading
- [Channel contract](docs/channel-contract.md) — every method, event, and wire byte
- [Android implementation](docs/android.md) — foreground service, permissions, the pending-sink race, Herald's scan cycle
- [iOS implementation](docs/ios.md) — background modes, state restoration, the Herald patches
- [Logging and debugging](docs/logging.md) — the log format, where lines go, collecting and merging logs from several devices, a debugging playbook
- [Driving the app on real devices](docs/device-testing.md) — scripted taps and screenshots on Android over adb, XCUITest on iPhone/iPad, keeping signing out of the repo

## License & credits

MIT — see [LICENSE](LICENSE). BLE transport by
[Herald](https://heraldprox.io), a separate project licensed under Apache 2.0
and fetched as a dependency, not vendored here.
