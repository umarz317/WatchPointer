import CryptoKit
import Foundation

/// The watch's security logic, with no Bluetooth in it. The watch app feeds it the Mac's notifications and
/// sends what it returns. Not thread-safe: call it from one queue.
public final class WatchLink {
    public enum Event: Equatable {
        /// Write these bytes to the Mac's input characteristic (with response: control messages must arrive).
        case send(Data)
        /// Show this code and ask the person to confirm it matches the Mac.
        case showCode(String)
        case paired(PairedMac)
        /// The Mac proved it knows the secret; input packets can flow.
        case authenticated
        /// Give up on this connection.
        case failed(SecureProtocol.FailReason)
    }

    public static let account = "paired-mac"

    private enum State {
        case idle
        case pairing(WatchPairingSession)
        case awaitingChallenge(PairedMac)
        case awaitingOK(PairedMac, key: SymmetricKey)
        case authenticated(PacketSealer)
        case failed
    }

    private let store: SecretStore
    public private(set) var paired: PairedMac?
    private var state = State.idle
    /// Set when the person tapped Pair; used when the link to that Mac is up.
    private var pendingPairing: (watchName: String, macName: String)?

    public init(store: SecretStore) {
        self.store = store
        paired = store.loadRecord(PairedMac.self, Self.account)
    }

    public var isAuthenticated: Bool { if case .authenticated = state { true } else { false } }

    public func wantPairing(watchName: String, macName: String) {
        pendingPairing = (watchName, macName)
    }

    /// Forget the Mac: delete the secret.
    public func forget() {
        store.delete(Self.account)
        paired = nil
        pendingPairing = nil
        state = .idle
    }

    /// The link closed: back to the start. The next connection authenticates afresh.
    public func reset() {
        state = .idle
    }

    /// The link to the Mac is up and subscribed: pair or authenticate.
    public func linkReady() -> [Event] {
        if let pendingPairing {
            let session = WatchPairingSession(watchName: pendingPairing.watchName, macName: pendingPairing.macName)
            state = .pairing(session)
            return [.send(session.startMessage())]
        }
        if let paired {
            state = .awaitingChallenge(paired)
            return [.send(SecureProtocol.message(.authHello, paired.watchID))]
        }
        return []
    }

    /// The person confirmed the code matches the Mac's.
    public func confirmCode() -> [Event] {
        guard case .pairing(let session) = state, let message = try? session.confirmMessage() else { return [] }
        return [.send(message)]
    }

    public func cancelPairing() -> [Event] {
        pendingPairing = nil
        guard case .pairing = state else { return [] }
        state = .failed
        return [.send(SecureProtocol.message(.pairCancel))]
    }

    /// The link dropped mid-pairing: forget the attempt without sending anything.
    public func cancelPairingSilently() {
        pendingPairing = nil
        if case .pairing = state { state = .idle }
    }

    /// Adds counter and HMAC to an input packet. nil when not authenticated: nothing is sent then.
    public func seal(_ plain: Data) -> Data? {
        guard case .authenticated(var sealer) = state else { return nil }
        let sealed = sealer.seal(plain)
        state = .authenticated(sealer)
        return sealed
    }

    public func received(_ data: Data) -> [Event] {
        guard let first = data.first, let type = SecureProtocol.Message(rawValue: first) else { return [] }
        do {
            switch (type, state) {
            case (.pairKey, .pairing(let session)):
                return [.send(try session.handleKey(data))]
            case (.pairReveal, .pairing(let session)):
                return [.showCode(try session.handleReveal(data))]
            case (.pairDone, .pairing(let session)):
                let record = try session.handleDone(data)
                try store.saveRecord(record, Self.account)
                paired = record
                pendingPairing = nil
                state = .awaitingChallenge(record)
                return [.paired(record), .send(SecureProtocol.message(.authHello, record.watchID))]
            case (.pairFail, _), (.authFail, _):
                let reason = data.count > 1 ? SecureProtocol.FailReason(rawValue: data[data.startIndex + 1]) : nil
                state = .failed
                pendingPairing = nil // a new attempt starts from the person tapping Pair again
                return [.failed(reason ?? .badMessage)]
            case (.authChallenge, .awaitingChallenge(let paired)):
                var r = Reader(data, skipping: 1)
                let macID = try r.take(SecureProtocol.idLength)
                let macNonce = try r.take(SecureProtocol.nonceLength)
                guard macID == paired.macID else { throw SecureProtocol.FailReason.wrongMac }
                let watchNonce = SecureRandom.bytes(SecureProtocol.nonceLength)
                let tag = SessionAuth.response(secret: paired.secret, macNonce: macNonce, watchNonce: watchNonce,
                                               macID: paired.macID, watchID: paired.watchID)
                let key = SessionAuth.sessionKey(secret: paired.secret, macNonce: macNonce, watchNonce: watchNonce)
                state = .awaitingOK(paired, key: key)
                return [.send(SecureProtocol.message(.authResponse, watchNonce, tag))]
            case (.authOK, .awaitingOK(_, let key)):
                var r = Reader(data, skipping: 1)
                let proof = try r.take(SecureProtocol.macLength)
                guard hmacMatches(proof, key: key, Label.macOK) else { throw SecureProtocol.FailReason.wrongMac }
                state = .authenticated(PacketSealer(key: key))
                return [.authenticated]
            default:
                return [] // out of order: ignore
            }
        } catch {
            state = .failed
            return [.failed((error as? SecureProtocol.FailReason) ?? .badMessage)]
        }
    }
}
