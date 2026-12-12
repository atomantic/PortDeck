import Foundation
import Security

struct SharedDraft: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let created: Date
    let text: String
    let note: String?
    var attempted = false

    init(text: String, note: String = "", now: Date = .now) throws {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let context = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf16.count <= 10_000 else { throw ShareError.text }
        guard context.utf16.count <= 2_000 else { throw ShareError.note }
        guard context.isEmpty || Self.link(value) != nil else { throw ShareError.url }
        self.id = UUID()
        self.created = now
        self.text = value
        self.note = context.isEmpty ? nil : context
    }

    static func link(_ text: String) -> URL? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let url = URL(string: value), ["http", "https"].contains(url.scheme?.lowercased()),
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
        return url
    }

    var expired: Bool { created.addingTimeInterval(86400) <= .now }
    static let warning = "PortOS saves links as bookmarks. A repository link may also clone the repository on that machine."
}

enum ShareError: LocalizedError {
    case text, note, url, storage, unavailable, invalidReceipt

    var errorDescription: String? {
        switch self {
        case .text: "Share between 1 and 10,000 characters."
        case .note: "Use up to 2,000 characters for the note."
        case .url: "Share one web link or a plain-text selection."
        case .storage: "Couldn’t access shared drafts on this device. Unlock the device and try again."
        case .unavailable: "The draft expired or the destination changed. Check your selection."
        case .invalidReceipt: "PortOS did not confirm the capture."
        }
    }
}

/// The extension can add drafts, but has no entitlement for the main app's
/// default Keychain group. Each share gets its own account to avoid overwrites.
actor SharedDraftStore {
    static let live = SharedDraftStore()
    private let client: any KeychainItemClient
    private let group: String?
    private let service: String

    init(client: any KeychainItemClient = SystemKeychainItemClient(),
         group: String? = Bundle.main.object(forInfoDictionaryKey: "DraftAccessGroup") as? String,
         service: String = "net.shadowpuppet.PortDeck.shared-drafts") {
        self.client = client
        self.group = group
        self.service = service
    }

    private func query(_ id: UUID? = nil) throws -> [String: Any] {
        guard let group, !group.isEmpty else { throw ShareError.storage }
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccessGroup as String: group,
            kSecAttrService as String: service,
            kSecAttrSynchronizable as String: false
        ]
        if let id { query[kSecAttrAccount as String] = id.uuidString }
        return query
    }

    func save(_ draft: SharedDraft) throws {
        _ = try pending()
        var item = try query(draft.id)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        item[kSecValueData as String] = try JSONEncoder().encode(draft)
        guard client.add(item) == errSecSuccess else { throw ShareError.storage }
    }

    func pending() throws -> [SharedDraft] {
        var list = try query()
        list[kSecReturnAttributes as String] = true
        list[kSecMatchLimit as String] = kSecMatchLimitAll
        let (status, items) = client.copyMatching(list)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let rows = items as? [[String: Any]] else { throw ShareError.storage }
        var result: [SharedDraft] = []
        for row in rows {
            guard let account = row[kSecAttrAccount as String] as? String,
                  let id = UUID(uuidString: account) else { continue }
            var item = try query(id)
            item[kSecReturnData as String] = true
            item[kSecMatchLimit as String] = kSecMatchLimitOne
            let (status, value) = client.copyMatching(item)
            if status == errSecItemNotFound { continue }
            guard status == errSecSuccess, let data = value as? Data else { throw ShareError.storage }
            let draft = try JSONDecoder().decode(SharedDraft.self, from: data)
            if draft.expired { try discard(id) }
            else if draft.id == id { result.append(draft) }
        }
        return result.sorted { $0.created < $1.created }
    }

    // An interrupted submission must still require a deliberate retry after relaunch.
    func markAttempt(_ draft: SharedDraft) throws {
        guard !draft.expired else { throw ShareError.unavailable }
        var attempted = draft
        attempted.attempted = true
        let data = try JSONEncoder().encode(attempted)
        guard client.update(try query(draft.id), attributes: [kSecValueData as String: data]) == errSecSuccess
        else { throw ShareError.storage }
    }

    func discard(_ id: UUID) throws {
        let status = client.delete(try query(id))
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ShareError.storage }
    }
}
