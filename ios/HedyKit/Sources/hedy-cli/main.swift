import Foundation
import HedyKit

// Developer tool: talks to a gateway from a Mac, using the same HedyKit as the app.
let store = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/hedy/pairing.json")

func fail(_ s: String) -> Never { FileHandle.standardError.write(Data((s + "\n").utf8)); exit(1) }

func loadPairing() -> Pairing {
    guard let d = try? Data(contentsOf: store), let p = try? JSONDecoder().decode(Pairing.self, from: d) else { fail("not paired: hedy-cli pair '<uri>'") }
    return p
}

func connect() async -> GatewayClient {
    let c = GatewayClient(pairing: loadPairing(), hello: ["t": "hello", "app": "hedy-cli", "os": "macOS", "wants": ["calls", "messages"]])
    do { try await c.connectOnce() } catch { fail("connect: \(error)") }
    return c
}

func tone(_ frame: Int, _ n: Int, rate: Double) -> [Int16] {
    (0..<n).map { i in Int16(6000 * sin(2 * Double.pi * 440 * Double(frame * n + i) / rate)) }
}

/// The call whose media is running, and relay candidates that arrived before it.
nonisolated(unsafe) var currentCall: CallSession?
nonisolated(unsafe) var earlyRelayPeer: String?
nonisolated(unsafe) var earlyRelayStandby: String?

func relayCandidate(_ addr: String) {
    if let c = currentCall { c.media.setRelayPeer(addr) } else { earlyRelayPeer = addr }
}

func relayStandby(_ addr: String) {
    if let c = currentCall { c.media.setRelayStandby(addr) } else { earlyRelayStandby = addr }
}

/// Runs a call's media: microphone or a 440 Hz tone; reports what comes back.
/// `--relay-only` skips the direct path to exercise TURN at home.
func runMedia(id: UUID, params: MediaParams, client: GatewayClient, mic: Bool, seconds: Double) async {
    let hosts = flags.contains("--relay-only") ? [] : (await client.directHost).map { [$0] } ?? []
    if hosts.isEmpty && params.turn == nil { fail("no media path: not on the gateway's network and no TURN relay") }
    let call: CallSession
    do { call = try CallSession(id: id, params: params) } catch { fail("media: \(error)") }
    call.media.onPathChange = { paths in print("paths:", paths.map { "\($0.name) rtt=\($0.rttMilliseconds.map(String.init) ?? "-")ms\($0.active ? " *" : "")" }.joined(separator: ", ")) }
    currentCall = call
    let listens = flags.contains("--listen") // the owner hears the assistant's call: a quiet microphone
    call.sparesSilence = listens
    call.startMedia(hosts: hosts) { addr in
        print("relay candidate \(addr)")
        Task { try? await client.send(["t": "relay.candidate", "id": .string(id.uuidString), "addr": .string(addr)]) }
    }
    if let p = earlyRelayPeer { call.media.setRelayPeer(p) }
    if let p = earlyRelayStandby { call.media.setRelayStandby(p) }
    if mic {
        do { try call.startAudio() } catch { fail("audio: \(error)") }
    }
    let frame = call.jitter.frameSamples
    var energy = 0.0, samples = 0
    let start = Date()
    var n = 0
    var out = [Float](repeating: 0, count: frame)
    let clock = ContinuousClock()
    let t0 = clock.now
    while Date().timeIntervalSince(start) < seconds {
        if !mic {
            call.send(listens ? [Int16](repeating: 0, count: frame) : tone(n, frame, rate: Double(params.rate)))
            out.withUnsafeMutableBufferPointer { call.jitter.read(into: $0) }
            if n > 25 { energy += out.reduce(0) { $0 + Double($1 * $1) }; samples += frame }
        }
        n += 1
        // Pace on the clock, not on sleep durations, so the stream stays real-time.
        try? await clock.sleep(until: t0.advanced(by: .milliseconds(params.ptime * n)))
    }
    let rms = samples > 0 ? (energy / Double(samples)).squareRoot() : 0
    print(String(format: "media: sent=%d received=%d lost=%d late=%d stretched=%d shrunk=%d peak=%d frames rms=%.4f", call.framesSent, call.framesReceivedCount, call.jitter.lost, call.jitter.late, call.jitter.stretched, call.jitter.shrunk, call.jitter.peakFrames, rms))
    for p in call.media.pathInfo { print("path \(p.name) rtt=\(p.rttMilliseconds.map(String.init) ?? "-")ms\(p.active ? " (active)" : "")") }
    call.stop()
    currentCall = nil
}

func printEvent(_ e: GatewayEvent) {
    switch e {
    case .state(let s): print("state: \(s.gatewayName) registered=\(s.registered) number=\(s.number ?? "-") access=\(s.access ?? "-")")
    case .message(let m): print("sms #\(m.seq) \(m.time) from \(m.from): \(m.body)")
    case .messageBatch(let items, let last):
        for m in items { print("sms #\(m.seq) \(m.time) from \(m.from): \(m.body)") }
        print("(\(items.count) messages, last=\(last))")
    default: print(e)
    }
}

setvbuf(stdout, nil, _IOLBF, 0)
let args = Array(CommandLine.arguments.dropFirst())
let flags = Set(args.filter { $0.hasPrefix("--") })
let valueFlags: Set<String> = ["--seconds", "--ring", "--after", "--kick"]
let words: [String] = {
    var out: [String] = [], skip = false
    for a in args {
        if skip { skip = false; continue }
        if valueFlags.contains(a) { skip = true; continue }
        if !a.hasPrefix("--") { out.append(a) }
    }
    return out
}()
func flagValue(_ name: String, _ d: Double) -> Double {
    if let i = args.firstIndex(of: name), i + 1 < args.count, let v = Double(args[i + 1]) { return v }
    return d
}

switch words.first {
case "pair":
    guard words.count == 2 else { fail("usage: hedy-cli pair '<hedy://pair?...>'") }
    do {
        let p = try Pairing(uri: words[1])
        try FileManager.default.createDirectory(at: store.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(p).write(to: store, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: store.path)
        print("paired with \(p.gatewayName), direct=\(p.direct.map(\.description)) relay=\(p.relay?.absoluteString ?? "-")")
    } catch { fail("pair: \(error)") }

case "status":
    let c = await connect()
    print("connected via \(await c.via ?? "?")")
    for await e in c.events { if case .state = e { printEvent(e); break } }

case "sync":
    let c = await connect()
    try? await c.send(["t": "msg.sync", "after": .number(flagValue("--after", 0))])
    for await e in c.events { if case .messageBatch = e { printEvent(e); break } }

case "send":
    guard words.count >= 3 else { fail("usage: hedy-cli send <to> <text>") }
    let c = await connect()
    let id = UUID()
    try? await c.send(["t": "msg.send", "id": .string(id.uuidString), "to": .string(words[1]), "body": .string(words[2...].joined(separator: " "))])
    for await e in c.events {
        printEvent(e)
        if case .messageStatus(let i, _, _) = e, i == id { break }
    }

case "dial":
    guard words.count == 2 else { fail("usage: hedy-cli dial <number> [--mic] [--seconds N]") }
    let c = await connect()
    let id = UUID()
    try? await c.send(["t": "call.dial", "id": .string(id.uuidString), "to": .string(words[1])])
    var mediaTask: Task<Void, Never>?
    for await e in c.events {
        printEvent(e)
        switch e {
        case .relayCandidate(let i, let addr) where i == id:
            relayCandidate(addr)
        case .relayStandby(let i, let addr) where i == id:
            relayStandby(addr)
        case .connected:
            currentCall?.media.repeatRelayCandidate()
        case .callMedia(let i, let m) where i == id && mediaTask == nil:
            mediaTask = Task { await runMedia(id: id, params: m, client: c, mic: flags.contains("--mic"), seconds: flagValue("--seconds", 8)) }
        case .callConnected(let i) where i == id:
            Task {
                await mediaTask?.value
                try? await c.send(["t": "call.end", "id": .string(id.uuidString)])
                try? await Task.sleep(for: .seconds(5)) // normally the answer to that ends it
                exit(0)
            }
        case .callEnded(let i, _, _) where i == id:
            mediaTask?.cancel()
            await mediaTask?.value
            exit(0)
        default: break
        }
    }

case "watch":
    // Keeps the session and prints how it moves between paths. The client
    // reacts to network changes by itself; `--kick N` also re-evaluates the
    // paths every N seconds, as a network change would.
    let c = GatewayClient(pairing: loadPairing(), hello: ["t": "hello", "app": "hedy-cli", "os": "macOS", "wants": ["calls", "messages"]])
    let t0 = Date()
    func stamp() -> String { String(format: "%6.1f", Date().timeIntervalSince(t0)) }
    await c.start()
    let kick = flagValue("--kick", 0)
    if kick > 0 {
        Task {
            while true {
                try? await Task.sleep(for: .seconds(kick))
                print(stamp(), "kick")
                await c.networkChanged(description: "kick")
            }
        }
    }
    for await e in c.events {
        switch e {
        case .connected(let via): print(stamp(), "connected via \(via)")
        case .disconnected(let why): print(stamp(), "disconnected: \(why)")
        case .state(let s): print(stamp(), "state registered=\(s.registered)")
        default: break
        }
    }

case "wait":
    let c = await connect()
    print("waiting for a call…")
    var active: UUID?
    for await e in c.events {
        printEvent(e)
        switch e {
        case .relayCandidate(let i, let addr) where i == active:
            relayCandidate(addr)
        case .relayStandby(let i, let addr) where i == active:
            relayStandby(addr)
        case .incomingCall(let call) where active == nil:
            active = call.id
            try? await c.send(["t": "call.ack", "id": .string(call.id.uuidString)])
            try? await Task.sleep(for: .seconds(flagValue("--ring", 2)))
            try? await c.send(["t": "call.answer", "id": .string(call.id.uuidString)])
            if let m = call.media {
                Task {
                    await runMedia(id: call.id, params: m, client: c, mic: flags.contains("--mic"), seconds: flagValue("--seconds", 10))
                    try? await c.send(["t": "call.end", "id": .string(call.id.uuidString)])
                }
            }
        case .callEnded(let i, _, _) where i == active:
            try? await Task.sleep(for: .milliseconds(300))
            exit(0)
        default: break
        }
    }

default:
    print("""
    hedy-cli pair '<uri>'            store a pairing
    hedy-cli status                  show the line state
    hedy-cli sync [--after N]        list stored messages
    hedy-cli send <to> <text>        send an SMS
    hedy-cli dial <to> [--mic] [--seconds N]
    hedy-cli wait [--mic] [--ring S] [--seconds N]   answer the next incoming call
    """)
}
