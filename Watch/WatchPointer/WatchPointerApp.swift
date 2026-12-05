import CoreBluetooth
import CoreMotion
import SwiftUI
import WatchKit
import WatchPointerCore

// Must match the Mac receiver.
let serviceUUID = CBUUID(string: "6B1E0001-9F4C-4C2A-9B8E-3D2A1C0F5E01")
let inputUUID = CBUUID(string: "6B1E0002-9F4C-4C2A-9B8E-3D2A1C0F5E01")
/// Subscribing to this tells the Mac the moment the watch connects or disconnects. The Mac answers pairing
/// and challenge messages on it.
let outputUUID = CBUUID(string: "6B1E0003-9F4C-4C2A-9B8E-3D2A1C0F5E01")

@main
struct WatchPointerApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

/// Packets: [kind, Int16 LE a, Int16 LE b]. Each is sealed (counter + HMAC, see WatchPointerCore's
/// SecureProtocol) before it goes out, and nothing is sent until the Mac has authenticated this watch.
/// `.aim`: where the watch's 12 o'clock edge points, relative to "Center", in hundredths of a degree
/// (a = turned left, b = tipped up), then UInt16 LE: when it was measured, in ms on the watch's clock (wraps).
/// The Mac smooths with those times; Bluetooth delivers samples in bursts, so arrival times are useless.
/// `.pause`: a = 1 paused, 0 resumed.
/// `.info`: [kind, JSON] with the watch's model id, watchOS, battery and name (not the fixed 5 bytes).
/// `.drag`: a = 1 grab (mouse down), 0 drop (mouse up).
/// `.shortcut`: a = which button (Shortcut), b = 1 touched, 0 lifted. The Mac decides the keys.
/// `.swipe`: a swipe on the pad, a = Swipe raw value. The Mac decides the key (Delete, Return, Mission Control, next desktop).
/// Clicks and drags may add the same UInt16 ms time as `.aim`: when the thumb touched down (or lifted, for a drop).
enum Kind: UInt8 { case aim = 0, leftClick = 1, rightClick = 2, scroll = 3, center = 4, pause = 5, info = 6, drag = 7, shortcut = 8, swipe = 9 }

enum Swipe: Int16 { case left = 1, right = 2, up = 3, down = 4 }
enum Shortcut: Int16 { case record = 1, delete = 2, returnKey = 3 }

/// How long you hold the screen before it grabs. The Mac uses the same number to undo the press's jolt.
let holdToDrag = 0.35

/// A Mac running the receiver, seen nearby.
struct FoundMac: Identifiable {
    let id: UUID
    let name: String
    let peripheral: CBPeripheral
}

/// Something the person needs to know or do before the watch can connect.
struct Problem: Equatable {
    let text: String
    /// The Mac doesn't accept this watch any more: pairing again is the only fix.
    var needsRepair = false
}

final class Pointer: NSObject, ObservableObject, CBCentralManagerDelegate, CBPeripheralDelegate, WKExtendedRuntimeSessionDelegate {
    /// Connected *and* authenticated: the Mac proved it's the paired Mac, and accepts this watch.
    @Published var connected = false
    @Published var paused = false
    /// Macs nearby you can pair with (only while nothing is paired).
    @Published var found: [FoundMac] = []
    /// The Mac you paired with. The watch only ever connects to this one until you forget it.
    @Published var pairedName: String?
    /// While pairing: the code to compare with the Mac's.
    @Published var pairingCode: String?
    @Published var confirmedCode = false
    @Published var pairingWith: String?
    @Published var problem: Problem?

    /// The pairing secret lives in the Keychain, never in UserDefaults.
    private let link = WatchLink(store: KeychainStore(service: "WatchPointer.watch"))
    /// Which Bluetooth peripheral is the paired Mac (not secret; the secret check is what counts).
    private var pairedID = UserDefaults.standard.string(forKey: "pairedMacID").flatMap(UUID.init)
    private var handshakeTimer: Timer?
    /// Held in the hand, the watch thinks the wrist is down and dims; without this session watchOS then pauses the app
    /// (no motion, so the Mac shows orange). A physical-therapy session keeps it running dimmed, up to an hour at a time.
    private var runtime: WKExtendedRuntimeSession?

    private var central: CBCentralManager!
    private var mac: CBPeripheral?
    private var input: CBCharacteristic?
    private var output: CBCharacteristic?
    private let motion = CMMotionManager()

    private var heading = 0.0       // radians turned left since "Center"
    private var elevation = 0.0     // radians the top edge points above horizontal, right now
    private var elevationZero = 0.0 // elevation when "Center" was pressed
    private var lastTimestamp: TimeInterval?
    private var infoTimer: Timer?
    private var pendingScroll = 0.0 // Crown turn not sent yet, in pixels

    override init() {
        super.init()
        if link.paired == nil { // pairings from before secure pairing had no secret: start over
            pairedID = nil
            UserDefaults.standard.removeObject(forKey: "pairedMacID")
            UserDefaults.standard.removeObject(forKey: "pairedMacName")
        }
        pairedName = link.paired?.name
        central = CBCentralManager(delegate: self, queue: .main)
        startMotion()
    }

    /// Whatever direction the watch points now becomes the middle of the screen.
    func center() {
        recenter()
        send(.center)
    }

    /// Paused: the cursor stays put (aim keeps tracking, so resuming lines up again).
    func togglePause() {
        paused.toggle()
        send(.pause, paused ? 1 : 0)
    }

    /// Keep sensing while the screen is dim. Must be started while the app is on screen; call again after it expires.
    func keepAwake() {
        guard connected, runtime == nil || runtime?.state == .invalid else { return }
        let session = WKExtendedRuntimeSession()
        session.delegate = self
        session.start()
        runtime = session
    }

    private func letSleep() {
        runtime?.invalidate()
        runtime = nil
    }

    func extendedRuntimeSessionDidStart(_ session: WKExtendedRuntimeSession) {}
    func extendedRuntimeSessionWillExpire(_ session: WKExtendedRuntimeSession) {}
    func extendedRuntimeSession(_ session: WKExtendedRuntimeSession, didInvalidateWith reason: WKExtendedRuntimeSessionInvalidationReason, error: Error?) {
        if runtime === session { runtime = nil } // expired (1 hour) or refused: started again when the app is next on screen
    }

    private func recenter() {
        heading = 0
        elevationZero = elevation
    }

    /// Tells the Mac which watch this is. Sent on connect, then every minute for the battery level.
    private func sendInfo() {
        guard let mac, let input else { return }
        var system = utsname()
        uname(&system)
        let model = withUnsafeBytes(of: &system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        let device = WKInterfaceDevice.current()
        device.isBatteryMonitoringEnabled = true
        let info: [String: Any] = [
            "model": model,                                          // e.g. "Watch7,5"
            "os": device.systemVersion,
            "battery": device.batteryLevel < 0 ? -1 : Int((device.batteryLevel * 100).rounded()),
            "charging": device.batteryState == .charging || device.batteryState == .full,
            "name": String(device.name.prefix(40)),                  // kept short so it fits in one packet
        ]
        guard let json = try? JSONSerialization.data(withJSONObject: info),
              let sealed = link.seal(Data([Kind.info.rawValue]) + json) else { return }
        mac.writeValue(sealed, for: input, type: .withResponse)
    }

    // MARK: Motion → aim

    private func startMotion() {
        guard motion.isDeviceMotionAvailable else { return }
        motion.deviceMotionUpdateInterval = 1.0 / 100

        motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
            guard let self, let data else { return }
            let dt = lastTimestamp.map { min(data.timestamp - $0, 0.05) } ?? 0
            lastTimestamp = data.timestamp

            let g = data.gravity, r = data.rotationRate
            let n = max((g.x * g.x + g.y * g.y + g.z * g.z).squareRoot(), 1e-6)
            let up = (x: -g.x / n, y: -g.y / n, z: -g.z / n)
            // Up/down comes straight from gravity, so it never drifts.
            elevation = asin(min(max(up.y, -1), 1))
            // Left/right has no absolute reference, so add up every turn around the vertical axis.
            // No dead zone: dropping slow turns is what made the old version slide out of line.
            heading += (r.x * up.x + r.y * up.y + r.z * up.z) * dt

            guard connected else { return }
            flushScroll()
            guard !paused else { return }
            sendAim(at: data.timestamp)
        }
    }

    private func sendAim(at timestamp: TimeInterval) {
        guard let mac, let input, mac.canSendWriteWithoutResponse else { return } // link busy: the next sample replaces this one
        let left = Int16(clamping: Int((remainder(heading, 2 * .pi) * 180 / .pi * 100).rounded()))
        let upward = Int16(clamping: Int(((elevation - elevationZero) * 180 / .pi * 100).rounded()))
        let ms = UInt16(truncatingIfNeeded: Int64(timestamp * 1000))
        let bytes = [Kind.aim.rawValue,
                     UInt8(truncatingIfNeeded: left), UInt8(truncatingIfNeeded: left >> 8),
                     UInt8(truncatingIfNeeded: upward), UInt8(truncatingIfNeeded: upward >> 8),
                     UInt8(truncatingIfNeeded: ms), UInt8(truncatingIfNeeded: ms >> 8)]
        guard let sealed = link.seal(Data(bytes)) else { return }
        mac.writeValue(sealed, for: input, type: .withoutResponse)
    }

    /// `at`: when it happened on the watch's clock (same clock as the motion samples). Clicks and drags send the
    /// moment the thumb touched down, so the Mac clicks where you were pointing then, before the tap jolted the watch.
    /// Each Crown event is a tiny fraction; keep the leftovers so slow turns still add up to scrolling.
    func scroll(by pixels: Double) {
        pendingScroll += pixels
        flushScroll()
    }

    /// Sent on the fast lane like aim samples, so scrolling never queues behind clicks. If the link is busy,
    /// the amount waits and goes with the next one (the motion loop retries 100 times a second).
    private func flushScroll() {
        let whole = Int16(clamping: Int(pendingScroll))
        guard whole != 0, let mac, let input, mac.canSendWriteWithoutResponse else { return }
        let bytes = [Kind.scroll.rawValue, UInt8(truncatingIfNeeded: whole), UInt8(truncatingIfNeeded: whole >> 8), 0, 0]
        guard let sealed = link.seal(Data(bytes)) else { return }
        pendingScroll -= Double(whole)
        mac.writeValue(sealed, for: input, type: .withoutResponse)
    }

    func send(_ kind: Kind, _ a: Int16 = 0, _ b: Int16 = 0, at time: TimeInterval? = nil) {
        guard let mac, let input else { return }
        var bytes = [kind.rawValue,
                     UInt8(truncatingIfNeeded: a), UInt8(truncatingIfNeeded: a >> 8),
                     UInt8(truncatingIfNeeded: b), UInt8(truncatingIfNeeded: b >> 8)]
        if let time {
            let ms = UInt16(truncatingIfNeeded: Int64(time * 1000))
            bytes += [UInt8(truncatingIfNeeded: ms), UInt8(truncatingIfNeeded: ms >> 8)]
        }
        guard let sealed = link.seal(Data(bytes)) else { return }
        // Clicks must not be dropped; aim samples can be.
        mac.writeValue(sealed, for: input, type: kind == .aim ? .withoutResponse : .withResponse)
    }

    // MARK: Bluetooth

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        if central.state == .poweredOn { start() }
    }

    /// Paired: wait for that Mac (the connect completes whenever it's in range). Not paired: list what's nearby.
    private func start() {
        guard central.state == .poweredOn, mac == nil, problem == nil else { return }
        found = []
        if let pairedID, let known = central.retrievePeripherals(withIdentifiers: [pairedID]).first {
            connect(to: known)
        }
        central.scanForPeripherals(withServices: [serviceUUID])
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name ?? "Mac"
        if link.paired != nil {
            // The Mac's Bluetooth identity can change; its name is a hint, and the challenge decides.
            if peripheral.identifier == pairedID || name == pairedName { connect(to: peripheral) }
            return
        }
        guard pairingWith == nil, !found.contains(where: { $0.id == peripheral.identifier }) else { return }
        found.append(FoundMac(id: peripheral.identifier, name: name, peripheral: peripheral))
    }

    /// Pair with this Mac: connect, then compare codes.
    func pair(_ found: FoundMac) {
        problem = nil
        pairingWith = found.name
        pairingCode = nil
        confirmedCode = false
        link.wantPairing(watchName: WKInterfaceDevice.current().name, macName: found.name)
        self.found = []
        connect(to: found.peripheral)
    }

    /// The code on the watch matches the Mac's.
    func confirmCode() {
        confirmedCode = true
        deliver(link.confirmCode())
    }

    func cancelPairing() {
        deliver(link.cancelPairing())
        pairingWith = nil
        pairingCode = nil
        disconnect()
    }

    /// Unpair: delete the secret, drop the connection and go back to listing nearby Macs.
    func forget() {
        link.forget()
        pairedID = nil
        pairedName = nil
        pairingWith = nil
        pairingCode = nil
        problem = nil
        UserDefaults.standard.removeObject(forKey: "pairedMacID")
        disconnect()
        start()
    }

    /// Try again after a problem (e.g. after choosing Pair New Watch… on the Mac).
    func retry() {
        problem = nil
        start()
    }

    private func disconnect() {
        if let mac { central.cancelPeripheralConnection(mac) } else { reset() }
    }

    private func connect(to peripheral: CBPeripheral) {
        guard mac == nil else { return }
        central.stopScan()
        mac = peripheral
        peripheral.delegate = self
        central.connect(peripheral) // completes whenever the Mac is in range
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        peripheral.discoverServices([serviceUUID])
        // Once linked, pairing steps and the challenge must not hang forever (the code screen waits for a person).
        handshakeTimer?.invalidate()
        handshakeTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: false) { [weak self] _ in
            guard let self, !connected, pairingCode == nil else { return }
            disconnect()
        }
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        reset()
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        reset()
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let service = peripheral.services?.first(where: { $0.uuid == serviceUUID }) else { return }
        peripheral.discoverCharacteristics([inputUUID, outputUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        input = service.characteristics?.first { $0.uuid == inputUUID }
        output = service.characteristics?.first { $0.uuid == outputUUID }
        guard input != nil, let output else { return disconnect() }
        peripheral.setNotifyValue(true, for: output) // the Mac's answers come on this
    }

    /// Subscribed: the Mac can answer now, so pair or authenticate.
    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == outputUUID, characteristic.isNotifying else { return }
        deliver(link.linkReady())
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == outputUUID, let value = characteristic.value else { return }
        deliver(link.received(value))
    }

    /// The Mac changed its services (switched off or restarted): start over.
    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {
        disconnect()
    }

    private func deliver(_ events: [WatchLink.Event]) {
        for event in events {
            switch event {
            case .send(let data):
                guard let mac, let input else { return }
                mac.writeValue(data, for: input, type: .withResponse)
            case .showCode(let code):
                pairingCode = code
            case .paired(let record):
                pairedID = mac?.identifier
                pairedName = record.name
                pairingWith = nil
                pairingCode = nil
                UserDefaults.standard.set(pairedID?.uuidString, forKey: "pairedMacID")
            case .authenticated:
                handshakeTimer?.invalidate()
                connected = true
                keepAwake()
                recenter()
                sendInfo()
                infoTimer?.invalidate()
                infoTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.sendInfo() }
            case .failed(let reason):
                problem = Self.problem(for: reason, pairing: pairingWith != nil)
                pairingWith = nil
                pairingCode = nil
                disconnect()
            }
        }
    }

    private static func problem(for reason: SecureProtocol.FailReason, pairing: Bool) -> Problem {
        switch reason {
        case .pairingNotOpen: Problem(text: "On the Mac, choose Pair New Watch… from the WatchPointer menu, then try again.")
        case .busy: Problem(text: "Another watch is pairing with this Mac.")
        case .cancelled: Problem(text: "Pairing was cancelled.")
        case .notPaired, .unknownWatch, .badResponse:
            Problem(text: "This Mac doesn't accept this watch any more. Pair again.", needsRepair: true)
        case .wrongMac: Problem(text: "That isn't the Mac this watch paired with.", needsRepair: true)
        case .badCommitment, .badMessage:
            Problem(text: pairing ? "Pairing failed. Try again." : "Couldn't connect. Try again.")
        }
    }

    private func reset() {
        handshakeTimer?.invalidate()
        link.reset()
        mac = nil
        input = nil
        output = nil
        connected = false
        paused = false
        pendingScroll = 0
        infoTimer?.invalidate()
        letSleep()
        if pairingWith != nil, problem == nil { // link dropped mid-pairing
            problem = Problem(text: "Pairing was interrupted. Try again.")
            pairingWith = nil
            pairingCode = nil
            link.cancelPairingSilently()
        }
        start()
    }
}
