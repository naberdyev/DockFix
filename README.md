# Dock Fix

[Скачать и установить на русском](README.ru.md) · [Download Dock Fix v8 for Apple silicon](https://github.com/naberdyev/DockFix/releases/download/v8/DockFix-v8-macOS-arm64.zip)

Dock Fix helps the macOS Dock hide again when it gets stuck on screen during a switch between Spaces.

You can trigger the problem with **Automatically hide and show the Dock** enabled. Hover over the Dock, swipe to another desktop, then move the pointer away while the desktops are still sliding. It can also happen when you click a Dock icon for an app on another desktop. The Dock sometimes stays on top of your windows until you move the pointer back over it and leave again.

Dock Fix tries to recover that missed pointer exit for you. It runs in the background without a window or menu bar icon.

## Install

The downloadable app requires **Apple silicon and macOS 27.2 or later**. Development and testing used macOS 27.2.1. The workaround depends on how macOS handles Dock events, which can change between releases.

1. Download [DockFix-v8-macOS-arm64.zip](https://github.com/naberdyev/DockFix/releases/download/v8/DockFix-v8-macOS-arm64.zip), extract it, and move **Dock Fix.app** to **Applications**.
2. Open **Dock Fix**. The build is ad hoc signed and has no Apple notarization. If macOS blocks it, review [Apple’s guidance for opening an app from an unidentified developer](https://support.apple.com/guide/mac-help/mh40616/mac). You can also build it locally.
3. Allow **Dock Fix** in **System Settings → Privacy & Security → Accessibility**. If macOS also requests **Input Monitoring**, allow it and reopen the app.
4. To start it at login, add **Dock Fix** to **Open at Login** under **System Settings → General → Login Items & Extensions**.

To check that it's running, look for `DockFix` in Activity Monitor. Try the gesture above. The Dock should hide without a second trip to the screen edge. If a new build stops responding, check the Accessibility entry for the installed copy.

To uninstall, quit `DockFix` in Activity Monitor, remove its login item and privacy permissions, then delete the app.

## How it works

- A read-only event tap on the Dock process remembers recent pointer entry and exit events. A temporary mouse movement monitor tracks when the pointer leaves the Dock.
- On a Space change the app checks the Dock’s position through Accessibility. If the pointer is outside a visible Dock and the mouse buttons are up, it can replay a recent exit directly to Dock. The first check runs without a timer delay.
- If the exit is missing, the app can send a pointer update to Dock or reuse recent tracking information. Recovery stops after at most three sends. The app reconnects when Dock restarts.

Dock Fix uses no network connection and has no idle polling timer. The app reads pointer position locally and logs recovery timing and connection status to the macOS unified log. It does not record keystrokes, capture the screen, click, move the physical pointer, or restart Dock.

## Build and test

Run these commands on a Mac with Xcode Command Line Tools installed. The build uses AppKit and Application Services.

```sh
sh build.sh
open "build/Dock Fix.app"
```

Run the regression tests in a logged-in macOS desktop session with Dock running. The tests intercept outgoing Dock events.

```sh
sh build.sh test
```

## Credits

The idea of replaying Dock tracking events comes from [dockUnstick](https://github.com/LLP2333/dockUnstick) and [DockRelay](https://github.com/linxitian/DockRelay). See the [DockRelay MIT notice](DockRelay-LICENSE.txt).
