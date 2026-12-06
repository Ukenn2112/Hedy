import CryptoKit
import Foundation

public enum HedyCryptoError: Error, Equatable {
    case badHello, badConfirm, lowOrderPoint, decryptFailed, frameTooLarge
}

/// Control channel handshake (protocol §2.1).
public struct ControlHandshake {
    public static let magic = Data("HDY1".utf8)

    public let clientHello: Data
    let ephemeral: Curve25519.KeyAgreement.PrivateKey
    let psk: Data

    /// - Parameters: `ephemeral` and `random` are injectable for test vectors.
    public init(deviceID: Data, psk: Data, ephemeral: Curve25519.KeyAgreement.PrivateKey = .init(), random: Data = randomBytes(16)) {
        precondition(deviceID.count == 16 && psk.count == 32 && random.count == 16)
        var hello = Self.magic
        hello.append(0x01)
        hello.append(deviceID)
        hello.append(ephemeral.publicKey.rawRepresentation)
        hello.append(random)
        clientHello = hello
        self.ephemeral = ephemeral
        self.psk = psk
    }

    public struct Keys {
        public let c2s: SymmetricKey
        public let s2c: SymmetricKey
        public let confirm: SymmetricKey
        public let transcript: Data
    }

    /// Validates ServerHello and returns the session keys.
    public func finish(serverHello: Data) throws -> Keys {
        let s = serverHello.rebased
        guard s.count == 69, s.prefix(4) == Self.magic, s[4] == 0x02 else { throw HedyCryptoError.badHello }
        let ephS = s[5..<37], randS = s[37..<53], confirm = s[53..<69]
        let keys = try Self.derive(psk: psk, ownPrivate: ephemeral, peerPublic: Data(ephS), clientHello: clientHello, ephS: Data(ephS), randS: Data(randS))
        let expected = Self.confirmTag(keys)
        guard constantTimeEqual(expected, Data(confirm)) else { throw HedyCryptoError.badConfirm }
        return keys
    }

    static func derive(psk: Data, ownPrivate: Curve25519.KeyAgreement.PrivateKey, peerPublic: Data, clientHello: Data, ephS: Data, randS: Data) throws -> Keys {
        let pub: Curve25519.KeyAgreement.PublicKey
        do { pub = try .init(rawRepresentation: peerPublic) } catch { throw HedyCryptoError.badHello }
        let shared: Data
        do { shared = try ownPrivate.sharedSecretFromKeyAgreement(with: pub).withUnsafeBytes { Data($0) } } catch { throw HedyCryptoError.lowOrderPoint }
        guard shared.contains(where: { $0 != 0 }) else { throw HedyCryptoError.lowOrderPoint }
        var t = clientHello
        t.append(ephS)
        t.append(randS)
        let th = Data(SHA256.hash(data: t))
        let prk = HKDF<SHA256>.extract(inputKeyMaterial: SymmetricKey(data: shared), salt: psk)
        var info = Data("hedy v1 control".utf8)
        info.append(th)
        let okm = HKDF<SHA256>.expand(pseudoRandomKey: prk, info: info, outputByteCount: 96).withUnsafeBytes { Data($0) }
        return Keys(c2s: SymmetricKey(data: okm[0..<32]), s2c: SymmetricKey(data: okm[32..<64]), confirm: SymmetricKey(data: okm[64..<96]), transcript: th)
    }

    static func confirmTag(_ keys: Keys) -> Data {
        var m = Data("server".utf8)
        m.append(keys.transcript)
        return Data(HMAC<SHA256>.authenticationCode(for: m, using: keys.confirm)).prefix(16)
    }
}

func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
    guard a.count == b.count else { return false }
    var d: UInt8 = 0
    for (x, y) in zip(a, b) { d |= x ^ y }
    return d == 0
}

/// One direction of the encrypted control stream (protocol §2.2).
public struct FrameCipher {
    public static let maxPlaintext = 16_000
    let key: SymmetricKey
    public private(set) var counter: UInt64 = 0

    public init(key: SymmetricKey) { self.key = key }

    static func nonce(_ counter: UInt64) -> ChaChaPoly.Nonce {
        var n = Data(count: 4)
        n.appendLE64(counter)
        return try! ChaChaPoly.Nonce(data: n)
    }

    public mutating func seal(_ plaintext: Data) throws -> Data {
        guard plaintext.count <= Self.maxPlaintext else { throw HedyCryptoError.frameTooLarge }
        let box = try ChaChaPoly.seal(plaintext, using: key, nonce: Self.nonce(counter))
        counter += 1
        return box.ciphertext + box.tag
    }

    public mutating func open(_ frame: Data) throws -> Data {
        let f = frame.rebased
        guard f.count >= 16 else { throw HedyCryptoError.decryptFailed }
        do {
            let box = try ChaChaPoly.SealedBox(nonce: Self.nonce(counter), ciphertext: f.prefix(f.count - 16), tag: f.suffix(16))
            let p = try ChaChaPoly.open(box, using: key)
            counter += 1
            return p
        } catch {
            throw HedyCryptoError.decryptFailed
        }
    }
}

/// Media packets (protocol §3).
public struct MediaCrypto: Sendable {
    public enum Kind: UInt8, Sendable { case audio = 1, probe = 2, probeReply = 3 }
    public enum Direction: UInt32, Sendable { case appToGateway = 0, gatewayToApp = 1 }

    let key: SymmetricKey
    public let session: UInt32

    public init(key: Data, session: UInt32) {
        self.key = SymmetricKey(data: key)
        self.session = session
    }

    static func nonce(_ dir: Direction, _ seq: UInt32) -> ChaChaPoly.Nonce {
        var n = Data()
        n.appendBE32(dir.rawValue)
        n.appendBE32(0)
        n.appendBE32(seq)
        return try! ChaChaPoly.Nonce(data: n)
    }

    public func seal(_ kind: Kind, seq: UInt32, direction: Direction, plaintext: Data) -> Data {
        var header = Data([kind.rawValue])
        header.appendBE32(session)
        header.appendBE32(seq)
        let box = try! ChaChaPoly.seal(plaintext, using: key, nonce: Self.nonce(direction, seq), authenticating: header)
        return header + box.ciphertext + box.tag
    }

    public struct Opened: Sendable {
        public let kind: Kind
        public let seq: UInt32
        public let plaintext: Data
    }

    public func open(_ packet: Data, direction: Direction) -> Opened? {
        let p = packet.rebased
        guard p.count >= 9 + 16, let kind = Kind(rawValue: p[0]), p.be32(at: 1) == session else { return nil }
        let seq = p.be32(at: 5)
        guard let box = try? ChaChaPoly.SealedBox(nonce: Self.nonce(direction, seq), ciphertext: p[9..<(p.count - 16)], tag: p.suffix(16)),
              let plain = try? ChaChaPoly.open(box, using: key, authenticating: p.prefix(9)) else { return nil }
        return Opened(kind: kind, seq: seq, plaintext: plain)
    }
}

/// 64-packet sliding replay window.
public struct ReplayWindow: Sendable {
    var highest: UInt32 = 0
    var bitmap: UInt64 = 0
    public init() {}

    /// Returns true and records `seq` if it has not been seen and is not too old.
    public mutating func accept(_ seq: UInt32) -> Bool {
        guard seq != 0 else { return false }
        if seq > highest {
            let shift = seq - highest
            bitmap = shift >= 64 ? 1 : (bitmap << UInt64(shift)) | 1
            highest = seq
            return true
        }
        let offset = highest - seq
        guard offset < 64 else { return false }
        let bit: UInt64 = 1 << UInt64(offset)
        if bitmap & bit != 0 { return false }
        bitmap |= bit
        return true
    }
}

/// Push payload encryption (protocol §7).
public enum PushBox {
    public static func key(psk: Data) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: psk), salt: Data("hedy push".utf8), info: Data("hedy v1 push".utf8), outputByteCount: 32)
    }

    public static func open(_ box: Data, psk: Data, deviceID: Data) throws -> Data {
        let b = box.rebased
        guard b.count >= 12 + 16 else { throw HedyCryptoError.decryptFailed }
        do {
            let sealed = try ChaChaPoly.SealedBox(nonce: ChaChaPoly.Nonce(data: b.prefix(12)), ciphertext: b[12..<(b.count - 16)], tag: b.suffix(16))
            return try ChaChaPoly.open(sealed, using: key(psk: psk), authenticating: deviceID)
        } catch {
            throw HedyCryptoError.decryptFailed
        }
    }

    public static func seal(_ plaintext: Data, psk: Data, deviceID: Data, nonce: Data = randomBytes(12)) -> Data {
        let box = try! ChaChaPoly.seal(plaintext, using: key(psk: psk), nonce: ChaChaPoly.Nonce(data: nonce), authenticating: deviceID)
        return nonce + box.ciphertext + box.tag
    }
}
