import Foundation
import Testing
@testable import HedyKit

@Suite struct CryptoTests {
    @Test func handshakeRoundTrip() throws {
        let psk = randomBytes(32), dev = randomBytes(16)
        let client = ControlHandshake(deviceID: dev, psk: psk)
        // Gateway side, written with the same primitives.
        let ch = client.clientHello
        #expect(ch.count == 69)
        let serverEph = Curve25519KeyPair()
        let randS = randomBytes(16)
        let keys = try ControlHandshake.derive(psk: psk, ownPrivate: serverEph.key, peerPublic: Data(ch[21..<53]), clientHello: ch, ephS: serverEph.key.publicKey.rawRepresentation, randS: randS)
        var sh = ControlHandshake.magic
        sh.append(0x02)
        sh.append(serverEph.key.publicKey.rawRepresentation)
        sh.append(randS)
        sh.append(ControlHandshake.confirmTag(keys))
        let ck = try client.finish(serverHello: sh)
        var a = FrameCipher(key: ck.c2s), b = FrameCipher(key: keys.c2s)
        let f = try a.seal(Data("{\"t\":\"ping\"}".utf8))
        #expect(try b.open(f) == Data("{\"t\":\"ping\"}".utf8))
        var bad = sh
        bad[bad.count - 1] ^= 1
        #expect(throws: HedyCryptoError.badConfirm) { try client.finish(serverHello: bad) }
        let other = ControlHandshake(deviceID: dev, psk: randomBytes(32))
        #expect(throws: HedyCryptoError.badConfirm) { try other.finish(serverHello: sh) }
    }

    @Test func mediaAndReplay() {
        let m = MediaCrypto(key: randomBytes(32), session: 0x1234_5678)
        let p = m.seal(.audio, seq: 7, direction: .appToGateway, plaintext: Data([1, 2, 3]))
        #expect(m.open(p, direction: .appToGateway)?.plaintext == Data([1, 2, 3]))
        #expect(m.open(p, direction: .gatewayToApp) == nil)
        var w = ReplayWindow()
        #expect(w.accept(5) && w.accept(3) && !w.accept(5) && w.accept(100) && !w.accept(30) && w.accept(99))
    }

    @Test func pushBox() throws {
        let psk = randomBytes(32), dev = randomBytes(16)
        let box = PushBox.seal(Data("hi".utf8), psk: psk, deviceID: dev)
        #expect(try PushBox.open(box, psk: psk, deviceID: dev) == Data("hi".utf8))
    }

    @Test func pairingURI() throws {
        let gw = randomBytes(16), dev = randomBytes(16), psk = randomBytes(32)
        let uri = "hedy://pair?v=1&gw=\(gw.base64URL)&name=Home&device=\(dev.base64URL)&psk=\(psk.base64URL)&direct=192.168.1.1:7788&direct=%5Bfd00::1%5D:7788"
        let p = try Pairing(uri: uri)
        #expect(p.gatewayID == gw && p.psk == psk && p.gatewayName == "Home")
        #expect(p.direct == [.init(host: "192.168.1.1", port: 7788), .init(host: "fd00::1", port: 7788)])
    }
}

@Suite struct OpusTests {
    @Test func roundTrip() throws {
        let enc = try OpusEncoder(), dec = try OpusDecoder()
        var energyIn = 0.0, energyOut = 0.0
        for frame in 0..<50 {
            let pcm = (0..<320).map { i -> Int16 in
                Int16(8000 * sin(2 * Double.pi * 440 * Double(frame * 320 + i) / 16000))
            }
            let packet = try enc.encode(pcm)
            #expect(!packet.isEmpty && packet.count < 200)
            let out = try dec.decode(packet)
            #expect(out.count == 320)
            if frame > 10 {
                energyIn += pcm.reduce(0) { $0 + Double($1) * Double($1) }
                energyOut += out.reduce(0) { $0 + Double($1) * Double($1) }
            }
        }
        #expect(energyOut > energyIn * 0.3)
    }
}

import CryptoKit
struct Curve25519KeyPair { let key = Curve25519.KeyAgreement.PrivateKey() }
