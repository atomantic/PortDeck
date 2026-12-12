import Foundation

struct MediaJob: Decodable, Identifiable, Equatable {
    enum State: String, Equatable {
        case queued, running, completed, failed, canceled

        var isTerminal: Bool {
            switch self {
            case .completed, .failed, .canceled: true
            case .queued, .running: false
            }
        }
    }

    let id: String
    let kind: String
    let status: String
    let statusMsg: String?
    let progress: Double?

    var state: State? { State(rawValue: status) }
    var kindLabel: String { kind.replacingOccurrences(of: "-", with: " ").capitalized }
    var displayProgress: Double? {
        guard let progress, (0...1).contains(progress) else { return nil }
        return progress
    }
}
