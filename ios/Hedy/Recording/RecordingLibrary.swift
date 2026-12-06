import AVFoundation
import Foundation
import Observation

/// The recorded calls on this iPhone and the recording settings. The index is a
/// JSON file next to the audio files in `directory`; the settings live in
/// UserDefaults. Recordings never leave the device.
@MainActor
@Observable
final class RecordingLibrary {
    /// Application Support/Recordings, excluded from backup.
    nonisolated static let directory: URL = {
        var dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dir.setResourceValues(values)
        return dir
    }()

    /// Newest first.
    private(set) var all: [CallRecording] = []

    var mode: RecordingMode {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: Keys.mode) }
    }
    var playsTone: Bool {
        didSet { UserDefaults.standard.set(playsTone, forKey: Keys.playsTone) }
    }
    var retention: RecordingRetention {
        didSet {
            UserDefaults.standard.set(retention.rawValue, forKey: Keys.retention)
            applyRetention()
        }
    }

    var totalBytes: Int64 { all.reduce(0) { $0 + $1.bytes } }

    private enum Keys {
        static let mode = "recording.mode"
        static let playsTone = "recording.playsTone"
        static let retention = "recording.retention"
    }

    private let indexURL = RecordingLibrary.directory.appendingPathComponent("index.json")

    init() {
        let d = UserDefaults.standard
        mode = d.string(forKey: Keys.mode).flatMap(RecordingMode.init(rawValue:)) ?? .manual
        playsTone = d.object(forKey: Keys.playsTone) as? Bool ?? true
        retention = d.string(forKey: Keys.retention).flatMap(RecordingRetention.init(rawValue:)) ?? .forever
        all = (try? Data(contentsOf: indexURL)).flatMap { try? JSONDecoder().decode([CallRecording].self, from: $0) } ?? []
        all.sort { $0.date > $1.date }
        applyRetention()
        let known = Set(all.map(\.fileName)), launched = Date.now
        Task.detached(priority: .utility) { Self.removeUnfinishedFiles(keeping: known, createdBefore: launched) }
    }

    /// A recording cut off by a crash (or the app being killed mid-call) has no
    /// index entry, and as its file was never finalised it cannot be played:
    /// remove such files. Files that still play are left alone.
    private nonisolated static func removeUnfinishedFiles(keeping known: Set<String>, createdBefore launch: Date) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.creationDateKey]
        guard let urls = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: keys) else { return }
        for url in urls where url.pathExtension == "m4a" && !known.contains(url.lastPathComponent) {
            guard let created = try? url.resourceValues(forKeys: Set(keys)).creationDate, created < launch else { continue }
            if (try? AVAudioFile(forReading: url))?.length ?? 0 == 0 {
                try? fm.removeItem(at: url)
            }
        }
    }

    nonisolated func url(for r: CallRecording) -> URL {
        Self.directory.appendingPathComponent(r.fileName)
    }

    func recording(forRecent id: UUID) -> CallRecording? {
        all.first { $0.recentID == id }
    }

    func delete(_ id: UUID) {
        guard let i = all.firstIndex(where: { $0.id == id }) else { return }
        try? FileManager.default.removeItem(at: url(for: all[i]))
        all.remove(at: i)
        save()
    }

    func deleteAll() {
        for r in all { try? FileManager.default.removeItem(at: url(for: r)) }
        all = []
        save()
    }

    /// Adds a finished recording whose file is already in `directory` (engine).
    func add(_ r: CallRecording) {
        all.removeAll { $0.id == r.id }
        all.append(r)
        all.sort { $0.date > $1.date }
        save()
    }

    /// Drops recordings older than the retention period.
    private func applyRetention() {
        let days: Int
        switch retention {
        case .forever: return
        case .oneYear: days = 365
        case .thirtyDays: days = 30
        }
        guard let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: .now) else { return }
        for r in all where r.date < cutoff { delete(r.id) }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(all) else { return }
        try? data.write(to: indexURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

#if DEBUG
extension RecordingLibrary {
    /// Development (`hedy://seed-recordings`): gives up to three answered calls
    /// in Recents a short synthetic recording (a 16 kHz WAV tone with a varying
    /// level), so the recording UI can be tried without the engine.
    func seedPreviewRecordings(for recents: [RecentCall]) {
        let calls = recents.filter { $0.outcome == .answered && recording(forRecent: $0.id) == nil }.prefix(3)
        for (n, call) in calls.enumerated() {
            let seconds = [8.0, 23.0, 61.0][n]
            let data = Self.previewWAV(seconds: seconds)
            let r = CallRecording(id: UUID(), recentID: call.id, peer: call.peer, outgoing: call.outgoing,
                                  date: call.date, duration: seconds, fileName: "preview-\(call.id.uuidString).wav",
                                  bytes: Int64(data.count))
            do {
                try data.write(to: url(for: r))
                add(r)
            } catch {
                continue
            }
        }
    }

    private static func previewWAV(seconds: Double) -> Data {
        let rate = 16_000
        let count = Int(seconds * Double(rate))
        var pcm = Data(capacity: count * 2)
        for i in 0..<count {
            let t = Double(i) / Double(rate)
            let level = 0.15 + 0.25 * abs(sin(t * 1.7)) * abs(sin(t * 0.37 + 1))
            let sample = Int16(level * sin(2 * .pi * 220 * t) * Double(Int16.max))
            withUnsafeBytes(of: sample.littleEndian) { pcm.append(contentsOf: $0) }
        }
        var wav = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { wav.append(contentsOf: $0) } }
        wav.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + pcm.count))
        wav.append(contentsOf: Array("WAVE".utf8))
        wav.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
        wav.append(contentsOf: Array("data".utf8)); u32(UInt32(pcm.count))
        wav.append(pcm)
        return wav
    }
}
#endif
