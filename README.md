# DockSentry

A macOS menu bar utility that starts and stops **DisplayLink Manager** automatically
based on whether a specific USB dock is physically connected — so DisplayLink Manager
doesn't need to run at login all the time, only when the dock it exists to serve is
actually plugged in.

## Why this exists

DisplayLink Manager has no built-in way to run only when its dock is attached — it's
an all-or-nothing login item. DockSentry watches for the dock's USB vendor ID
(`0x17e9`) at the kernel level and launches/quits DisplayLink Manager in response,
so only one of the two needs to be a permanent login item.

## What it does

- Lives in the menu bar (no Dock icon, no windows — `LSUIElement`).
- Shows a bolt icon that fills in when the dock is connected, and a status line
  ("Dock connected • DL running" / "Dock absent • DL stopped").
- **Dock connects** → waits 2 seconds (debounce, in case of a rapid unplug/replug),
  then launches `/Applications/DisplayLink Manager.app`. If the dock is already
  connected when DockSentry starts, it launches DisplayLink Manager right away.
- **Dock disconnects** → immediately quits DisplayLink Manager's `UserAgent` process
  and forces out its background `XpcService` via `launchctl bootout` (DisplayLink's
  XPC service doesn't clean itself up when the UserAgent quits).
- Manual controls in the menu (Launch/Quit DisplayLink Manager) always work,
  regardless of automation state.
- "Pause Automation" toggle: suspends the automatic launch/quit behavior without
  quitting DockSentry itself. Resets to off on every relaunch (not persisted).
- "Launch at Login" toggle: registers DockSentry itself as a login item via
  `SMAppService` (only shown once installed in `/Applications` or `~/Applications`).
- One-time welcome notification and a one-time "move me to /Applications" alert
  on first run from a non-standard location.

## How it detects the dock

DockSentry never polls. Detection is entirely event-driven, using IOKit's
notification system (`IOServiceAddMatchingNotification`) registered on a dedicated
serial dispatch queue (`io.docksentry.usb`):

- `kIOFirstMatchNotification` fires when a new USB device that could be the dock
  appears in the registry.
- `kIOTerminatedNotification` fires when one goes away.
- Because the dock's vendor ID can't be used as a matching filter for interfaces
  already claimed by the DisplayLink driver, DockSentry matches broadly on
  `IOUSBHostDevice` and checks the vendor ID (`0x17e9`) itself inside the callback.
- A single physical dock can expose more than one USB interface, each producing its
  own connect/terminate event. DockSentry tracks the IOKit registry ID of every
  matching interface it has seen (`connectedDockRegistryIDs`) and only reports the
  dock as "gone" once every tracked interface has been removed — so unplugging one
  cable of a multi-interface dock doesn't cause a false disconnect while another
  interface is still attached.
- On launch, it queries the current IOKit registry once to catch a dock that was
  already connected before DockSentry started, then relies purely on the
  notifications above from then on.

This means CPU/battery cost is effectively zero at idle — DockSentry only does work
when a matching USB device actually connects or disconnects, and that work is a fixed
handful of registry lookups per event rather than a full rescan of every USB device
on the system.

## Project structure

```
DockSentry/DockSentry/
  App/DockSentryApp.swift              Entry point, wires everything together
  Detection/USBDeviceWatching.swift    The IOKit surface, as a protocol
  Detection/IOKitUSBDeviceWatcher.swift  Real IOKit: port, iterators, C callbacks
  Detection/DockMonitor.swift          Dock presence resolved from USB events
  Lifecycle/DisplayLinkControlling.swift  Process/launch/bootout surface, as a protocol
  Lifecycle/SystemDisplayLinkController.swift  Real NSWorkspace / kill(2) / launchctl
  Lifecycle/ProcessLifecycleController.swift   Launches/quits DisplayLink Manager
  System/LoginItemRegistering.swift    SMAppService surface, as a protocol
  System/LoginItemController.swift     SMAppService login item + first-run UX
  UI/MenuContentView.swift             Menu bar dropdown contents
DockSentry/DockSentryTests/            Logic tests + the fakes behind those protocols
```

Each of the three protocols exists for the same reason: the thing behind it can only be
exercised with hardware in hand (a real dock), a real DisplayLink install, or an app
running from `/Applications`. Splitting them out puts the interesting decisions —
multi-interface tracking, the relaunch debounce, the termination escalation ladder,
registration retry — on the testable side of the line. The IOKit split does double duty:
it is also what makes the codebase checkable under the Swift 6 language mode, since the
notification port, the iterators and the C callbacks now live in one nonisolated adapter
and everything above it is `@MainActor`.

## Installing

Release builds are attached to each GitHub release as a zip. The repository is
private, so download it with the `gh` CLI rather than a browser (with no tag, this
fetches the latest release):

```
gh release download --repo OWNER/dock-sentry --pattern '*'
chmod +x install.sh
./install.sh
```

`install.sh` clears the quarantine flag, quits any running copy, replaces
`/Applications/DockSentry.app`, and launches the new one.

### Why the quarantine step is needed

DockSentry is signed ad-hoc ("Sign to Run Locally") rather than with an Apple
Developer ID, since this project has no paid developer account. macOS quarantines
anything downloaded without a Developer ID signature, and as of macOS 15 the old
right-click > Open trick no longer bypasses it — that now requires a trip through
System Settings > Privacy & Security. `install.sh` does the equivalent from the
command line, which is only appropriate because you built the thing you are
installing.

### Turn off DisplayLink Manager's own launch at login

DockSentry launches DisplayLink Manager itself, so switch off DisplayLink's
"Launch at login" (in its menu, or
`defaults write com.displaylink.DisplayLinkUserAgent AppAutostart -bool false`).
Otherwise it starts at every login even with the dock unplugged, and DockSentry
leaves it running until the dock next disconnects.

One consequence: an ad-hoc signature changes on every build, so macOS may ask you
to re-approve **Launch at Login** after an upgrade.

## Building

Requires Xcode (not just Command Line Tools) and macOS 14+. The project builds in the
Swift 6 language mode.

```
open DockSentry/DockSentry.xcodeproj
```

The Xcode project is generated from `DockSentry/project.yml` by
[XcodeGen](https://github.com/yonaskolb/XcodeGen), so after adding or removing a source
file, run:

```
xcodegen generate --spec DockSentry/project.yml --project DockSentry
```

Build and run from Xcode, or produce a release zip with:

```
scripts/build-release.sh
```

That writes `build/release/DockSentry-v<version>.zip` and prints its SHA-256. The
version comes from `CFBundleShortVersionString` in `Info.plist`, so bump it there
before tagging a new release.

## Tests

```
xcodebuild -project DockSentry/DockSentry.xcodeproj -scheme DockSentry test
```

`DockSentryTests` is a Swift Testing bundle covering dock detection (single and
multi-interface connect/disconnect, unrelated USB traffic, the launch snapshot,
registration retry and its give-up path), the DisplayLink process lifecycle (startup
guard, relaunch debounce and its cancellation, pause suppression, the
terminate → forceTerminate → SIGKILL ladder, XPC bootout, launch failures) and the
login item (install-location gate, register/unregister, launch reconciliation, the
welcome notification's action button).

It is deliberately **not** hosted by DockSentry.app. A hosted test bundle launches its
host, and launching DockSentry arms IOKit monitoring and can start or kill DisplayLink
Manager on whoever's machine is running the suite. The units under test are compiled
straight into the bundle instead, so the run has no side effects on the host machine.
