import Testing
@testable import HedyKit

@Suite struct PeerIDTests {
    @Test func numbers() {
        for raw in ["09012345678", "+81 90-1234-5678", "(555) 564-8583", "141", "0005000501", "#31#", "*21*"] {
            #expect(PeerID(raw) == .number(raw), "\(raw)")
        }
    }

    /// A company's SMS comes from a name, which may have digits in it.
    @Test func names() {
        for raw in ["LINE", "Amazon", "7Eleven", "au5G", "楽天"] { #expect(PeerID(raw) == .name(raw), "\(raw)") }
        #expect(!PeerID("LINE").isNumber)
    }

    /// HR02's IMS service says `unknown`, the gateway `anonymous`, an unreadable push nothing.
    @Test func withheld() {
        for raw in ["", " ", "unknown", "Unknown", "anonymous", "Anonymous"] { #expect(PeerID(raw) == .withheld, "\(raw)") }
    }

    @Test func keys() {
        #expect(PeerID("09012345678").key == PeerID("+819012345678").key)
        #expect(PeerID("141").key == "141")
        #expect(PeerID("#31#").key == "31")
        #expect(PeerID("LINE").key == PeerID("Line").key)
        // Senders without a number used to share one empty key, and so one conversation.
        let keys = ["LINE", "Amazon", "unknown", "141", "09012345678"].map { PeerID($0).key }
        #expect(Set(keys).count == keys.count)
        #expect(!keys.contains(""))
    }

    #if canImport(Contacts)
    /// Digits in a sender's name are not looked up in the address book.
    @Test func namesAreNotContacts() {
        #expect(ContactNames.shared.name(for: "Shop0312345678") == nil)
    }
    #endif
}
