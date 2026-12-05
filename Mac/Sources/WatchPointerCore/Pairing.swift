import CryptoKit
import Foundation

/// What the Mac keeps about the one watch it accepts.
public struct PairedWatch: Codable, Equatable {
    public let watchID: Data
    public let macID: Data
    public let secret: Data
    public let name: String
}

/// What the watch keeps about the one Mac it talks to.
public struct PairedMac: Codable, Equatable {
    public let macID: Data
    public let watchID: Data
    public let secret: Data
    public let name: String
}

/// Values both sides derive from the same pairing exchange.
struct PairingMath {
    let transcript: Data
    let code: String
    let confirmKey: SymmetricKey
    let secret: Data

    init(shared: SharedSecret, watchID: Data, macID: Data, watchKey: Data, macKey: Data, macNonce: Data, watchNonce: Data) {
        transcript = sha256(Label.transcript, watchID, macID, watchKey, macKey, macNonce, watchNonce)
        code = PairingMath.code(watchID: watchID, macID: macID, watchKey: watchKey, macKey: macKey,
                                macNonce: macNonce, watchNonce: watchNonce)
        confirmKey = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: transcript,
                                                    sharedInfo: Label.confirmKey, outputByteCount: 32)
        secret = shared.hkdfDerivedSymmetricKey(using: SHA256.self, salt: transcript,
                                                sharedInfo: Label.secret, outputByteCount: 32)
            .withUnsafeBytes { Data($0) }
    }

    static func commitment(macKey: Data, watchKey: Data, macNonce: Data) -> Data {
        sha256(Label.commit, macKey, watchKey, macNonce)
    }

    /// Six digits, shown as "123 456". Depends on both public keys and both nonces.
    static func code(watchID: Data, macID: Data, watchKey: Data, macKey: Data, macNonce: Data, watchNonce: Data) -> String {
        let h = sha256(Label.code, watchID, macID, watchKey, macKey, macNonce, watchNonce)
        let n = (UInt32(h[0]) << 24 | UInt32(h[1]) << 16 | UInt32(h[2]) << 8 | UInt32(h[3])) % 1_000_000
        let digits = String(format: "%06u", n)
        return digits.prefix(3) + " " + digits.suffix(3)
    }
}

// MARK: Mac side

/// One pairing attempt, on the Mac. Steps must come in order; anything else throws and the attempt is over.
public final class MacPairingSession {
    public private(set) var code: String?
    public private(set) var watchName = ""
    public private(set) var watchConfirmed = false

    private let macID: Data
    private let key = P256.KeyAgreement.PrivateKey()
    private let macNonce: Data
    private var watchID: Data?
    private var watchKey: P256.KeyAgreement.PublicKey?
    private var math: PairingMath?

    public init(macID: Data = SecureRandom.bytes(SecureProtocol.idLength)) {
        self.macID = macID
        macNonce = SecureRandom.bytes(SecureProtocol.nonceLength)
    }

    private var macKeyData: Data { key.publicKey.compressedRepresentation }

    /// pairStart → pairKey (with the commitment to the Mac's nonce).
    public func handleStart(_ message: Data) throws -> Data {
        guard watchID == nil else { throw SecureProtocol.FailReason.badMessage }
        var r = Reader(message, skipping: 1)
        let id = try r.take(SecureProtocol.idLength)
        let keyData = try r.take(SecureProtocol.publicKeyLength)
        guard let theirs = try? P256.KeyAgreement.PublicKey(compressedRepresentation: keyData) else {
            throw SecureProtocol.FailReason.badMessage
        }
        let name = String(decoding: r.rest.prefix(SecureProtocol.maxNameLength), as: UTF8.self)
        watchID = id
        watchKey = theirs
        watchName = name.isEmpty ? "Apple Watch" : name
        let commit = PairingMath.commitment(macKey: macKeyData, watchKey: keyData, macNonce: macNonce)
        return SecureProtocol.message(.pairKey, macID, macKeyData, commit)
    }

    /// pairNonce → pairReveal. After this both sides can show the code.
    public func handleNonce(_ message: Data) throws -> Data {
        guard let watchID, let watchKey, math == nil else { throw SecureProtocol.FailReason.badMessage }
        var r = Reader(message, skipping: 1)
        let watchNonce = try r.take(SecureProtocol.nonceLength)
        let shared = try key.sharedSecretFromKeyAgreement(with: watchKey)
        let math = PairingMath(shared: shared, watchID: watchID, macID: macID,
                               watchKey: watchKey.compressedRepresentation, macKey: macKeyData,
                               macNonce: macNonce, watchNonce: watchNonce)
        self.math = math
        code = math.code
        return SecureProtocol.message(.pairReveal, macNonce)
    }

    /// pairConfirm: the watch's user tapped Confirm, and the watch proves it derived the same keys.
    public func handleConfirm(_ message: Data) throws {
        guard let math, !watchConfirmed else { throw SecureProtocol.FailReason.badMessage }
        var r = Reader(message, skipping: 1)
        let tag = try r.take(SecureProtocol.macLength)
        guard hmacMatches(tag, key: math.confirmKey, Label.watchConfirms, math.transcript) else {
            throw SecureProtocol.FailReason.badResponse
        }
        watchConfirmed = true
    }

    /// Both the watch and the person at the Mac confirmed: the record to store, and pairDone for the watch.
    public func finish() throws -> (watch: PairedWatch, reply: Data) {
        guard let math, let watchID, watchConfirmed else { throw SecureProtocol.FailReason.badMessage }
        let record = PairedWatch(watchID: watchID, macID: macID, secret: math.secret, name: watchName)
        return (record, SecureProtocol.message(.pairDone, hmac(math.confirmKey, Label.macConfirms, math.transcript)))
    }
}

// MARK: Watch side

/// One pairing attempt, on the watch.
public final class WatchPairingSession {
    public private(set) var code: String?

    private let watchID = SecureRandom.bytes(SecureProtocol.idLength)
    private let key = P256.KeyAgreement.PrivateKey()
    private let watchNonce = SecureRandom.bytes(SecureProtocol.nonceLength)
    private let name: String
    private var macID: Data?
    private var macKey: P256.KeyAgreement.PublicKey?
    private var commitment: Data?
    private var math: PairingMath?
    private var macName: String

    public init(watchName: String, macName: String) {
        var trimmed = watchName
        while trimmed.utf8.count > SecureProtocol.maxNameLength { trimmed.removeLast() } // whole characters only
        name = trimmed
        self.macName = macName
    }

    private var watchKeyData: Data { key.publicKey.compressedRepresentation }

    public func startMessage() -> Data {
        SecureProtocol.message(.pairStart, watchID, watchKeyData, Data(name.utf8))
    }

    /// pairKey → pairNonce. The Mac is now committed to its nonce, so it's safe to reveal ours.
    public func handleKey(_ message: Data) throws -> Data {
        guard macID == nil else { throw SecureProtocol.FailReason.badMessage }
        var r = Reader(message, skipping: 1)
        let id = try r.take(SecureProtocol.idLength)
        let keyData = try r.take(SecureProtocol.publicKeyLength)
        let commit = try r.take(SecureProtocol.macLength)
        guard let theirs = try? P256.KeyAgreement.PublicKey(compressedRepresentation: keyData) else {
            throw SecureProtocol.FailReason.badMessage
        }
        macID = id
        macKey = theirs
        commitment = commit
        return SecureProtocol.message(.pairNonce, watchNonce)
    }

    /// pairReveal: checks the Mac's nonce against its commitment, then the code can be shown.
    public func handleReveal(_ message: Data) throws -> String {
        guard let macID, let macKey, let commitment, math == nil else { throw SecureProtocol.FailReason.badMessage }
        var r = Reader(message, skipping: 1)
        let macNonce = try r.take(SecureProtocol.nonceLength)
        let macKeyData = macKey.compressedRepresentation
        let expected = PairingMath.commitment(macKey: macKeyData, watchKey: watchKeyData, macNonce: macNonce)
        guard expected == commitment else { throw SecureProtocol.FailReason.badCommitment } // public values, no timing secret
        let shared = try key.sharedSecretFromKeyAgreement(with: macKey)
        let math = PairingMath(shared: shared, watchID: watchID, macID: macID, watchKey: watchKeyData,
                               macKey: macKeyData, macNonce: macNonce, watchNonce: watchNonce)
        self.math = math
        code = math.code
        return math.code
    }

    /// The person tapped Confirm: the codes match.
    public func confirmMessage() throws -> Data {
        guard let math else { throw SecureProtocol.FailReason.badMessage }
        return SecureProtocol.message(.pairConfirm, hmac(math.confirmKey, Label.watchConfirms, math.transcript))
    }

    /// pairDone: the Mac proves it has the same keys (and its user confirmed). Returns what to store.
    public func handleDone(_ message: Data) throws -> PairedMac {
        guard let math, let macID else { throw SecureProtocol.FailReason.badMessage }
        var r = Reader(message, skipping: 1)
        let tag = try r.take(SecureProtocol.macLength)
        guard hmacMatches(tag, key: math.confirmKey, Label.macConfirms, math.transcript) else {
            throw SecureProtocol.FailReason.badResponse
        }
        return PairedMac(macID: macID, watchID: watchID, secret: math.secret, name: macName)
    }
}
