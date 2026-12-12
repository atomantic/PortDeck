import Foundation

struct BrainInboxItem: Decodable, Equatable, Identifiable, Sendable {
    let id: String
    let status: String
    let capturedText: String
    let classification: Classification?
    let updatedAt: String?

    struct Classification: Decodable, Equatable, Sendable {
        let destination: String?
        let title: String?
        let extracted: [String: JSONValue]?
    }

    var needsReview: Bool { status == "needs_review" }
    var suggestion: BrainReviewDestination? { classification?.destination.flatMap(BrainReviewDestination.init(rawValue:)) }
}

struct BrainInboxPage: Decodable, Sendable {
    let entries: [BrainInboxItem]
    let nextCursor: String?

    private enum CodingKeys: String, CodingKey { case entries, items, nextCursor }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        entries = try container.decodeIfPresent([BrainInboxItem].self, forKey: .entries)
            ?? container.decode([BrainInboxItem].self, forKey: .items)
        nextCursor = try container.decodeIfPresent(String.self, forKey: .nextCursor)
    }
}

struct BrainReviewField: Identifiable {
    enum Kind {
        case text(limit: Int, required: Bool = false)
        case lines(limit: Int)
        case choice([String])
        case timestamp
    }

    let id: String
    let label: String
    let kind: Kind
    var fallback: String = ""

    func value(from text: String) -> JSONValue? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch kind {
        case .text(let limit, let required):
            guard trimmed.utf16.count <= limit, !required || !trimmed.isEmpty else { return nil }
            return .string(trimmed)
        case .lines(let limit):
            let items = trimmed.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard items.allSatisfy({ $0.utf16.count <= limit }) else { return nil }
            return .array(items.map(JSONValue.string))
        case .choice(let choices):
            return choices.contains(trimmed) ? .string(trimmed) : nil
        case .timestamp:
            if trimmed.isEmpty { return .null }
            return Self.parseTimestamp(trimmed) == nil ? nil : .string(trimmed)
        }
    }

    static func parseTimestamp(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions.insert(.withFractionalSeconds)
        return formatter.date(from: value)
    }
}

enum BrainReviewDestination: String, CaseIterable, Identifiable, Sendable {
    case people, projects, ideas, admin, memories

    var id: Self { self }
    var label: String { rawValue.capitalized }

    func fields(for item: BrainInboxItem) -> [BrainReviewField] {
        let capture = item.capturedText.trimmingCharacters(in: .whitespacesAndNewlines)
        let suggestedTitle = item.suggestion == nil ? nil : item.classification?.title
        let title = Self.bounded(suggestedTitle ?? (capture.isEmpty ? "Untitled" : capture), length: 200)
        let name = BrainReviewField(id: "name", label: "Name", kind: .text(limit: 200, required: true), fallback: title)
        let titleField = BrainReviewField(id: "title", label: "Title", kind: .text(limit: 200, required: true), fallback: title)
        let tags = BrainReviewField(id: "tags", label: "Tags", kind: .lines(limit: 50))
        let notes = BrainReviewField(id: "notes", label: "Notes", kind: .text(limit: 5000))

        switch self {
        case .people:
            return [name,
                    .init(id: "context", label: "Context", kind: .text(limit: 2000)),
                    .init(id: "followUps", label: "Follow-ups", kind: .lines(limit: 500)),
                    .init(id: "lastTouched", label: "Last touched", kind: .timestamp),
                    tags]
        case .projects:
            return [name,
                    .init(id: "status", label: "Status", kind: .choice(["active", "waiting", "blocked", "someday", "done"]),
                          fallback: "active"),
                    .init(id: "nextAction", label: "Next action", kind: .text(limit: 500, required: true),
                          fallback: "Define next action"),
                    notes, tags]
        case .ideas:
            return [titleField,
                    .init(id: "oneLiner", label: "One-liner", kind: .text(limit: 500, required: true), fallback: title),
                    notes, tags]
        case .admin:
            return [titleField,
                    .init(id: "status", label: "Status", kind: .choice(["open", "waiting", "done"]), fallback: "open"),
                    .init(id: "dueDate", label: "Due date", kind: .timestamp),
                    .init(id: "nextAction", label: "Next action", kind: .text(limit: 500)),
                    notes]
        case .memories:
            return [titleField,
                    .init(id: "content", label: "Content", kind: .text(limit: 10000),
                          fallback: Self.bounded(capture, length: 10000)),
                    .init(id: "mood", label: "Mood", kind: .text(limit: 50)),
                    tags]
        }
    }

    private static func bounded(_ text: String, length: Int) -> String {
        if text.utf16.count <= length { return text }
        return String(decoding: text.utf16.prefix(length), as: UTF16.self)
    }
}

struct BrainReviewDraft {
    let destination: BrainReviewDestination
    let fields: [BrainReviewField]
    var values: [String: String]

    init(destination: BrainReviewDestination, item: BrainInboxItem) {
        self.destination = destination
        fields = destination.fields(for: item)
        let extracted = item.classification?.extracted ?? [:]
        values = Dictionary(uniqueKeysWithValues: fields.map { field in
            let value = extracted[field.id]
            let proposed = value?.stringValue ?? value?.arrayValue?.compactMap(\.stringValue).joined(separator: "\n")
            let initial = proposed.flatMap { field.value(from: $0) == nil ? nil : $0 }
            return (field.id, initial ?? field.fallback)
        })
    }

    var extracted: [String: JSONValue]? {
        var result: [String: JSONValue] = [:]
        for field in fields {
            guard let value = field.value(from: values[field.id] ?? "") else { return nil }
            result[field.id] = value
        }
        return result
    }
}

struct BrainReviewResolution: Decodable, Sendable {
    let inboxLog: BrainInboxItem
}

extension PortOSAPIClient {
    func brainInboxReviewPage(cursor: String?, baseURL: URL, password: String?) async throws -> BrainInboxPage {
        var query = [
            URLQueryItem(name: "status", value: "needs_review"),
            URLQueryItem(name: "limit", value: "20")
        ]
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        return try await request(baseURL: baseURL, path: "/api/brain/inbox", queryItems: query, password: password)
    }

    func brainInboxItem(_ id: String, baseURL: URL, password: String?) async throws -> BrainInboxItem {
        let entry: BrainInboxItem = try await request(
            baseURL: baseURL, path: "/api/brain/inbox/\(Self.pathID(id))", password: password
        )
        guard entry.id == id else { throw PortOSAPIError.invalidResponse }
        return entry
    }

    func resolveBrainReview(
        id: String, destination: BrainReviewDestination, extracted: [String: JSONValue],
        baseURL: URL, password: String?
    ) async throws {
        struct Payload: Encodable {
            let inboxLogId: String
            let destination: String
            let editedExtracted: [String: JSONValue]
        }
        let body = try JSONEncoder().encode(Payload(inboxLogId: id, destination: destination.rawValue, editedExtracted: extracted))
        let result: BrainReviewResolution = try await request(
            baseURL: baseURL, path: "/api/brain/review/resolve", method: "POST", password: password, body: body
        )
        guard result.inboxLog.id == id, result.inboxLog.status == "filed" else { throw PortOSAPIError.invalidResponse }
    }
}
