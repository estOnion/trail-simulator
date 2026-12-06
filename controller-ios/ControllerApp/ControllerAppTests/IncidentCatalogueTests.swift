import XCTest
@testable import ControllerApp

@MainActor
final class IncidentCatalogueTests: XCTestCase {

    private func defaults() -> UserDefaults {
        let name = "catalogue-\(UUID().uuidString)"
        let d = UserDefaults(suiteName: name)!
        addTeardownBlock { d.removePersistentDomain(forName: name) }
        return d
    }

    final class Fetcher: IncidentCodeFetching, @unchecked Sendable {
        var result: Result<[CatalogueEntry], Error>
        var calls = 0
        init(_ r: Result<[CatalogueEntry], Error>) { result = r }
        func fetchIncidentCodes() async throws -> [CatalogueEntry] { calls += 1; return try result.get() }
    }

    private let route = CatalogueEntry(code: "route.service_down", kinds: ["fault", "rejection"], remedy: "Check the host's internet.")

    func testDecodesTheBackendsRows() throws {
        let json = Data(#"{"code":"unexpected","kinds":["fault","rejection"],"remedy":null}"#.utf8)
        let e = try JSONDecoder().decode(CatalogueEntry.self, from: json)
        XCTAssertEqual(e.code, "unexpected")
        XCTAssertNil(e.remedy)
        XCTAssertEqual(e.kinds, ["fault", "rejection"])
    }

    func testAFetchedCatalogueSurvivesALaunch() async {
        let d = defaults()
        let first = IncidentCatalogue(defaults: d)
        await first.refreshOnce(using: Fetcher(.success([route])))
        XCTAssertEqual(first.remedy(for: "route.service_down"), "Check the host's internet.")

        let relaunched = IncidentCatalogue(defaults: d)
        XCTAssertEqual(relaunched.remedy(for: "route.service_down"), "Check the host's internet.")
    }

    func testWithNoCacheOnlyTheClientCodesHaveABuiltInRemedy() {
        let c = IncidentCatalogue(defaults: defaults())
        XCTAssertNotNil(c.remedy(for: "client.unreachable"))
        XCTAssertNotNil(c.remedy(for: "client.live_dropped"))
        XCTAssertNotNil(c.remedy(for: "client.timeout"))
        XCTAssertNotNil(c.remedy(for: "client.undecodable"))
        XCTAssertNil(c.remedy(for: "route.service_down"))
        XCTAssertNil(c.remedy(for: "device.tunnel_down"))
        XCTAssertNil(c.remedy(for: nil))
    }

    func testAFailedFetchKeepsTheOldCache() async {
        let d = defaults()
        let c = IncidentCatalogue(defaults: d)
        await c.refreshOnce(using: Fetcher(.success([route])))
        let failing = Fetcher(.failure(BackendError.unanswered(URLError(.timedOut))))
        let again = IncidentCatalogue(defaults: d)
        await again.refreshOnce(using: failing)
        XCTAssertEqual(failing.calls, 1)
        XCTAssertEqual(again.remedy(for: "route.service_down"), "Check the host's internet.")
    }

    func testItIsFetchedOncePerLaunch() async {
        let f = Fetcher(.success([route]))
        let c = IncidentCatalogue(defaults: defaults())
        await c.refreshOnce(using: f)
        await c.refreshOnce(using: f)
        XCTAssertEqual(f.calls, 1)
    }

    /// A backend without the endpoint answers it with a rejection: asked once, not again.
    func testARejectedFetchIsNotAskedAgain() async {
        let f = Fetcher(.failure(BackendError(kind: .rejected(404), message: "not found")))
        let c = IncidentCatalogue(defaults: defaults())
        await c.refreshOnce(using: f)
        await c.refreshOnce(using: f)
        XCTAssertEqual(f.calls, 1)
        XCTAssertFalse(c.needsRefresh)
    }

    func testAFailedFetchMayBeTriedAgain() async {
        let f = Fetcher(.failure(BackendError.unanswered(URLError(.timedOut))))
        let c = IncidentCatalogue(defaults: defaults())
        await c.refreshOnce(using: f)
        f.result = .success([route])
        await c.refreshOnce(using: f)
        XCTAssertEqual(f.calls, 2)
        XCTAssertNotNil(c.remedy(for: "route.service_down"))
    }
}
