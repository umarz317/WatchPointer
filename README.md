# WatchPointer

<img src="docs/icon.png" width="96" align="right" alt="">

Use your Apple Watch as a pointer for your Mac. Point it at the screen to move the cursor, tap to click, hold to drag.

No Wi-Fi, no servers: the watch talks straight to the Mac over Bluetooth.

<p align="center">
  <img src="docs/demo.webp" width="320" alt="Holding an Apple Watch like a remote and pointing it at a MacBook to move the cursor">
</p>

## What it does

- **Point** like a laser pointer: the cursor goes where the top edge of the watch points. Works across all your displays.
- **Tap** the pad to click, **hold** to drag, **right-click** button, **Digital Crown** to scroll.
- **Center** re-aims the middle of the screen; **Pause** frees the cursor for your trackpad.
- **Pair** once with a 6-digit code; the Mac then ignores every other device.
- **Notch panel** on the Mac: connection state, the watch's name and model, battery, live aim, and a pin to keep it open.
- **Sky Shot**, a small light-gun style game to try it on.

## Requirements

- Mac with macOS 14 or later and Bluetooth
- Apple Watch with watchOS 11 or later
- Xcode 16 or later (to install the watch app)

## Run it

### 1. Mac menu bar app

Open `Watch/WatchPointer.xcodeproj`, pick the **WatchPointerMac** scheme and press **⌘R** (or build it with
`xcodebuild -scheme WatchPointerMac`). Move `WatchPointer.app` to /Applications for daily use.

The first time, macOS asks for **Bluetooth** and **Accessibility** access for *WatchPointer* (not Terminal).
It lives in the menu bar: On/Off, connection status, Pair New Watch…, Forget, Launch at Login, Quit.

### 2. Watch app

Pick the **WatchPointer** scheme, choose your Apple Watch as the run destination and press **⌘R**.

In **Signing & Capabilities**, pick your team for both targets. If Xcode complains about the bundle identifier, change it to something of your own.

### 3. Pair (once)

1. On the Mac: menu bar ⌚ › **Pair New Watch…**
2. On the watch: tap **Pair** next to your Mac.
3. Both show the same 6-digit code. Tap **Confirm** on the watch, then **Pair** on the Mac.

### 4. Point

Hold the watch like a remote with the top edge (12 o'clock) toward the screen. Point at the middle of the screen and tap **Center** to line it up. Center aims at whichever display the pointer is on.

## Settings

```bash
defaults write io.loopbreak.watchpointer.mac speed 1.2    # higher = less turn to reach the edges
defaults write io.loopbreak.watchpointer.mac steady 0.6   # steadier when holding still (default 0.8)
defaults write io.loopbreak.watchpointer.mac quick 0.02   # less lag on fast moves (default 0.01)
```
Then quit and reopen WatchPointer.

## Sky Shot

Open `Game/index.html` in a browser, press **F** for full screen, and tap the watch to start. Paper planes fly across a sky that turns from morning to sunset as the round runs out. Bullseyes count double, gold planes triple.

## Tips for using it in your hand

On the iPhone's Watch app, turn off **Passcode › Wrist Detection**, or the watch locks as soon as it's off your wrist. On the watch, set **Display & Brightness › Wake Duration** to 70 seconds and **General › Return to Clock › WatchPointer** to one hour.

## How it works

- **Watch** (`Watch/`): reads gravity and the gyroscope 100 times a second. Up/down comes from gravity, so it never drifts; left/right adds up turns around the vertical. Each sample is sent with the watch's timestamp.
- **Mac** (`Mac/`): projects the aim onto the screen like a laser hitting a wall, smooths it with a [1€ filter](https://gery.casiez.net/1euro/) using the watch's timestamps, and moves the cursor 240 times a second on its own thread. Clicks land where you were pointing the moment your thumb touched the watch, so the tap's jolt doesn't move them.
- **Bluetooth**: the Mac advertises a service; the watch connects, authenticates, and writes small signed packets (aim, click, drag, scroll, pause, info). See Security below.

## Security

- **Pairing** is P-256 ECDH with numeric comparison: the Mac and watch show the same 6-digit code, and both sides
  confirm. The Mac commits to its nonce first, so a man in the middle can't steer both codes to match.
  Pairing only works while the Mac's "Pair New Watch…" window is open.
- **Every connection** starts with a challenge: the Mac sends a random nonce, the watch answers with
  HMAC-SHA256 under the shared secret. A wrong answer gets the connection refused and all its input ignored.
- **Every packet** carries a counter and an HMAC under a fresh per-connection key; replays and old-session packets are dropped.
- The Mac accepts only the paired watch's ID. **Forget** deletes the secret. Secrets live in the Keychain only.
- Protocol details: `Mac/Sources/WatchPointerCore/SecureProtocol.swift`. Tests: `cd Mac && swift test`.

## License

MIT, see [LICENSE](LICENSE).
