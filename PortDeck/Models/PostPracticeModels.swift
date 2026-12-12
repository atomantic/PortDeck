import Foundation

struct PostPracticeProgress: Decodable {
    struct Totals: Decodable {
        let practiceEntries: Int
    }

    let totals: Totals
}

struct PostMultiplicationDrill: Decodable {
    struct Question: Decodable {
        let prompt: String
        let expected: Int
    }

    let type: String
    let config: [String: JSONValue]?
    let questions: [Question]
}

struct PostPracticeRun: Encodable {
    struct Attempt: Encodable {
        struct Answer: Encodable {
            let prompt: String
            let expected: Int
            let answered: Int
            let correct: Bool
            let responseMs: Double
        }

        let id: UUID
        let module = "mental-math"
        let drillType = "multiplication"
        let inputMode = "keypad"
        let scorerProvenance = "portdeck"
        let difficulty: [String: JSONValue]?
        let questions: [Answer]
        let questionCount: Int
        let correctCount: Int
        let latencyMs: Double
    }

    let id: UUID
    let mode = "training"
    let startedAt: Date
    let completedAt: Date
    let attempts: [Attempt]
}

struct PostPracticeSession {
    let route: PortOSInstance.Route
    let profileName: String
    let drill: PostMultiplicationDrill
    private let runID = UUID()
    private let attemptID = UUID()
    private let startedAt: Date
    private let started: ContinuousClock.Instant
    private var questionStarted: ContinuousClock.Instant
    private var answers: [PostPracticeRun.Attempt.Answer] = []
    private(set) var completedRun: PostPracticeRun?

    init(route: PortOSInstance.Route, profileName: String, drill: PostMultiplicationDrill) {
        self.route = route
        self.profileName = profileName
        self.drill = drill
        startedAt = .now
        started = .now
        questionStarted = started
    }

    var questionNumber: Int { answers.count + 1 }
    var currentQuestion: PostMultiplicationDrill.Question? {
        guard drill.questions.indices.contains(answers.count) else { return nil }
        return drill.questions[answers.count]
    }

    mutating func record(answer: Int) {
        guard let question = currentQuestion else { return }
        let now = ContinuousClock.now
        answers.append(.init(
            prompt: question.prompt,
            expected: question.expected,
            answered: answer,
            correct: answer == question.expected,
            responseMs: Self.milliseconds(questionStarted.duration(to: now))
        ))
        questionStarted = now
        if currentQuestion == nil {
            let elapsed = started.duration(to: now)
            completedRun = PostPracticeRun(
                id: runID,
                startedAt: startedAt,
                completedAt: startedAt.addingTimeInterval(Self.milliseconds(elapsed) / 1000),
                attempts: [.init(
                    id: attemptID,
                    difficulty: drill.config,
                    questions: answers,
                    questionCount: answers.count,
                    correctCount: answers.filter(\.correct).count,
                    latencyMs: Self.milliseconds(elapsed)
                )]
            )
        }
    }

    private static func milliseconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) * 1000 + Double(parts.attoseconds) / 1e15
    }
}

struct PendingPostPractice: Codable, Identifiable {
    let id: UUID
    let profileID: UUID
    let endpoint: String
    let profileName: String
    let correctCount: Int
    let questionCount: Int
    let elapsedSeconds: Double
    let body: Data

    var route: PortOSInstance.Route { .init(id: profileID, endpoint: endpoint) }

    init?(session: PostPracticeSession) throws {
        guard let run = session.completedRun, let attempt = run.attempts.first else { return nil }
        id = run.id
        profileID = session.route.id
        endpoint = session.route.endpoint
        profileName = session.profileName
        correctCount = attempt.correctCount
        questionCount = attempt.questionCount
        elapsedSeconds = attempt.latencyMs / 1000
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        body = try encoder.encode(run)
    }
}
