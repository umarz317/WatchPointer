import CryptoKit
import XCTest
@testable import WatchPointerCore

/// Wires a MacGatekeeper and a WatchLink together in memory, like the Bluetooth link would.
final class Harness {
    let macStore = MemoryStore()
    let watchStore = MemoryStore()
    lazy var mac = MacGatekeeper(store: macStore)
    lazy var watch = WatchLink(store: watchStore)
    var central = UUID()
    var macEvents: [MacGatekeeper.Event] = []
    var watchEvents: [WatchLink.Event] = []
    /// Every byte string the watch wrote, for replay attacks.
    var written: [Data] = []

    func fromWatch(_ events: [WatchLink.Event]) {
        for event in events {
            watchEvents.append(event)
            if case .send(let data) = event { written.append(data); fromMac(mac.received(data, from: central)) }
        }
    }

    func fromMac(_ events: [MacGatekeeper.Event]) {
        for event in events {
            macEvents.append(event)
            if case .send(let data, let to) = event, to == central { fromWatch(watch.received(data)) }
        }
    }

    func connect() {
        mac.subscribed(central)
        fromWatch(watch.linkReady())
    }

    func disconnect() {
        fromMac(mac.unsubscribed(central))
        watch.reset()
    }

    var macCode: String? {
        macEvents.lazy.compactMap { if case .pairingCode(let c, _) = $0 { c } else { nil } }.first
    }

    var watchCode: String? {
        watchEvents.lazy.compactMap { if case .showCode(let c) = $0 { c } else { nil } }.first
    }

    var inputs: [Data] { macEvents.compactMap { if case .input(let d) = $0 { d } else { nil } } }

    /// Full pairing, both people confirming, then the first authenticated session.
    func pair() {
        mac.openPairing()
        watch.wantPairing(watchName: "Test Watch", macName: "Test Mac")
        connect()
        fromWatch(watch.confirmCode())
        fromMac(mac.userConfirmedPairing())
    }

    /// Seals and delivers an input packet; returns the sealed bytes.
    @discardableResult
    func send(_ plain: [UInt8]) -> Data? {
        guard let sealed = watch.seal(Data(plain)) else { return nil }
        written.append(sealed)
        fromMac(mac.received(sealed, from: central))
        return sealed
    }
}

final class PairingTests: XCTestCase {
    func testPairingShowsSameCodeAndAuthenticates() throws {
        let h = Harness()
        h.pair()
        let code = try XCTUnwrap(h.macCode)
        XCTAssertEqual(code, h.watchCode)
        XCTAssertTrue(code.range(of: #"^\d{3} \d{3}$"#, options: .regularExpression) != nil, code)

        let macRecord = try XCTUnwrap(h.mac.paired)
        let watchRecord = try XCTUnwrap(h.watch.paired)
        XCTAssertEqual(macRecord.secret, watchRecord.secret)
        XCTAssertEqual(macRecord.secret.count, 32)
        XCTAssertEqual(macRecord.watchID, watchRecord.watchID)
        XCTAssertEqual(macRecord.macID, watchRecord.macID)
        XCTAssertEqual(macRecord.name, "Test Watch")
        XCTAssertFalse(h.mac.pairingOpen, "window closes after a successful pairing")

        // Stored, so a restart still knows each other.
        XCTAssertEqual(MacGatekeeper(store: h.macStore).paired, macRecord)
        XCTAssertEqual(WatchLink(store: h.watchStore).paired, watchRecord)

        // Pairing goes straight into an authenticated session.
        XCTAssertTrue(h.watch.isAuthenticated)
        XCTAssertEqual(h.mac.authenticatedCentral, h.central)
        h.send([1, 0, 0, 0, 0])
        XCTAssertEqual(h.inputs, [Data([1, 0, 0, 0, 0])])
    }

    func testPairingNeedsConfirmationOnTheMac() {
        let h = Harness()
        h.mac.openPairing()
        h.watch.wantPairing(watchName: "W", macName: "M")
        h.connect()
        h.fromWatch(h.watch.confirmCode())
        XCTAssertTrue(h.macEvents.contains(.pairingWatchConfirmed))
        XCTAssertNil(h.mac.paired, "the watch alone can't pair itself")
        XCTAssertNil(h.watch.paired)
    }

    func testPairingNeedsConfirmationOnTheWatch() {
        let h = Harness()
        h.mac.openPairing()
        h.watch.wantPairing(watchName: "W", macName: "M")
        h.connect()
        h.fromMac(h.mac.userConfirmedPairing())
        XCTAssertNil(h.mac.paired)
    }

    func testPairingRefusedUnlessMacWindowIsOpen() {
        let h = Harness()
        h.watch.wantPairing(watchName: "W", macName: "M")
        h.connect()
        XCTAssertTrue(h.watchEvents.contains(.failed(.pairingNotOpen)))
        XCTAssertNil(h.macCode)
        XCTAssertNil(h.mac.paired)
    }

    func testSecondWatchCantJoinARunningPairing() {
        let h = Harness()
        h.mac.openPairing()
        h.watch.wantPairing(watchName: "Mine", macName: "M")
        h.connect()

        let intruder = WatchLink(store: MemoryStore())
        intruder.wantPairing(watchName: "Evil", macName: "M")
        let other = UUID()
        h.mac.subscribed(other)
        guard case .send(let start) = intruder.linkReady().first else { return XCTFail() }
        let reply = h.mac.received(start, from: other)
        XCTAssertTrue(reply.contains(.send(SecureProtocol.message(.pairFail, Data([SecureProtocol.FailReason.busy.rawValue])), to: other)))
    }

    func testManInTheMiddleGetsDifferentCodes() throws {
        // Real watch ↔ attacker posing as Mac, attacker posing as watch ↔ real Mac.
        var differing = 0
        for _ in 0..<20 {
            let realWatch = WatchPairingSession(watchName: "W", macName: "M")
            let fakeMac = MacPairingSession()
            let fakeWatch = WatchPairingSession(watchName: "W", macName: "M")
            let realMac = MacPairingSession()

            let k1 = try fakeMac.handleStart(realWatch.startMessage())
            let k2 = try realMac.handleStart(fakeWatch.startMessage())
            let n1 = try realWatch.handleKey(k1)
            let n2 = try fakeWatch.handleKey(k2)
            let r1 = try fakeMac.handleNonce(n1)
            let r2 = try realMac.handleNonce(n2)
            let watchCode = try realWatch.handleReveal(r1)
            _ = try fakeWatch.handleReveal(r2)
            if watchCode != realMac.code { differing += 1 }
        }
        // Each match has a 1-in-a-million chance; 20 in a row matching never happens.
        XCTAssertGreaterThanOrEqual(differing, 19)
    }

    func testMacCantChangeItsNonceAfterCommitting() throws {
        let watch = WatchPairingSession(watchName: "W", macName: "M")
        let mac = MacPairingSession()
        let key = try mac.handleStart(watch.startMessage())
        _ = try watch.handleKey(key)
        let forged = SecureProtocol.message(.pairReveal, SecureRandom.bytes(SecureProtocol.nonceLength))
        XCTAssertThrowsError(try watch.handleReveal(forged)) {
            XCTAssertEqual($0 as? SecureProtocol.FailReason, .badCommitment)
        }
    }

    func testForgedWatchConfirmationIsRejected() {
        let h = Harness()
        h.mac.openPairing()
        h.watch.wantPairing(watchName: "W", macName: "M")
        h.connect()
        let forged = SecureProtocol.message(.pairConfirm, SecureRandom.bytes(32))
        h.fromMac(h.mac.received(forged, from: h.central))
        XCTAssertTrue(h.macEvents.contains(.pairingFailed(.badResponse)))
        h.fromMac(h.mac.userConfirmedPairing())
        XCTAssertNil(h.mac.paired)
        XCTAssertFalse(h.mac.pairingOpen, "a forged step closes the pairing window")
    }

    func testTruncatedPairingMessagesAreRejected() {
        let mac = MacPairingSession()
        XCTAssertThrowsError(try mac.handleStart(Data([0x20, 1, 2, 3])))
        XCTAssertThrowsError(try mac.handleStart(Data([0x20])))
    }

    func testLongWatchNameIsCutOnCharacterBoundary() throws {
        let watch = WatchPairingSession(watchName: String(repeating: "é", count: 30), macName: "M")
        let mac = MacPairingSession()
        _ = try mac.handleStart(watch.startMessage())
        XCTAssertLessThanOrEqual(mac.watchName.utf8.count, SecureProtocol.maxNameLength)
        XCTAssertEqual(mac.watchName, String(repeating: "é", count: 20))
    }
}

final class AuthTests: XCTestCase {
    func testResponseIsHMACSHA256OfNonceUnderSecret() {
        let secret = SecureRandom.bytes(32), macNonce = SecureRandom.bytes(32), watchNonce = SecureRandom.bytes(32)
        let macID = SecureRandom.bytes(16), watchID = SecureRandom.bytes(16)
        var expected = HMAC<SHA256>(key: SymmetricKey(data: secret))
        expected.update(data: Data("WatchPointer v2 auth".utf8) + macNonce + watchNonce + macID + watchID)
        let tag = SessionAuth.response(secret: secret, macNonce: macNonce, watchNonce: watchNonce, macID: macID, watchID: watchID)
        XCTAssertEqual(tag, Data(expected.finalize()))
        XCTAssertTrue(SessionAuth.verify(tag, secret: secret, macNonce: macNonce, watchNonce: watchNonce, macID: macID, watchID: watchID))
        XCTAssertFalse(SessionAuth.verify(tag, secret: SecureRandom.bytes(32), macNonce: macNonce, watchNonce: watchNonce, macID: macID, watchID: watchID))
        XCTAssertFalse(SessionAuth.verify(tag, secret: secret, macNonce: SecureRandom.bytes(32), watchNonce: watchNonce, macID: macID, watchID: watchID))
    }

    func testReconnectAuthenticatesWithFreshChallenge() {
        let h = Harness()
        h.pair()
        let firstChallenge = h.written.count
        h.disconnect()
        XCTAssertFalse(h.watch.isAuthenticated)
        h.central = UUID() // the watch's Bluetooth address may change between connections
        h.connect()
        XCTAssertTrue(h.watch.isAuthenticated)
        XCTAssertEqual(h.mac.authenticatedCentral, h.central)
        XCTAssertGreaterThan(h.written.count, firstChallenge)
    }

    func testWrongSecretIsRejectedAndAllInputIgnored() throws {
        let h = Harness()
        h.pair()
        h.disconnect()
        // A watch with the right ID but the wrong secret.
        let real = try XCTUnwrap(h.watch.paired)
        let fake = PairedMac(macID: real.macID, watchID: real.watchID, secret: SecureRandom.bytes(32), name: real.name)
        try h.watchStore.saveRecord(fake, WatchLink.account)
        h.watch = WatchLink(store: h.watchStore)
        h.central = UUID()
        h.macEvents = []
        h.connect()
        XCTAssertTrue(h.macEvents.contains(.rejected(h.central, .badResponse)))
        XCTAssertTrue(h.watchEvents.contains(.failed(.badResponse)))
        XCTAssertNil(h.mac.authenticatedCentral)

        // Even a correctly formed packet sealed with a guessed key is ignored, as is everything after.
        var sealer = PacketSealer(key: SymmetricKey(size: .bits256))
        let sealed = try XCTUnwrap(sealer.seal(Data([1, 0, 0, 0, 0])))
        XCTAssertEqual(h.mac.received(sealed, from: h.central), [])
        XCTAssertEqual(h.mac.received(SecureProtocol.message(.authHello, real.watchID), from: h.central), [],
                       "a rejected connection can't even retry")
    }

    func testOtherWatchIsRefused() {
        let h = Harness()
        h.pair()
        let stranger = Harness()
        stranger.pair() // paired with some other Mac
        let other = UUID()
        h.mac.subscribed(other)
        guard case .send(let hello) = stranger.watch.linkReady().first else { return XCTFail() }
        XCTAssertTrue(h.mac.received(hello, from: other).contains(.rejected(other, .unknownWatch)))
    }

    func testUnpairedMacRefusesEveryone() {
        let h = Harness()
        let stranger = Harness()
        stranger.pair()
        h.mac.subscribed(h.central)
        guard case .send(let hello) = stranger.watch.linkReady().first else { return XCTFail() }
        XCTAssertTrue(h.mac.received(hello, from: h.central).contains(.rejected(h.central, .notPaired)))
    }

    func testRawUnsealedPacketsAreIgnored() {
        let h = Harness()
        h.mac.subscribed(h.central)
        // The original protocol's click packet, from anyone.
        XCTAssertEqual(h.mac.received(Data([1, 0, 0, 0, 0]), from: h.central), [])
        h.pair()
        XCTAssertEqual(h.mac.received(Data([1, 0, 0, 0, 0]), from: h.central), [], "even from the paired watch")
    }

    func testInputFromAnotherConnectionIsIgnored() throws {
        let h = Harness()
        h.pair()
        let sealed = try XCTUnwrap(h.watch.seal(Data([1, 0, 0, 0, 0])))
        let other = UUID()
        h.mac.subscribed(other)
        XCTAssertEqual(h.mac.received(sealed, from: other), [], "only the authenticated link's packets count")
    }

    func testWatchRefusesAnImpostorMac() throws {
        let h = Harness()
        h.pair()
        h.disconnect()
        _ = h.watch.linkReady()
        let impostor = SecureProtocol.message(.authChallenge, SecureRandom.bytes(16), SecureRandom.bytes(32))
        XCTAssertEqual(h.watch.received(impostor), [.failed(.wrongMac)])
        XCTAssertNil(h.watch.seal(Data([0, 0, 0, 0, 0])), "nothing is sent to it")
    }

    func testForgetRefusesTheWatchUntilPairedAgain() {
        let h = Harness()
        h.pair()
        h.fromMac(h.mac.forget())
        XCTAssertTrue(h.macEvents.contains(.sessionEnded(h.central)))
        XCTAssertTrue(h.watchEvents.contains(.failed(.notPaired)), "the watch is told, and stops sending")
        XCTAssertFalse(h.watch.isAuthenticated)
        h.watch = WatchLink(store: h.watchStore) // (the app would show "Pair again"; keep the record to test the refusal)
        XCTAssertNil(h.mac.paired)
        XCTAssertNil(h.macStore.load(MacGatekeeper.account), "secret deleted from the store")
        XCTAssertNil(h.send([1, 0, 0, 0, 0]), "nothing is sealed any more")

        h.disconnect()
        h.central = UUID()
        h.connect()
        XCTAssertTrue(h.watchEvents.contains(.failed(.notPaired)))

        // Pair again: works.
        h.watch.forget()
        XCTAssertNil(h.watchStore.load(WatchLink.account))
        h.disconnect()
        h.central = UUID()
        h.macEvents = []
        h.watchEvents = []
        h.pair()
        XCTAssertTrue(h.watch.isAuthenticated)
        h.send([1, 0, 0, 0, 0])
        XCTAssertEqual(h.inputs, [Data([1, 0, 0, 0, 0])])
    }

    func testDisconnectEndsSession() {
        let h = Harness()
        h.pair()
        let sealed = h.watch.seal(Data([1, 0, 0, 0, 0]))!
        h.fromMac(h.mac.unsubscribed(h.central))
        XCTAssertTrue(h.macEvents.contains(.sessionEnded(h.central)))
        XCTAssertEqual(h.mac.received(sealed, from: h.central), [])
    }
}

final class ReplayTests: XCTestCase {
    func testReplayedPacketIsRejected() throws {
        let h = Harness()
        h.pair()
        let sealed = try XCTUnwrap(h.send([1, 0, 0, 0, 0]))
        XCTAssertEqual(h.inputs.count, 1)
        XCTAssertEqual(h.mac.received(sealed, from: h.central), [])
        XCTAssertEqual(h.inputs.count, 1)
    }

    func testPacketsFromAnEarlierSessionAreRejected() throws {
        let h = Harness()
        h.pair()
        let old = try XCTUnwrap(h.send([1, 0, 0, 0, 0]))
        h.disconnect()
        h.connect()
        XCTAssertTrue(h.watch.isAuthenticated)
        // Same counter value (1) in the new session, but sealed with the old session key.
        XCTAssertEqual(h.mac.received(old, from: h.central), [])
        h.send([2, 0, 0, 0, 0])
        XCTAssertEqual(h.inputs.last, Data([2, 0, 0, 0, 0]))
    }

    func testTamperedPacketsAreRejected() throws {
        let h = Harness()
        h.pair()
        let sealed = try XCTUnwrap(h.watch.seal(Data([0, 10, 0, 20, 0, 1, 2])))
        for i in sealed.indices {
            var bad = sealed
            bad[i] ^= 0x01
            XCTAssertEqual(h.mac.received(bad, from: h.central), [], "flipped byte \(i)")
        }
        XCTAssertEqual(h.mac.received(sealed.dropLast(), from: h.central), [])
        XCTAssertEqual(h.mac.received(Data(sealed.prefix(20)), from: h.central), [])
        // The original still works: the forgeries didn't move the window.
        XCTAssertEqual(h.mac.received(sealed, from: h.central), [.input(Data([0, 10, 0, 20, 0, 1, 2]))])
    }

    func testSlightlyReorderedPacketsStillArrive() throws {
        let h = Harness()
        h.pair()
        let click = try XCTUnwrap(h.watch.seal(Data([1, 0, 0, 0, 0])))   // counter 1, sent with response
        let aim = try XCTUnwrap(h.watch.seal(Data([0, 0, 0, 0, 0, 0, 0]))) // counter 2, overtakes it
        XCTAssertEqual(h.mac.received(aim, from: h.central).count, 1)
        XCTAssertEqual(h.mac.received(click, from: h.central), [.input(Data([1, 0, 0, 0, 0]))])
        XCTAssertEqual(h.mac.received(click, from: h.central), [])
    }

    func testWindow() {
        var w = ReplayWindow()
        XCTAssertFalse(w.accept(0), "counters start at 1")
        XCTAssertTrue(w.accept(1))
        XCTAssertFalse(w.accept(1))
        XCTAssertTrue(w.accept(5))
        XCTAssertTrue(w.accept(3))
        XCTAssertFalse(w.accept(3))
        XCTAssertTrue(w.accept(2))
        XCTAssertTrue(w.accept(4))
        XCTAssertFalse(w.accept(5))
        XCTAssertTrue(w.accept(100))
        XCTAssertTrue(w.accept(37), "63 behind: still inside the window")
        XCTAssertFalse(w.accept(36), "64 behind: too old")
        XCTAssertFalse(w.accept(6), "skipped long ago: too old")
        XCTAssertTrue(w.accept(UInt32.max))
        XCTAssertFalse(w.accept(UInt32.max))
        XCTAssertFalse(w.accept(100))
    }

    func testCountersIncrease() throws {
        var s = PacketSealer(key: SymmetricKey(size: .bits256))
        for expected in 1...3 as ClosedRange<UInt32> {
            let sealed = try XCTUnwrap(s.seal(Data([0])))
            XCTAssertEqual(UInt32(littleEndianData: sealed.subdata(in: 1..<5)), expected)
            XCTAssertEqual(sealed.count, 1 + 4 + 32)
        }
    }

    func testNothingIsSealedBeforeAuthentication() {
        let link = WatchLink(store: MemoryStore())
        XCTAssertNil(link.seal(Data([1, 0, 0, 0, 0])))
    }
}

final class KeychainTests: XCTestCase {
    func testRoundTrip() throws {
        let store = KeychainStore(service: "WatchPointerCoreTests.\(UUID().uuidString)")
        let secret = SecureRandom.bytes(32)
        do { try store.save(secret, "probe") } catch let error as KeychainError {
            throw XCTSkip("Keychain not available to this test process: \(error)")
        }
        defer { store.delete("probe") }
        XCTAssertEqual(store.load("probe"), secret)
        try store.save(Data([1]), "probe") // replaces
        XCTAssertEqual(store.load("probe"), Data([1]))
        store.delete("probe")
        XCTAssertNil(store.load("probe"))
    }

    /// A relaunched app is a new KeychainStore: it must read what the previous one saved (it didn't, and the Mac
    /// forgot the watch on every restart).
    func testNewInstanceReadsWhatAnEarlierOneSaved() throws {
        let service = "WatchPointerCoreTests.\(UUID().uuidString)"
        let first = KeychainStore(service: service)
        let record = PairedWatch(watchID: SecureRandom.bytes(16), macID: SecureRandom.bytes(16),
                                 secret: SecureRandom.bytes(32), name: "Test")
        do { try first.saveRecord(record, MacGatekeeper.account) } catch let error as KeychainError {
            throw XCTSkip("Keychain not available to this test process: \(error)")
        }
        defer { first.delete(MacGatekeeper.account) }
        let relaunched = MacGatekeeper(store: KeychainStore(service: service))
        XCTAssertEqual(relaunched.paired, record)
    }
}
