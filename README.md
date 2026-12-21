<img src="Resources/AppIcon.png" width="128" alt="CoffeeCup icon">

# CoffeeCup

A menu bar keep-awake utility for macOS 13+ (built and tested on macOS 27.2), modelled on
[KeepingYouAwake](https://github.com/newmarcel/KeepingYouAwake) but designed to never silently stop.

## Install

1. Download **CoffeeCup.zip** from the [latest release](../../releases/latest) and unzip it.
2. Drag **CoffeeCup.app** into your **Applications** folder.
3. The app isn't notarised by Apple, so the first launch is blocked. Either:
   - Open it once, then go to **System Settings → Privacy & Security**, scroll down and click
     **Open Anyway**; or
   - Run this in Terminal, then open it normally:
     ```bash
     xattr -dr com.apple.quarantine /Applications/CoffeeCup.app
     ```
4. A cup icon appears in the menu bar. Right-click it and tick **Start at Login**.

Works on Apple Silicon and Intel Macs running macOS 13 or later.

From version 1.2, CoffeeCup updates itself (see [Updates](#updates)), so this is only needed once.

## Why KeepingYouAwake drifts

KeepingYouAwake spawns `/usr/bin/caffeinate` and trusts that child process to hold the
sleep assertion. If the child exits or powerd drops the assertion, the icon still says
"active" while nothing is preventing sleep.

## What CoffeeCup does differently

| Mechanism | Purpose |
|---|---|
| In-process `IOPMAssertionCreateWithName` (display + system idle sleep) | No child process to lose |
| Watchdog every 20s via `IOPMCopyAssertionsByProcess` | Confirms with powerd that our assertions still exist; rebuilds them if not |
| `IOPMAssertionDeclareUserActivity` each watchdog tick | Resets the idle timer like real input; stops screensaver/lock idle timers |
| `ProcessInfo.beginActivity(.userInitiated, …)` | Opts out of App Nap so the watchdog isn't throttled, plus backup assertions |
| Re-assert on wake, screen wake, session switch, display change | Covers the transitions where assertions are most often lost |

## Use

- **Left-click** the cup icon: toggle on/off.
- **Right-click** (or Control-click): menu with timed activation, Auto-Activate on Wi-Fi,
  Allow Display Sleep, Show Notifications, Activate on Launch, Start at Login, About,
  Check for Updates, Update Settings, Show Log, Quit.
- The menu shows the last time the assertions were verified with powerd and how many repairs
  the watchdog has made.

**Auto-Activate on Wi-Fi:** add networks (the one you're on, or any by name) and CoffeeCup turns
on when you join one and off when you leave, after a one-minute grace period so a brief
drop doesn't flip it. It only turns off if Wi-Fi turned it on, and turning it on or off yourself
always wins. macOS only reveals Wi-Fi names to apps with **Location Services** access, so
CoffeeCup asks for it the first time; it's used for nothing else. If you also want it on only
at those networks, untick **Activate on Launch**.

**External displays:** the assertions are system-wide, so they cover built-in, external,
mirrored and extended displays alike, and CoffeeCup re-asserts whenever displays are connected
or rearranged. (Closed-lid use still follows Apple's clamshell rules: power adapter plus
external display.)

Log: `~/Library/Logs/CoffeeCup/CoffeeCup.log`

Check what's holding the Mac awake at any time:

```bash
pmset -g assertions | grep CoffeeCup
```

## Updates

CoffeeCup checks this repository's latest release once a day (and when you choose **Check for
Updates…**). When there's a new version it notifies you and adds **Install Update** to the
menu; tick **Update Settings → Install Automatically** to skip that step. Before installing it:

- downloads the release zip and checks it against the SHA-256 digest GitHub publishes for it;
- checks the bundle identifier, version and code signature of the app inside;
- requires it to be signed with the same certificate as the copy you're running.

It then quits, swaps the new app in (putting the old one back if that fails) and relaunches,
staying on if it was on.

## Build

Requires only the Command Line Tools (`xcode-select --install`).

```bash
./build.sh            # -> build/CoffeeCup.app (universal arm64 + x86_64)
./build.sh install    # also copies to /Applications and launches
./build.sh dist       # also creates build/CoffeeCup.zip for a release
```

"Start at Login" needs the app to live in /Applications.

Releases are signed with a self-signed certificate, "AdamTM Code Signing", so macOS keeps
permissions such as Location access across updates. Builds without that certificate are
signed ad hoc, and a copy that is certificate-signed won't install them as updates.
