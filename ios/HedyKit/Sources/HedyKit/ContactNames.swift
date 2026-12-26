#if canImport(Contacts)
import Contacts
import Foundation

/// Phone number → contact name, from the address book (when the user allowed it).
/// Numbers match on their last nine digits, so `+81 90-…` and `090-…` agree.
public final class ContactNames: @unchecked Sendable {
    public static let shared = ContactNames()
    private let lock = NSLock()
    private var names: [String: String]?
    private var ids: [String: String] = [:]
    private var labels: [String: String] = [:]
    private var thumbs: [String: Data?] = [:]

    public static func key(_ number: String) -> String {
        String(number.filter(\.isNumber).suffix(9))
    }

    public var authorized: Bool {
        let s = CNContactStore.authorizationStatus(for: .contacts)
        #if os(iOS)
        return s == .authorized || s == .limited
        #else
        return s == .authorized
        #endif
    }

    public func name(for number: String) -> String? {
        guard PeerID(number).isNumber else { return nil } // digits in a sender's name are not a number
        let k = Self.key(number)
        guard k.count >= 6 else { return nil }
        if let names = lock.withLock({ names }) { return names[k] }
        reload()
        return lock.withLock { names?[k] }
    }

    /// The number's label in the contact ("mobile", "home" …), localized.
    public func label(for number: String) -> String? {
        guard name(for: number) != nil else { return nil }
        return lock.withLock { labels[Self.key(number)] }
    }

    /// The contact's identifier, for INPerson and its photo.
    public func identifier(for number: String) -> String? {
        guard name(for: number) != nil else { return nil }
        return lock.withLock { ids[Self.key(number)] }
    }

    /// The contact's thumbnail photo, if it has one.
    public func thumbnail(for number: String) -> Data? {
        guard let id = identifier(for: number) else { return nil }
        if let cached = lock.withLock({ thumbs[id] }) { return cached }
        let c = try? CNContactStore().unifiedContact(withIdentifier: id, keysToFetch: [CNContactThumbnailImageDataKey as CNKeyDescriptor])
        let data = c?.thumbnailImageData
        lock.withLock { thumbs[id] = .some(data) }
        return data
    }

    /// Re-reads the address book (call after access was granted or contacts changed).
    public func reload() {
        guard authorized else { return }
        let keys = [CNContactFormatter.descriptorForRequiredKeys(for: .fullName), CNContactPhoneNumbersKey as CNKeyDescriptor,
                    CNContactOrganizationNameKey as CNKeyDescriptor]
        var map: [String: String] = [:]
        var idMap: [String: String] = [:]
        var labelMap: [String: String] = [:]
        let request = CNContactFetchRequest(keysToFetch: keys)
        try? CNContactStore().enumerateContacts(with: request) { contact, _ in
            var name = CNContactFormatter.string(from: contact, style: .fullName) ?? ""
            if name.isEmpty { name = contact.organizationName }
            guard !name.isEmpty else { return }
            for p in contact.phoneNumbers {
                let k = Self.key(p.value.stringValue)
                if k.count >= 6, map[k] == nil {
                    map[k] = name
                    idMap[k] = contact.identifier
                    if let l = p.label { labelMap[k] = CNLabeledValue<CNPhoneNumber>.localizedString(forLabel: l) }
                }
            }
        }
        lock.withLock {
            names = map
            ids = idMap
            labels = labelMap
            thumbs = [:]
        }
    }
}
#endif
