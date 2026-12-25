import SwiftData
import XCTest
@testable import PortDeck

@MainActor
final class DemoDataTests: XCTestCase {
    func testDemoSeedIsDeterministicAndIdempotent() throws {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true)
        let container = try ModelContainer(for: PortOSInstance.self, configurations: configuration)

        try DemoData.seed(modelContext: container.mainContext)
        try DemoData.seed(modelContext: container.mainContext)

        let instances = try container.mainContext.fetch(FetchDescriptor<PortOSInstance>())
        XCTAssertEqual(instances.count, 3)
        XCTAssertEqual(instances.first(where: { $0.localID == DemoData.primaryInstanceID })?.displayName, "Atlas Studio")
        XCTAssertTrue(instances.allSatisfy { $0.connectionState == .online })
    }

    func testDemoTransportProvidesFleetAndActionResponses() async throws {
        let baseURL = try XCTUnwrap(URL(string: "https://atlas-studio.demo.ts.net:5555"))
        let client = PortOSAPIClient(transport: DemoHTTPTransport())

        let topology = try await client.topology(baseURL: baseURL, password: nil)
        let manifest = try await client.paletteManifest(baseURL: baseURL, password: nil)
        let action = try await client.invokeAction(
            id: "focus_start",
            arguments: ["minutes": .number(25)],
            baseURL: baseURL,
            password: nil
        )
        let dailyLog = try await client.appendDailyLog(
            text: "Reviewed the offline demo.",
            date: "2026-07-16",
            source: "portdeck",
            baseURL: baseURL,
            password: nil
        )
        let assignable = try await client.assignableInstances(baseURL: baseURL, password: nil)
        let task = try await client.createTask(
            description: "Prepare the rollout",
            targetInstanceID: "portos-home",
            baseURL: baseURL,
            password: nil
        )

        XCTAssertEqual(topology.peers.count, 2)
        XCTAssertEqual(topology.selfIdentity?.name, "Atlas Studio")
        XCTAssertTrue(manifest.actions.contains(where: { $0.id == "focus_start" }))
        XCTAssertTrue(manifest.actions.contains(where: { $0.destructive == true }))
        XCTAssertEqual(action.result.summary, "Action completed on Atlas Studio.")
        XCTAssertEqual(dailyLog.entry.summary, "Added to the daily log.")
        XCTAssertEqual(assignable.instances.count, 3)
        XCTAssertEqual(task, CreatedTask(id: "demo-task-001", status: "pending"))
    }

    func testDictatedCaptureAppearsInTheDemoDailyLogDay() async throws {
        let baseURL = try XCTUnwrap(URL(string: "https://atlas-studio.demo.ts.net:5555"))
        let client = PortOSAPIClient(transport: DemoHTTPTransport())
        let instance = PortOSInstance(baseURL: baseURL, health: PortOSHealth(
            status: "ok", hostname: "atlas-studio", instanceID: "portos-atlas", name: "Atlas Studio", authRequired: false
        ))
        let date = try XCTUnwrap(Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 7, day: 16, hour: 12)))
        let composer = CaptureComposerModel()
        composer.text = "Dictated during the offline demo."
        composer.usedDictation = true

        await composer.submit(to: instance, destination: .dailyLog, date: date,
                              api: client, credentials: DemoCredentialStore())
        let day = try await client.dailyLogDay("2026-07-16", baseURL: baseURL, password: nil)

        XCTAssertEqual(composer.message?.1, .success)
        XCTAssertTrue(day.entry.objectValue?["content"]?.stringValue?.contains("Dictated during the offline demo.") == true)
    }

    func testDemoTaskErrorIsDeterministic() async {
        let baseURL = URL(string: "https://atlas-studio.demo.ts.net:5555")!
        do {
            _ = try await PortOSAPIClient(transport: DemoHTTPTransport()).createTask(
                description: "[demo error] duplicate",
                targetInstanceID: nil,
                baseURL: baseURL,
                password: nil
            )
            XCTFail("Expected demo duplicate error")
        } catch {
            XCTAssertEqual(error as? PortOSAPIError, .server(status: 409, message: "A matching task is already pending"))
        }
    }

    func testDemoReaderActionsReturnRenderableEntriesAndHonorTheLimit() async throws {
        let baseURL = try XCTUnwrap(URL(string: "https://atlas-studio.demo.ts.net:5555"))
        let client = PortOSAPIClient(transport: DemoHTTPTransport())

        let manifest = try await client.paletteManifest(baseURL: baseURL, password: nil)
        let recent = try XCTUnwrap(manifest.actions.first { $0.id == "brain_list_recent" })
        XCTAssertTrue(recent.isReader)

        let firstPage = try await client.invokeAction(id: recent.id, arguments: [:], baseURL: baseURL, password: nil)
        let firstDisplay = ActionResultDisplay(result: firstPage.result, envelopeOK: firstPage.ok)
        XCTAssertEqual(firstDisplay.rows.count, DemoFixtures.defaultLimit)
        XCTAssertEqual(firstDisplay.rows.first?.title, DemoFixtures.brainEntries.first?.text)

        let widened = try await client.invokeAction(
            id: recent.id,
            arguments: ["limit": .number(10)],
            baseURL: baseURL,
            password: nil
        )
        XCTAssertEqual(ActionResultDisplay(result: widened.result, envelopeOK: widened.ok).rows.count, 10)
    }

    func testDemoTransportRejectsUnknownRoutes() async throws {
        let url = try XCTUnwrap(URL(string: "https://atlas-studio.demo.ts.net:5555/not-a-demo-route"))
        let (_, response) = try await DemoHTTPTransport().data(for: URLRequest(url: url))

        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 404)
    }
}
