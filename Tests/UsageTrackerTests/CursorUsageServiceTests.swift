import Foundation
import Testing
@testable import UsageTracker

@MainActor
struct CursorUsageServiceTests {
    private let usageJSON = """
    {"billingCycleStart":"2026-09-01T00:00:00Z","billingCycleEnd":"2026-10-01T00:00:00Z","individualUsage":{"overall":{"used":5000,"limit":22000}},"isUnlimited":false}
    """

    @Test func sendsNoSpoofedHeaders() async throws {
        let client = FakeWebRequester(routes: [
            "usage-summary": .ok(json: usageJSON),
            "dashboard/get-user-organizations": .ok(json: "{}"),
            "dashboard/get-daily-spend-by-category": .ok(json: "{}"),
        ])
        let service = CursorUsageService(web: client)
        let start = Date(timeIntervalSince1970: 1_792_368_000)

        _ = try await service.fetchUsage()
        _ = try await service.fetchDailySpend(periodStart: start, periodEnd: start.addingTimeInterval(30 * 86400))

        #expect(client.requests.map(\.path) == [
            "usage-summary",
            "dashboard/get-user-organizations",
            "dashboard/get-daily-spend-by-category",
        ])
        #expect(client.requests.map(\.method) == ["GET", "POST", "POST"])
        for request in client.requests {
            #expect(request.accept == "application/json")
        }
        #expect(client.requests[0].body == nil)
    }

    @Test(arguments: [401, 403])
    func unauthorizedMapsToFetchErrorUnauthorized(status: Int) async {
        let client = FakeWebRequester(routes: ["usage-summary": .status(status, headers: ["Content-Type": "application/json"])])
        let service = CursorUsageService(web: client)

        await #expect(throws: FetchError.unauthorized) {
            try await service.fetchUsage()
        }
    }

    @Test func decodesPersonalPlanUsageWithoutOverall() async throws {
        let client = FakeWebRequester(routes: ["usage-summary": .ok(json: """
        {"billingCycleStart":"2026-09-19T17:34:26.859Z","billingCycleEnd":"2026-10-19T17:34:26.859Z","membershipType":"free","limitType":"user","isUnlimited":false,"individualUsage":{"plan":{"enabled":true,"used":0,"limit":0,"remaining":0,"autoPercentUsed":4,"totalPercentUsed":2},"onDemand":{"enabled":false,"used":0,"limit":null,"remaining":null}},"teamUsage":{}}
        """)])
        let service = CursorUsageService(web: client)

        let response = try await service.fetchUsage()

        #expect(response.individualUsage.overall == .init(used: 0, limit: nil, percentUsed: 2, percentSplit: .init(auto: 4, api: 0)))
    }

    @Test func decodesPaidPersonalPlanLimitAndOmittedZeroUsage() async throws {
        let client = FakeWebRequester(routes: ["usage-summary": .ok(json: """
        {"billingCycleStart":"2026-09-01T00:00:00Z","billingCycleEnd":"2026-10-01T00:00:00Z","isUnlimited":false,"individualUsage":{"plan":{"limit":2000}}}
        """)])
        let service = CursorUsageService(web: client)

        let response = try await service.fetchUsage()

        #expect(response.individualUsage.overall == .init(used: 0, limit: 2000))
    }

    private func dailySpend(
        _ json: String,
        client: FakeWebRequester? = nil
    ) async throws -> (response: DailySpendResponse, client: FakeWebRequester) {
        let client = client ?? FakeWebRequester(routes: [
            "get-user-organizations": .ok(json: "{}"),
            "get-daily-spend-by-category": .ok(json: json),
        ])
        let service = CursorUsageService(web: client)
        let start = Date(timeIntervalSince1970: 1_792_368_000)
        let response = try await service.fetchDailySpend(
            periodStart: start, periodEnd: start.addingTimeInterval(30 * 86400)
        )

        return (response, client)
    }

    private func count(_ client: FakeWebRequester, suffix: String) -> Int {
        client.requests.filter { $0.path.hasSuffix(suffix) }.count
    }

    // A free account has no daily-spend list; Cursor omits empty repeated fields.
    @Test(arguments: ["{}", #"{"categories":[]}"#, #"{"dailySpend":[]}"#])
    func emptyDailySpendDecodesAsNoDays(json: String) async throws {
        let (response, client) = try await dailySpend(json)

        #expect(response.dailySpend.isEmpty)
        // Not a decoding failure, so no identity retry.
        #expect(count(client, suffix: "get-user-organizations") == 1)
        #expect(count(client, suffix: "get-daily-spend-by-category") == 1)
    }

    @Test func populatedDailySpendIgnoresTheExtraKeys() async throws {
        let url = try #require(Bundle.module.url(forResource: "cursor-daily-spend", withExtension: "json", subdirectory: "Fixtures"))
        let (response, client) = try await dailySpend(String(contentsOf: url, encoding: .utf8))

        #expect(response.dailySpend.count == 5)
        #expect(response.dailySpend[0] == .init(day: "1792368000000", category: "claude-opus-5-5-low", spendCents: 95, totalTokens: "969191"))
        #expect(count(client, suffix: "get-daily-spend-by-category") == 1)
    }

    @Test func malformedDailySpendStillRetriesTheIdentityOnce() async throws {
        let client = FakeWebRequester(routes: [
            "get-user-organizations": .ok(json: "{}"),
            "get-daily-spend-by-category": .ok(json: #"{"dailySpend":"nope"}"#),
        ])

        await #expect(throws: FetchError.decoding) {
            _ = try await dailySpend("", client: client)
        }
        #expect(count(client, suffix: "get-daily-spend-by-category") == 2)
    }

    private func usageService(_ response: RecordingHTTPClient.Response) -> CursorUsageService {
        CursorUsageService(web: FakeWebRequester(routes: ["usage-summary": response]))
    }

    @Test func htmlForbiddenIsAChallengeNotExpiry() async {
        let service = usageService(.status(403, headers: ["Content-Type": "text/html; charset=utf-8"]))

        await #expect(throws: FetchError.challenge) {
            try await service.fetchUsage()
        }
    }

    @Test func otherStatusMapsToHTTPStatus() async {
        let service = usageService(.status(500))

        await #expect(throws: FetchError.httpStatus(500)) {
            try await service.fetchUsage()
        }
    }

    @Test func requestFailuresPropagateFromTheSession() async {
        let client = FakeWebRequester(routes: [:])
        client.failures = ["usage-summary": FetchError.offline]
        let service = CursorUsageService(web: client)

        await #expect(throws: FetchError.offline) {
            try await service.fetchUsage()
        }
    }

    @Test func urlSessionClientUsesAnEphemeralSessionWithoutAutomaticCookieHandling() {
        let configuration = URLSessionHTTPClient().configuration

        #expect(configuration.identifier == nil)
        #expect(configuration.httpCookieStorage == nil)
        #expect(configuration.httpShouldSetCookies == false)
        #expect(configuration.httpCookieAcceptPolicy == .never)
    }

    /// Every refresh repeats the same URL (the API month's bounds change
    /// once a month), so a cached response would pass for a fresh one.
    @Test func urlSessionClientNeverAnswersFromACache() {
        let configuration = URLSessionHTTPClient().configuration

        #expect(configuration.urlCache == nil)
        #expect(configuration.requestCachePolicy == .reloadIgnoringLocalCacheData)
    }

    /// The default resource timeout is seven days: a trickling response
    /// would hold its provider's refresh cycle, and its other half, that long.
    @Test func urlSessionClientGivesUpWellWithinARefreshInterval() {
        let configuration = URLSessionHTTPClient().configuration

        #expect(configuration.timeoutIntervalForRequest == 30)
        #expect(configuration.timeoutIntervalForResource == 60)
    }
}
