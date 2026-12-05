import CryptoKit
import Foundation
#if canImport(Security)
import Security
#endif

/// The secured WatchPointer protocol (version 2). The watch is the Bluetooth central and writes to the Mac's
/// input characteristic; the Mac is the peripheral and answers with notifications on the output characteristic.
///
/// **Pairing** (once, only while the Mac's "Pair New Watch…" window is open). Numeric comparison over P-256 ECDH,
/// with a commitment so a man in the middle can't steer both sides to the same code (chance 1 in 10⁶):
///
///     watch → Mac  pairStart    [0x20][watchID 16][watch public key 33][watch name UTF-8 ≤ 40]
///     Mac → watch  pairKey      [0xA0][macID 16][Mac public key 33][commit 32 = SHA256(tag‖keys‖Nm)]
///     watch → Mac  pairNonce    [0x21][Nw 32]
///     Mac → watch  pairReveal   [0xA1][Nm 32]              (watch checks the commit)
///     both show the 6-digit code = SHA256(tag‖IDs‖keys‖Nm‖Nw) mod 10⁶; the user confirms on the watch and the Mac
///     watch → Mac  pairConfirm  [0x22][HMAC(confirmKey, "watch"‖transcript) 32]
///     Mac → watch  pairDone     [0xA2][HMAC(confirmKey, "mac"‖transcript) 32]
///     Both store secret = HKDF(ECDH, salt: transcript) in the Keychain.
///
/// **Every connection**: challenge-response, then a fresh session key.
///
///     watch → Mac  authHello     [0x30][watchID 16]
///     Mac → watch  authChallenge [0xB0][macID 16][Nm 32]
///     watch → Mac  authResponse  [0x31][Nw 32][HMAC-SHA256(secret, tag‖Nm‖Nw‖macID‖watchID) 32]
///     Mac → watch  authOK        [0xB2 … see Message][HMAC(sessionKey, "mac ok") 32]
///     sessionKey = HKDF(secret, salt: Nm‖Nw)
///
/// **Input packets** after that (the original 5–7 byte packets, see `Kind` in the apps), sealed:
///
///     [plain packet][counter UInt32 LE][HMAC-SHA256(sessionKey, counter‖plain) 32]
///
/// Counters start at 1 and only go up. The Mac accepts each counter once (a 64-wide window, because writes with and
/// without response can arrive slightly out of order). A packet from an older session fails the HMAC (new key).
public enum SecureProtocol {
    public static let version: UInt8 = 2
    public static let idLength = 16
    public static let nonceLength = 32
    public static let publicKeyLength = 33 // compressed P-256
    public static let macLength = 32       // full HMAC-SHA256
    public static let counterLength = 4
    public static let maxNameLength = 40

    public enum Message: UInt8 {
        // watch → Mac, written with response
        case pairStart = 0x20, pairNonce = 0x21, pairConfirm = 0x22, pairCancel = 0x23
        case authHello = 0x30, authResponse = 0x31
        // Mac → watch, notifications
        case pairKey = 0xA0, pairReveal = 0xA1, pairDone = 0xA2, pairFail = 0xA3
        case authChallenge = 0xB0, authFail = 0xB1, authOK = 0xB2
    }

    /// Input packets (aim, clicks…) have a first byte below this; control messages are at or above it.
    public static let firstControlByte: UInt8 = 0x20

    public enum FailReason: UInt8, Error, Equatable {
        case pairingNotOpen = 1   // nobody chose "Pair New Watch…" on the Mac
        case busy = 2             // another watch is pairing right now
        case badMessage = 3
        case notPaired = 4        // the Mac has no paired watch
        case unknownWatch = 5     // the Mac is paired with a different watch (or forgot this one)
        case badResponse = 6      // wrong HMAC: wrong secret
        case cancelled = 7
        case wrongMac = 8         // watch side: the Mac isn't the one this watch paired with
        case badCommitment = 9    // watch side: the Mac's nonce doesn't match what it committed to
    }

    static func message(_ type: Message, _ parts: Data...) -> Data {
        var out = Data([type.rawValue])
        for part in parts { out.append(part) }
        return out
    }
}

// MARK: Pieces

/// Reads fixed-size fields off the front of a message; every read is bounds-checked.
struct Reader {
    private let data: Data
    private var offset: Int

    init(_ data: Data, skipping: Int = 0) {
        self.data = Data(data) // re-base so indices start at 0
        offset = skipping
    }

    mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, offset + count <= data.count else { throw SecureProtocol.FailReason.badMessage }
        defer { offset += count }
        return data.subdata(in: offset..<offset + count)
    }

    var rest: Data { data.subdata(in: min(offset, data.count)..<data.count) }
    var isAtEnd: Bool { offset >= data.count }
}

public enum SecureRandom {
    /// Cryptographically secure random bytes. Crashes rather than ever returning predictable ones.
    public static func bytes(_ count: Int) -> Data {
        guard count > 0 else { return Data() }
        var data = Data(count: count)
        let status = data.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, count, $0.baseAddress!) }
        precondition(status == errSecSuccess, "No secure random bytes")
        return data
    }
}

extension UInt32 {
    var littleEndianData: Data { withUnsafeBytes(of: littleEndian) { Data($0) } }
    init?(littleEndianData d: Data) {
        guard d.count == 4 else { return nil }
        let b = Data(d)
        self = UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
    }
}

enum Label {
    static func data(_ s: String) -> Data { Data(s.utf8) }
    static let commit = data("WatchPointer v2 pair commit")
    static let code = data("WatchPointer v2 pair code")
    static let transcript = data("WatchPointer v2 pair transcript")
    static let confirmKey = data("WatchPointer v2 confirm key")
    static let secret = data("WatchPointer v2 long-term secret")
    static let watchConfirms = data("WatchPointer v2 watch confirms")
    static let macConfirms = data("WatchPointer v2 mac confirms")
    static let auth = data("WatchPointer v2 auth")
    static let session = data("WatchPointer v2 session key")
    static let macOK = data("WatchPointer v2 mac ok")
}

func hmac(_ key: SymmetricKey, _ parts: Data...) -> Data {
    var h = HMAC<SHA256>(key: key)
    for part in parts { h.update(data: part) }
    return Data(h.finalize())
}

/// Constant-time check of a received MAC against the expected inputs.
func hmacMatches(_ received: Data, key: SymmetricKey, _ parts: Data...) -> Bool {
    var message = Data()
    for part in parts { message.append(part) }
    return HMAC<SHA256>.isValidAuthenticationCode(received, authenticating: message, using: key)
}

func sha256(_ parts: Data...) -> Data {
    var h = SHA256()
    for part in parts { h.update(data: part) }
    return Data(h.finalize())
}
