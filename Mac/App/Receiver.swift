import AppKit
import CoreBluetooth
import Foundation
import os
import WatchPointerCore

private let logger = Logger(subsystem: "WatchPointer", category: "receiver")

// Must match the watch app.
let serviceUUID = CBUUID(string: "6B1E0001-9F4C-4C2A-9B8E-3D2A1C0F5E01")
let inputUUID = CBUUID(string: "6B1E0002-9F4C-4C2A-9B8E-3D2A1C0F5E01")
/// The watch subscribes to this; subscribing and unsubscribing tell the Mac exactly when it connects and
/// disconnects. The Mac sends only the short pairing and challenge messages on it, never during pointing.
let outputUUID = CBUUID(string: "6B1E0003-9F4C-4C2A-9B8E-3D2A1C0F5E01")

// Settings, read at launch: `defaults write <bundle id> speed 1.2` (also steady, quick), then restart the app.
private func setting(_ name: String) -> Double? {
    let value = UserDefaults.standard.double(forKey: name)
    return value > 0 ? value : nil
}
/// Higher = less turn needed to reach the edges.
let speed = setting("speed") ?? 1.0 // multiplies the Pointer speed slider; normally left at 1
/// How far you turn from the middle to reach the left/right edge. Up/down uses the same scale.
/// Pointer speed, 1 (precise: big turns, small moves) to 10, from the slider in the Speed window. 5 = the original
/// 25° turn from the middle to the edge; each step is about 19% more or less turn.
enum PointerSpeed {
    static let key = "pointerLevel"
    static let range = 1.0...10.0
    static let defaultLevel = 5.0
    static var reachDegrees: Double {
        let v = UserDefaults.standard.double(forKey: key)
        let level = range.contains(v) ? v : defaultLevel
        return 25 * pow(2, (defaultLevel - level) / 4) / speed
    }
}
/// Smoothing when the hand is nearly still, in Hz. Lower = steadier, but slow moves trail a little.
let steadyCutoff = setting("steady") ?? 0.8
/// How quickly smoothing gets out of the way as the hand speeds up. Higher = less lag on fast moves, a bit more shake.
let quickness = setting("quick") ?? 0.01

/// Tapping the watch jolts it, so clicks land where the pointer was at the moment the thumb touched down
/// (the watch sends that time). Older watch builds don't, so then it's this long before the click arrived.
let fallbackRewind = 0.1
/// A click never lands where the pointer was longer ago than this, even if the watch's clock reads further back.
let maxRewind = 0.3

/// Packets from the watch: [kind, Int16 LE a, Int16 LE b].
/// `.aim`: hundredths of a degree from "Center" (a = turned left, b = tipped up), then UInt16 LE: when the watch
/// measured it, in ms on its own clock (wraps). Older watch builds send no time; arrival time is used then.
/// `.pause`: a = 1 paused, 0 resumed.
/// `.info`: [kind, JSON] describing the watch (see WatchInfo), not the fixed 5 bytes.
/// `.drag`: a = 1 grab (mouse down), 0 drop (mouse up).
/// `.shortcut`: a watch button. a = which button, b = 1 touched, 0 lifted.
/// 1 record: each touch is one quick Fn press, so a double tap double-presses Fn (Granola's hands-free recording).
/// 2 delete: the keyboard's Delete key, repeating while held. 3 return: Return.
/// `.swipe`: a swipe on the watch's pad, the same everywhere. a = 1 left / 2 right: switch desktops the way a four-finger
/// swipe does (left = the desktop to the right), 3 up: Mission Control, 4 down: the current app's windows (App Exposé).
/// Clicks and drags may add the same UInt16 ms time as `.aim`: when the thumb touched down (or lifted, for a drop).
enum Kind: UInt8 { case aim = 0, leftClick = 1, rightClick = 2, scroll = 3, center = 4, pause = 5, info = 6, drag = 7, shortcut = 8, swipe = 9 }

/// Scroll speed, 1 (slowest) to 10, set with the slider in the Scroll Speed window. The watch sends a lot of Crown
/// movement, so even 0.15× was too fast to read: 1 = 0.008×, 10 = 0.3×, evenly spaced in between (each step ≈ 1.5×).
enum ScrollSpeed {
    static let key = "scrollLevel"
    static let range = 1.0...10.0
    static let defaultLevel = 3.0
    static func multiplier(_ level: Double) -> Double { 0.008 * pow(0.3 / 0.008, (level - 1) / 9) }
    static var current: Double {
        let v = UserDefaults.standard.double(forKey: key)
        return multiplier(range.contains(v) ? v : defaultLevel)
    }
}

private let fnKeyCode: CGKeyCode = 63 // kVK_Function


/// 1€ filter (Casiez et al. 2012): heavy smoothing when the hand is nearly still (no jitter),
/// almost none when it moves fast (no lag). The standard choice for pointing devices.
/// Needs the real time between samples; feeding it bursty arrival times makes it shake and lag.
struct OneEuroFilter {
    var minCutoff = steadyCutoff
    var beta = quickness
    var derivativeCutoff = 1.0
    private var value: Double?
    private var velocity = 0.0

    mutating func callAsFunction(_ x: Double, dt: Double) -> Double {
        guard let previous = value, dt > 0 else { value = x; return x }
        func alpha(_ cutoff: Double) -> Double { 1 / (1 + 1 / (2 * .pi * cutoff * dt)) }
        velocity += alpha(derivativeCutoff) * ((x - previous) / dt - velocity)
        let smoothed = previous + alpha(minCutoff + beta * abs(velocity)) * (x - previous)
        value = smoothed
        return smoothed
    }

    mutating func reset() { value = nil; velocity = 0 }
}

/// Everything that moves the cursor runs on its own high-priority queue, so the notch's drawing on the
/// main thread can never delay it. Only the notch's display values hop to the main thread.
final class Receiver: NSObject, CBPeripheralManagerDelegate {
    private let live: Live
    private let queue = DispatchQueue(label: "WatchPointer.pointer", qos: .userInteractive)
    private var manager: CBPeripheralManager!

    // Security (only touched on `queue`). Every write goes through the gatekeeper; only what it returns as
    // `.input` reaches the pointer code below.
    private let gatekeeper = MacGatekeeper(store: KeychainStore(service: "WatchPointer.mac"))
    private var output: CBMutableCharacteristic?
    private var centrals: [UUID: CBCentral] = [:]
    private var outbox: [(Data, CBCentral)] = [] // notifications waiting for room in the Bluetooth queue
    private var enabled = Live.initiallyEnabled
    private var serviceRunning = false
    private var pairingTimeout: DispatchWorkItem?
    /// Which display "Center" aims at: the one the pointer was on when you last pressed Center.
    private var anchorDisplay = CGMainDisplayID()

    // Pointer state (only touched on `queue`).
    private var phase = Live.Phase.waiting
    private var watchInfo: WatchInfo?
    private var filterX = OneEuroFilter(), filterY = OneEuroFilter()
    private var target: CGPoint?   // filtered position from the latest watch sample
    private var shown = CGPoint.zero
    private var lastSample = 0.0   // arrival time, only to notice the watch going quiet
    private var lastWatchMs: UInt16?
    private var watchClock = 0.0       // the watch's clock (s), unwrapped from the 16-bit ms in each sample
    private var clockOffset: Double?   // Mac time minus watch time, from the quickest-arriving sample
    private var aimLeft = 0.0, aimUp = 0.0
    private var frames = 0
    private var samplesThisSecond = 0
    private var rate = 0
    private var frameTimer: DispatchSourceTimer?
    private var history: [(time: Double, point: CGPoint)] = [] // where the cursor was, last ~1 s
    private var dragging = false
    private var scrollRemainder = 0.0 // so slow Crown turns still add up after scaling
    private var heldKey: CGKeyCode?     // the record button's key while the thumb is on it
    /// Key presses come from the HID system's state, like the real keyboard's: apps accept these.
    private let keySource = CGEventSource(stateID: .hidSystemState)
    private var deleteRepeat: DispatchSourceTimer? // repeats Delete while the watch's Delete button is held
    private var menuClickMonitor: Any?            // notes right clicks from the trackpad/mouse, for the log

    init(live: Live) {
        self.live = live
        super.init()
        let name = gatekeeper.paired?.name
        log(name.map { "launched; paired with \($0)" } ?? "launched; no paired watch")
        ui { $0.pairedName = name }
        manager = CBPeripheralManager(delegate: self, queue: queue)
        queue.async { self.startFrameLoop() }
        // Only watches: right clicks (or Control-clicks) that came from the trackpad or a mouse, not from the watch,
        // so a menu that pops up "by itself" can be traced. Nothing is changed or blocked.
        let me = Int64(getpid())
        menuClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { [weak self] event in
            guard event.type == .rightMouseDown || event.modifierFlags.contains(.control),
                  event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) != me else { return }
            let app = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
            self?.log("menu click from the trackpad/mouse (not the watch) in \(app)")
        }
    }

    // MARK: Menu actions (called on the main thread)

    func setEnabled(_ on: Bool) {
        queue.async { [self] in
            enabled = on
            on ? startService() : stopService()
        }
    }

    /// Opens the pairing window for two minutes (or until a watch has started pairing).
    func openPairing() {
        queue.async { [self] in
            gatekeeper.openPairing()
            ui { $0.pairing = .waiting }
            if !enabled { log("pairing needs WatchPointer on") }
            pairingTimeout?.cancel()
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, gatekeeper.pairingOpen else { return }
                process(gatekeeper.cancelPairing())
                ui { if case .waiting = $0.pairing { $0.pairing = .failed("No watch tried to pair. Try again.") } }
            }
            pairingTimeout = timeout
            queue.asyncAfter(deadline: .now() + 120, execute: timeout)
        }
    }

    /// The person clicked Pair: the code on the watch matches.
    func confirmPairing() {
        queue.async { [self] in process(gatekeeper.userConfirmedPairing()) }
    }

    func cancelPairing() {
        queue.async { [self] in
            pairingTimeout?.cancel()
            process(gatekeeper.cancelPairing())
            ui { live in if case .done = live.pairing {} else { live.pairing = .closed } }
        }
    }

    func forget() {
        queue.async { [self] in
            process(gatekeeper.forget())
            log("forgot the paired watch")
            ui { $0.pairedName = nil }
        }
    }

    /// Notch values live on the main thread.
    private func ui(_ change: @escaping (Live) -> Void) {
        DispatchQueue.main.async { [live] in change(live) }
    }

    private func setPhase(_ new: Live.Phase, toast: Live.Toast? = nil) {
        phase = new
        ui { live in
            live.phase = new
            if let toast { live.show(toast) }
        }
    }

    // MARK: Bluetooth

    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        let state: Live.Bluetooth = switch peripheral.state {
        case .poweredOn: .on
        case .unauthorized: .unauthorized
        case .unsupported: .unsupported
        case .poweredOff: .off
        default: .starting
        }
        ui { $0.bluetooth = state }
        guard peripheral.state == .poweredOn else {
            log("Bluetooth not ready (state \(peripheral.state.rawValue))")
            serviceRunning = false
            process(gatekeeper.disconnectAll())
            return
        }
        if enabled { startService() }
    }

    private func startService() {
        guard manager.state == .poweredOn, !serviceRunning else { return }
        let input = CBMutableCharacteristic(type: inputUUID, properties: [.writeWithoutResponse, .write],
                                            value: nil, permissions: [.writeable])
        let output = CBMutableCharacteristic(type: outputUUID, properties: [.notify], value: nil, permissions: [.readable])
        let service = CBMutableService(type: serviceUUID, primary: true)
        service.characteristics = [input, output]
        manager.removeAllServices()
        manager.add(service)
        self.output = output
        // The Mac's own name ("Sam's MacBook Pro"), so the watch's pairing list says which Mac this is.
        let name = String((Host.current().localizedName ?? "Mac").prefix(24))
        manager.startAdvertising([CBAdvertisementDataServiceUUIDsKey: [serviceUUID],
                                  CBAdvertisementDataLocalNameKey: name])
        serviceRunning = true
        log("advertising")
    }

    /// Off: stop advertising, end every session (which also releases a held button), forget every link.
    private func stopService() {
        guard serviceRunning else { return }
        manager.stopAdvertising()
        manager.removeAllServices()
        serviceRunning = false
        output = nil
        process(gatekeeper.disconnectAll())
        centrals.removeAll()
        outbox.removeAll()
        drop()
        target = nil
        setPhase(.waiting)
        ui { live in
            live.watch = nil
            live.connectedName = nil
            if case .done = live.pairing {} else { live.pairing = .closed }
        }
        log("stopped")
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        guard enabled, characteristic.uuid == outputUUID else { return }
        centrals[central.identifier] = central
        gatekeeper.subscribed(central.identifier)
    }

    /// A Bluetooth link closed (app quit, out of range, watch asleep long enough to drop it).
    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        process(gatekeeper.unsubscribed(central.identifier))
        centrals[central.identifier] = nil
        outbox.removeAll { $0.1.identifier == central.identifier }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        var accepted = true
        for request in requests {
            guard enabled, let data = request.value else { accepted = false; continue }
            centrals[request.central.identifier] = request.central
            let events = gatekeeper.received(data, from: request.central.identifier)
            if events.isEmpty { accepted = false } // ignored: not from the authenticated watch, a replay, or forged
            process(events)
        }
        if let first = requests.first { peripheral.respond(to: first, withResult: accepted ? .success : .insufficientAuthentication) }
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        flushOutbox()
    }

    // MARK: Gatekeeper events

    private func process(_ events: [MacGatekeeper.Event]) {
        for event in events {
            switch event {
            case .send(let data, let id):
                guard let central = centrals[id] else { continue }
                if data.count > central.maximumUpdateValueLength {
                    logger.error("message of \(data.count) bytes doesn't fit this link (\(central.maximumUpdateValueLength))")
                }
                outbox.append((data, central))
                flushOutbox()
            case .input(let plain):
                handle(plain)
            case .pairingCode(let code, let name):
                pairingTimeout?.cancel()
                log("pairing code shown for \(name)")
                ui { $0.pairing = .code(code, watchName: name, watchConfirmed: false) }
            case .pairingWatchConfirmed:
                ui { live in
                    if case .code(let code, let name, _) = live.pairing {
                        live.pairing = .code(code, watchName: name, watchConfirmed: true)
                    }
                }
            case .paired(let name):
                pairingTimeout?.cancel()
                log("paired with \(name)")
                ui { live in
                    live.pairing = .done(name)
                    live.pairedName = name
                }
            case .pairingFailed(let reason):
                pairingTimeout?.cancel()
                log("pairing failed: \(reason)")
                let text = reason == .cancelled ? "Pairing was cancelled." : "Pairing failed (\(reason)). Try again."
                ui { live in
                    switch live.pairing {
                    case .waiting, .code: live.pairing = .failed(text)
                    default: break
                    }
                }
            case .authenticated(let id, let name):
                log("authenticated \(name)")
                // Ask for the shortest Bluetooth interval, so samples arrive as often as possible.
                if let central = centrals[id] { manager.setDesiredConnectionLatency(.low, for: central) }
                ui { $0.connectedName = name }
            case .rejected(_, let reason):
                log("refused a device: \(reason)")
                let time = Date.now.formatted(date: .omitted, time: .shortened)
                ui { $0.lastRefusal = "Refused a device at \(time)" }
            case .sessionEnded:
                endSession()
            }
        }
    }

    private func flushOutbox() {
        guard let output else { outbox.removeAll(); return }
        while let (data, central) = outbox.first {
            guard manager.updateValue(data, for: output, onSubscribedCentrals: [central]) else { return } // full: wait for isReady
            outbox.removeFirst()
        }
    }

    /// The authenticated watch is gone (link closed, Forget, switched off, or replaced by a reconnect).
    private func endSession() {
        drop() // never leave the button held down
        if let heldKey { setKey(heldKey, down: false) } // nor the record key
        deleteCancel()                                    // nor keep deleting
        watchInfo = nil
        ui { live in
            live.watch = nil // don't keep showing an old battery level or model
            live.connectedName = nil
        }
        if phase != .waiting {
            log("watch disconnected")
            setPhase(.idle, toast: .lost) // also ends a "Paused" that would otherwise never clear
        }
    }

    private func handle(_ data: Data) {
        let d = Data(data) // re-base so indices start at 0
        if d.first == Kind.info.rawValue {
            if let info = try? JSONDecoder().decode(WatchInfo.self, from: d.dropFirst()), info != watchInfo {
                if watchInfo?.model != info.model { log("\(info.modelName) (\(info.model)), watchOS \(info.os)") }
                watchInfo = info
                ui { $0.watch = info }
            }
            return
        }
        guard d.count >= 5, let kind = Kind(rawValue: d[0]) else { return }
        let a = Int16(bitPattern: UInt16(d[1]) | UInt16(d[2]) << 8)
        let b = Int16(bitPattern: UInt16(d[3]) | UInt16(d[4]) << 8)
        switch kind {
        case .aim:
            let ms = d.count >= 7 ? UInt16(d[5]) | UInt16(d[6]) << 8 : nil
            aim(left: Double(a) / 100, up: Double(b) / 100, watchMs: ms)
        case .leftClick: ui { $0.clicks += 1 }; click(.left, at: when(d))
        case .rightClick: ui { $0.clicks += 1 }; click(.right, at: when(d))
        case .center:
            // Center aims at the display the pointer is on now, so every display can be the middle.
            anchorDisplay = Displays.display(containing: CGEvent(source: nil)?.location ?? .zero)
            log("centered")
            ui { $0.show(.centered) }
        case .drag: a != 0 ? grab(at: when(d)) : drop(at: when(d))
        case .pause:
            let paused = a != 0
            if paused { drop() }
            log(paused ? "paused" : "resumed")
            setPhase(paused ? .paused : .live, toast: paused ? .paused : .resumed)
        case .info: break // handled above
        case .scroll:
            scrollRemainder += Double(a) * ScrollSpeed.current
            let pixels = Int32(scrollRemainder.rounded(.towardZero))
            guard pixels != 0 else { return }
            scrollRemainder -= Double(pixels)
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: pixels, wheel2: 0, wheel3: 0)?
                .post(tap: .cghidEventTap)
        case .swipe:
            let arrows: CGEventFlags = [.maskControl, .maskSecondaryFn, .maskNumericPad]
            switch a {
            case 1: pressCombo(124, arrows); log("swipe left: desktop to the right") // ⌃→, content follows the thumb
            case 2: pressCombo(123, arrows); log("swipe right: desktop to the left") // ⌃←
            case 3: pressCombo(126, arrows); log("swipe up: mission control")        // ⌃↑
            case 4: pressCombo(125, arrows); log("swipe down: app windows")          // ⌃↓
            default: break
            }
        case .shortcut:
            switch a {
            case 1 where b != 0: // record, on touch; the lift doesn't matter
                tapKey(fnKeyCode)
                log("record: Fn")
            case 2: b != 0 ? deleteTouched() : deleteLifted()
            case 3 where b != 0: pressCombo(36); log("return")
            default: break
            }
        }
    }

    // MARK: Aim → cursor

    /// Projects the aim onto the screen the way a laser pointer hits a flat wall.
    private func aim(left: Double, up: Double, watchMs: UInt16?) {
        let screen = CGDisplayBounds(CGDisplayIsActive(anchorDisplay) != 0 ? anchorDisplay : CGMainDisplayID())
        let h = min(max(-left, -80), 80) * .pi / 180
        let v = min(max(up, -80), 80) * .pi / 180
        let pixelsPerUnit = screen.width / 2 / tan(PointerSpeed.reachDegrees * .pi / 180)
        let x = screen.midX + tan(h) * pixelsPerUnit
        let y = screen.midY - tan(v) / cos(h) * pixelsPerUnit

        let now = ProcessInfo.processInfo.systemUptime
        let fresh = now - lastSample > 0.3
        if fresh { // first sample after a pause: start fresh, don't glide from the old spot
            filterX.reset(); filterY.reset()
            shown = CGPoint(x: x, y: y)
        }
        if phase == .waiting || phase == .idle {
            log("watch connected")
            setPhase(.live, toast: .connected)
        }
        // Time between measurements on the watch. A sample the link dropped just makes this gap longer.
        var dt = now - lastSample
        if let watchMs {
            if let previous = lastWatchMs, !fresh {
                dt = Double(watchMs &- previous) / 1000
                watchClock += dt
            } else {
                watchClock = Double(watchMs) / 1000
                clockOffset = nil
            }
            // Line the two clocks up using the sample that arrived quickest (least Bluetooth delay).
            clockOffset = min(clockOffset ?? .infinity, now - watchClock)
        }
        lastWatchMs = watchMs
        lastSample = now
        samplesThisSecond += 1
        aimLeft = left
        aimUp = up
        guard dt > 0, dt < 0.2 else { target = CGPoint(x: filterX(x, dt: 0), y: filterY(y, dt: 0)); return }
        target = CGPoint(x: filterX(x, dt: dt), y: filterY(y, dt: dt))
    }

    /// Moves the cursor 240 times a second, gliding toward the newest sample. That's faster than any display,
    /// so every screen refresh gets a fresh position, and the steps between Bluetooth samples don't show.
    private func startFrameLoop() {
        let frame = 1.0 / 240
        let follow = 1 - exp(-frame / 0.005) // ~5 ms catch-up
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
        timer.schedule(deadline: .now(), repeating: frame, leeway: .microseconds(200))
        timer.setEventHandler { [weak self] in self?.tick(follow: follow) }
        timer.resume()
        frameTimer = timer
    }

    private func tick(follow: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        frames += 1
        if frames % 240 == 0 { // once a second
            rate = samplesThisSecond
            samplesThisSecond = 0
            let rate = rate
            ui { $0.rate = rate }
        }
        guard let target else { return }
        guard now - lastSample < 0.3 else { // watch idle: leave the trackpad alone
            drop() // never leave the button held down if the watch goes quiet mid-drag
            if phase == .live, now - lastSample > 1.5 {
                log("watch lost")
                setPhase(.idle, toast: .lost)
            }
            return
        }
        let next = CGPoint(x: shown.x + (target.x - shown.x) * follow, y: shown.y + (target.y - shown.y) * follow)
        guard abs(next.x - shown.x) + abs(next.y - shown.y) > 0.05 else { return }
        shown = next
        // Every display is reachable, laid out as in System Settings › Displays. Pointing past the outer
        // edge pins the cursor to the nearest display; coming back lines up again.
        let p = Displays.clamp(next)
        post(dragging ? .leftMouseDragged : .mouseMoved, p)
        history.append((now, p))
        while let first = history.first, now - first.time > 1 { history.removeFirst() }
        if frames % 16 == 0 { // 15 Hz is plenty for the notch; more just keeps the main thread busy
            let screen = Displays.bounds(containing: p)
            let spot = CGPoint(x: (p.x - screen.minX) / screen.width, y: (p.y - screen.minY) / screen.height)
            let (left, up) = (aimLeft, aimUp)
            ui { live in
                live.pointer = spot
                live.aimLeft = left
                live.aimUp = up
            }
        }
    }

    /// Notice level is kept on disk (info isn't), so connection problems can be looked up afterwards with
    /// `log show --predicate 'subsystem == "WatchPointer"' --last 1h`.
    private func log(_ text: String) { logger.notice("\(text, privacy: .public)") }

    // MARK: Clicks and drag

    /// The Mac time a click or drag packet refers to, from the watch time it carries (nil for older watch builds).
    private func when(_ d: Data) -> Double? {
        guard d.count >= 7, let last = lastWatchMs, let clockOffset else { return nil }
        let ms = UInt16(d[5]) | UInt16(d[6]) << 8
        let sinceLastSample = Double(Int16(bitPattern: ms &- last)) / 1000 // may be slightly before or after it
        return watchClock + sinceLastSample + clockOffset
    }

    /// Where to press: while the watch is steering, where the pointer was at `time` (touch-down, before the tap
    /// jolted the watch). Otherwise just the current cursor.
    private func pressPoint(at time: Double?) -> CGPoint {
        let current = CGEvent(source: nil)?.location ?? .zero
        let now = ProcessInfo.processInfo.systemUptime
        let moment = max(time ?? now - fallbackRewind, now - maxRewind)
        guard phase == .live, now - lastSample < 0.3,
              let before = history.last(where: { $0.time <= moment }) ?? history.first else { return current }
        shown = before.point
        return before.point
    }

    /// A key press, optionally with modifiers (e.g. ⌃↑). Arrow keys carry Fn and keypad flags from the real keyboard;
    /// Mission Control's shortcuts only match when they're there. Plain keys keep the flags the event source gives them.
    private func pressCombo(_ code: CGKeyCode, _ flags: CGEventFlags = []) {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: keySource, virtualKey: code, keyDown: down)
            if !flags.isEmpty { event?.flags = flags }
            event?.post(tap: .cghidEventTap)
        }
    }

    /// The Delete button is the keyboard's Delete key: one press on touch, then repeating while held at the speed set
    /// for the real keyboard, released on lift. So a selection is deleted just like with the keyboard.
    private func deleteTouched() {
        deleteCancel()
        postKey(51, down: true) // kVK_Delete (backspace)
        log("delete")
        let started = DispatchTime.now()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + NSEvent.keyRepeatDelay, repeating: NSEvent.keyRepeatInterval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            // A lift that never arrives mustn't delete forever.
            guard DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds < 10_000_000_000 else { return deleteLifted() }
            postKey(51, down: true, repeated: true)
        }
        timer.resume()
        deleteRepeat = timer
    }

    private func deleteLifted() {
        guard deleteRepeat != nil else { return }
        deleteCancel()
    }

    private func postKey(_ code: CGKeyCode, down: Bool, repeated: Bool = false) {
        let event = CGEvent(keyboardEventSource: keySource, virtualKey: code, keyDown: down)
        if repeated { event?.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        event?.post(tap: .cghidEventTap)
    }

    /// Stops the repeat and lets go of the key (if it was down).
    private func deleteCancel() {
        guard let timer = deleteRepeat else { return }
        timer.cancel()
        deleteRepeat = nil
        postKey(51, down: false)
    }

    /// One quick press (50 ms), the same length every time so a double tap on the watch reads as a double press.
    private func tapKey(_ code: CGKeyCode) {
        if let heldKey { setKey(heldKey, down: false) }
        setKey(code, down: true)
        queue.asyncAfter(deadline: .now() + 0.05) { [self] in if heldKey == code { setKey(code, down: false) } }
    }

    /// Presses or releases a key. Fn is a modifier, so apps see it as a flags change, not a key press.
    private func setKey(_ code: CGKeyCode, down: Bool) {
        let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
        if code == fnKeyCode {
            event?.type = .flagsChanged
            event?.flags = down ? .maskSecondaryFn : []
        } else {
            event?.flags = .maskSecondaryFn // function keys carry this flag from the real keyboard
        }
        event?.post(tap: .cghidEventTap)
        heldKey = down ? code : nil
    }

    private func post(_ type: CGEventType, _ p: CGPoint, _ button: CGMouseButton = .left, clicks: Int64? = nil) {
        let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: p, mouseButton: button)
        if let clicks { event?.setIntegerValueField(.mouseEventClickState, value: clicks) }
        event?.post(tap: .cghidEventTap)
    }

    /// Quick taps in the same spot count up like a real mouse: 2 = double-click (a word), 3 = triple-click (a line).
    /// Every tap lands where the pointer is; only taps within a few pixels of the last one count up, and never past 3,
    /// so tapping again and again at a button just clicks it again.
    private var lastPress: (time: Double, point: CGPoint, button: CGMouseButton, count: Int64)?
    private var pressCount: Int64 = 1 // of the current grab, for its mouse up

    private func countPress(_ p: CGPoint, _ button: CGMouseButton) -> (CGPoint, Int64) {
        let now = ProcessInfo.processInfo.systemUptime
        var count: Int64 = 1
        if let last = lastPress, last.button == button, now - last.time < NSEvent.doubleClickInterval,
           hypot(p.x - last.point.x, p.y - last.point.y) < 6 {
            count = last.count % 3 + 1
        }
        lastPress = (now, p, button, count)
        return (p, count)
    }

    private func click(_ button: CGMouseButton, at time: Double?) {
        let (p, count) = countPress(pressPoint(at: time), button)
        post(dragging ? .leftMouseDragged : .mouseMoved, p)
        let (down, up): (CGEventType, CGEventType) = button == .left ? (.leftMouseDown, .leftMouseUp)
                                                                     : (.rightMouseDown, .rightMouseUp)
        post(down, p, button, clicks: count)
        post(up, p, button, clicks: count)
        let app = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
        log("\(button == .left ? "click" : "right click") ×\(count)\(rewound(time)) in \(app)")
    }

    /// How far back in time the click was placed, for the log.
    private func rewound(_ time: Double?) -> String {
        guard let time else { return "" }
        return String(format: " (%.0f ms back)", (ProcessInfo.processInfo.systemUptime - time) * 1000)
    }

    /// Mouse down where the pointer was when the thumb pressed; following aim then drags.
    private func grab(at time: Double?) {
        guard !dragging else { return }
        let (p, count) = countPress(pressPoint(at: time ?? ProcessInfo.processInfo.systemUptime - 0.45), .left)
        post(.mouseMoved, p)
        post(.leftMouseDown, p, clicks: count) // after a tap: double-click-drag, selecting word by word
        pressCount = count
        dragging = true
        log("grab ×\(count)\(rewound(time))")
    }

    /// Mouse up where the pointer was just before the thumb lifted.
    private func drop(at time: Double? = nil) {
        guard dragging else { return }
        let p = pressPoint(at: time)
        post(.leftMouseDragged, p, clicks: pressCount)
        post(.leftMouseUp, p, clicks: pressCount)
        dragging = false
        log("drop")
    }
}
