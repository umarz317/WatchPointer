import CryptoKit
import Foundation

/// Challenge-response and per-connection keys.
public enum SessionAuth {
    /// The watch's answer to the Mac's challenge: HMAC-SHA256 under the long-term secret.
    public static func response(secret: Data, macNonce: Data, watchNonce: Data, macID: Data, watchID: Data) -> Data {
        hmac(SymmetricKey(data: secret), Label.auth, macNonce, watchNonce, macID, watchID)
    }

    /// Constant-time check of that answer.
    public static func verify(_ tag: Data, secret: Data, macNonce: Data, watchNonce: Data, macID: Data, watchID: Data) -> Bool {
        hmacMatches(tag, key: SymmetricKey(data: secret), Label.auth, macNonce, watchNonce, macID, watchID)
    }

    /// A fresh key for this connection only, so packets from any earlier connection never verify.
    public static func sessionKey(secret: Data, macNonce: Data, watchNonce: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: macNonce + watchNonce,
                               info: Label.session, outputByteCount: 32)
    }

    /// The Mac proves to the watch that it, too, knows the secret.
    static func macProof(_ key: SymmetricKey) -> Data { hmac(key, Label.macOK) }
}

/// Accepts each packet counter at most once. Counters must be newer than the newest seen, or one of the
/// `size` before it that hasn't been seen yet (writes with and without response can swap places on the way).
public struct ReplayWindow {
    public static let size: UInt32 = 64
    public private(set) var newest: UInt32 = 0
    private var seen: UInt64 = 0 // bit i set: counter `newest - i` was accepted

    public init() {}

    public mutating func accept(_ counter: UInt32) -> Bool {
        guard counter != 0 else { return false }
        if counter > newest {
            let shift = counter - newest
            seen = shift >= 64 ? 0 : seen << UInt64(shift)
            seen |= 1
            newest = counter
            return true
        }
        let age = newest - counter
        guard age < ReplayWindow.size else { return false } // too old to tell: refuse
        let bit: UInt64 = 1 << UInt64(age)
        guard seen & bit == 0 else { return false }          // replay
        seen |= bit
        return true
    }
}

/// Watch side: adds a counter and an HMAC to each input packet.
public struct PacketSealer {
    private let key: SymmetricKey
    public private(set) var counter: UInt32 = 0

    public init(key: SymmetricKey) { self.key = key }

    /// nil only after 4 billion packets (about 16 months at 100 a second): reconnect for a new session.
    public mutating func seal(_ plain: Data) -> Data? {
        guard counter < .max else { return nil }
        counter += 1
        let c = counter.littleEndianData
        return plain + c + hmac(key, c, plain)
    }
}

/// Mac side: checks the HMAC, then the counter. Returns the original packet, or nil to ignore it.
public struct PacketOpener {
    private let key: SymmetricKey
    private var window = ReplayWindow()

    public init(key: SymmetricKey) { self.key = key }

    public mutating func open(_ sealed: Data) -> Data? {
        let d = Data(sealed)
        let overhead = SecureProtocol.counterLength + SecureProtocol.macLength
        guard d.count > overhead else { return nil }
        let plain = d.prefix(d.count - overhead)
        let c = d.subdata(in: plain.count..<plain.count + SecureProtocol.counterLength)
        let tag = d.suffix(SecureProtocol.macLength)
        // Only a packet with a valid HMAC may move the window, or a forger could push it ahead and block the watch.
        guard hmacMatches(Data(tag), key: key, c, Data(plain)),
              let counter = UInt32(littleEndianData: c), window.accept(counter) else { return nil }
        return Data(plain)
    }
}
