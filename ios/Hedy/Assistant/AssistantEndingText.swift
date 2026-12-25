import Foundation
import HedyKit

// Compiled into the app and the notification extension; each has the strings
// in its own catalog.

extension AssistantEnding {
    /// Why the call ended, in the app's language.
    var text: String {
        switch self {
        case .remote: String(localized: "They hung up")
        case .owner: String(localized: "You ended the call")
        case .noAnswer: String(localized: "No Answer")
        case .busy: String(localized: "Busy")
        case .closed: String(localized: "Closed at the moment")
        case .rejected: String(localized: "Rejected")
        case .unreachable: String(localized: "The number can't be reached")
        case .cancelled: String(localized: "Cancelled")
        case .voicemail: String(localized: "Voicemail answered")
        case .silence: String(localized: "Nobody spoke")
        case .timeLimit: String(localized: "The time limit was reached")
        case .interrupted: String(localized: "The call was interrupted")
        case .modelLost: String(localized: "The assistant lost its connection")
        case .modelUnavailable: String(localized: "The assistant's voice service isn't available")
        case .failed: String(localized: "The call failed")
        case .unconfirmed: String(localized: "The line may still be open. Check that the call has really ended.")
        case .finished, .other: String(localized: "The call ended")
        }
    }
}
