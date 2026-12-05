import CryptoKit
import Foundation

/// The Mac's security logic, with no Bluetooth in it: it gets every write from every central and decides
/// what to answer and which input packets are real. The Receiver just carries bytes to and from it.
/// Not thread-safe: call it from one queue.
public final class MacGatekeeper {
    public enum Event: Equatable {
        /// Notify this central with these bytes.
        case send(Data, to: UUID)
        /// A verified, fresh input packet from the authenticated watch (the original plain packet).
        case input(Data)
        case pairingCode(String, watchName: String)
        case pairingWatchConfirmed
        case paired(name: String)
        case pairingFailed(SecureProtocol.FailReason)
        case authenticated(UUID, name: String)
        case rejected(UUID, SecureProtocol.FailReason)
        /// The authenticated watch's link ended (or another connection took over).
        case sessionEnded(UUID)
    }

    public static let account = "paired-watch"

    private enum Peer {
        case connected
        case challenged(nonce: Data)
        case authenticated(PacketOpener)
        /// Failed once: everything else from this connection is ignored until it disconnects.
        case rejected
    }

    private let store: SecretStore
    public private(set) var paired: PairedWatch?
    private var peers: [UUID: Peer] = [:]
    public private(set) var pairingOpen = false
    private var pairing: (central: UUID, session: MacPairingSession)?
    private var userConfirmed = false

    public init(store: SecretStore) {
        self.store = store
        paired = store.loadRecord(PairedWatch.self, Self.account)
    }

    public var authenticatedCentral: UUID? {
        peers.first { if case .authenticated = $0.value { return true } else { return false } }?.key
    }

    // MARK: Links

    public func subscribed(_ central: UUID) {
        peers[central] = .connected
    }

    public func unsubscribed(_ central: UUID) -> [Event] {
        var events: [Event] = []
        if case .authenticated = peers[central] { events.append(.sessionEnded(central)) }
        peers[central] = nil
        if pairing?.central == central {
            pairing = nil
            events.append(.pairingFailed(.cancelled))
        }
        return events
    }

    /// Ends every session (the app was switched off).
    public func disconnectAll() -> [Event] {
        let ended = peers.compactMap { key, peer -> Event? in
            if case .authenticated = peer { return .sessionEnded(key) } else { return nil }
        }
        peers.removeAll()
        pairing = nil
        pairingOpen = false
        return ended
    }

    // MARK: Pairing window (driven by the menu)

    public func openPairing() {
        pairingOpen = true
        pairing = nil
        userConfirmed = false
    }

    public func cancelPairing() -> [Event] {
        var events: [Event] = []
        if let pairing {
            events.append(.send(SecureProtocol.message(.pairFail, Data([SecureProtocol.FailReason.cancelled.rawValue])),
                                to: pairing.central))
            peers[pairing.central] = .rejected
        }
        pairing = nil
        pairingOpen = false
        return events
    }

    /// The person at the Mac clicked Pair: the code on the watch matches.
    public func userConfirmedPairing() -> [Event] {
        guard pairing?.session.code != nil else { return [] }
        userConfirmed = true
        return finishPairingIfReady()
    }

    /// Forget the paired watch: drop its session and refuse it from now on.
    public func forget() -> [Event] {
        store.delete(Self.account)
        paired = nil
        let events = endSessions(telling: .notPaired)
        for central in peers.keys { peers[central] = .rejected }
        return events
    }

    /// Ends every authenticated session except `keep`, telling that watch why so it stops sending.
    private func endSessions(except keep: UUID? = nil, telling reason: SecureProtocol.FailReason) -> [Event] {
        var events: [Event] = []
        for (central, peer) in peers where central != keep {
            guard case .authenticated = peer else { continue }
            peers[central] = .rejected
            events.append(.send(SecureProtocol.message(.authFail, Data([reason.rawValue])), to: central))
            events.append(.sessionEnded(central))
        }
        return events
    }

    // MARK: Incoming

    /// Every write from every central comes through here.
    public func received(_ data: Data, from central: UUID) -> [Event] {
        guard let first = data.first else { return [] }
        let peer = peers[central] ?? .connected
        if case .rejected = peer { return [] }

        if first < SecureProtocol.firstControlByte {
            // An input packet: only from the authenticated watch, only if sealed with this session's key and fresh.
            guard case .authenticated(var opener) = peer else { return [] }
            let plain = opener.open(data)
            peers[central] = .authenticated(opener)
            return plain.map { [.input($0)] } ?? []
        }

        guard let type = SecureProtocol.Message(rawValue: first) else { return [] }
        switch type {
        case .authHello: return authHello(data, central)
        case .authResponse: return authResponse(data, central, peer)
        case .pairStart, .pairNonce, .pairConfirm, .pairCancel: return pairingStep(type, data, central)
        default: return [] // Mac → watch types never come this way
        }
    }

    private func reject(_ central: UUID, _ reason: SecureProtocol.FailReason) -> [Event] {
        peers[central] = .rejected
        return [.send(SecureProtocol.message(.authFail, Data([reason.rawValue])), to: central), .rejected(central, reason)]
    }

    private func authHello(_ data: Data, _ central: UUID) -> [Event] {
        guard let paired else { return reject(central, .notPaired) }
        var r = Reader(data, skipping: 1)
        guard let watchID = try? r.take(SecureProtocol.idLength) else { return reject(central, .badMessage) }
        guard watchID == paired.watchID else { return reject(central, .unknownWatch) }
        let nonce = SecureRandom.bytes(SecureProtocol.nonceLength)
        peers[central] = .challenged(nonce: nonce)
        return [.send(SecureProtocol.message(.authChallenge, paired.macID, nonce), to: central)]
    }

    private func authResponse(_ data: Data, _ central: UUID, _ peer: Peer) -> [Event] {
        guard case .challenged(let macNonce) = peer, let paired else { return reject(central, .badMessage) }
        var r = Reader(data, skipping: 1)
        guard let watchNonce = try? r.take(SecureProtocol.nonceLength),
              let tag = try? r.take(SecureProtocol.macLength) else { return reject(central, .badMessage) }
        guard SessionAuth.verify(tag, secret: paired.secret, macNonce: macNonce, watchNonce: watchNonce,
                                 macID: paired.macID, watchID: paired.watchID) else {
            return reject(central, .badResponse)
        }
        let key = SessionAuth.sessionKey(secret: paired.secret, macNonce: macNonce, watchNonce: watchNonce)
        // One watch, one session: a reconnect (new Bluetooth address) replaces the old link.
        var events = endSessions(except: central, telling: .badMessage)
        peers[central] = .authenticated(PacketOpener(key: key))
        events.append(.send(SecureProtocol.message(.authOK, SessionAuth.macProof(key)), to: central))
        events.append(.authenticated(central, name: paired.name))
        return events
    }

    private func pairingStep(_ type: SecureProtocol.Message, _ data: Data, _ central: UUID) -> [Event] {
        func fail(_ reason: SecureProtocol.FailReason, closeWindow: Bool) -> [Event] {
            peers[central] = .rejected
            var events: [Event] = [.send(SecureProtocol.message(.pairFail, Data([reason.rawValue])), to: central)]
            if pairing?.central == central {
                pairing = nil
                events.append(.pairingFailed(reason))
            }
            if closeWindow { pairingOpen = false } // something was wrong mid-pairing: start over from the menu
            return events
        }

        if type == .pairStart {
            guard pairingOpen else { return fail(.pairingNotOpen, closeWindow: false) }
            guard pairing == nil else { return fail(.busy, closeWindow: false) }
            let session = MacPairingSession()
            guard let reply = try? session.handleStart(data) else { return fail(.badMessage, closeWindow: false) }
            pairing = (central, session)
            userConfirmed = false
            return [.send(reply, to: central)]
        }

        guard let pairing, pairing.central == central else { return fail(.badMessage, closeWindow: false) }
        do {
            switch type {
            case .pairNonce:
                let reply = try pairing.session.handleNonce(data)
                return [.send(reply, to: central), .pairingCode(pairing.session.code ?? "", watchName: pairing.session.watchName)]
            case .pairConfirm:
                try pairing.session.handleConfirm(data)
                return [.pairingWatchConfirmed] + finishPairingIfReady()
            case .pairCancel:
                self.pairing = nil
                return [.pairingFailed(.cancelled)]
            default:
                return []
            }
        } catch {
            return fail((error as? SecureProtocol.FailReason) ?? .badMessage, closeWindow: true)
        }
    }

    private func finishPairingIfReady() -> [Event] {
        guard userConfirmed, let pairing, pairing.session.watchConfirmed,
              let (record, reply) = try? pairing.session.finish() else { return [] }
        do {
            try store.saveRecord(record, Self.account)
        } catch {
            self.pairing = nil
            return [.pairingFailed(.badMessage)]
        }
        // Any session with a previously paired watch ends now.
        let events = endSessions(telling: .unknownWatch)
        paired = record
        self.pairing = nil
        pairingOpen = false
        userConfirmed = false
        peers[pairing.central] = .connected // the watch authenticates next, on this same link
        return events + [.send(reply, to: pairing.central), .paired(name: record.name)]
    }
}
