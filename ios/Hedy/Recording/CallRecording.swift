import Foundation

/// One recorded call, stored only on this iPhone.
struct CallRecording: Codable, Identifiable, Hashable {
    var id: UUID
    var recentID: UUID?        // RecentCall.id of the call it belongs to
    var peer: String
    var outgoing: Bool
    var date: Date             // when recording started
    var duration: TimeInterval
    var fileName: String       // in RecordingLibrary.directory
    var bytes: Int64
}

enum RecordingMode: String, Codable, CaseIterable { case manual, automatic }

enum RecordingRetention: String, Codable, CaseIterable { case forever, oneYear, thirtyDays }
