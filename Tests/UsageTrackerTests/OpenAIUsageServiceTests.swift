import Foundation
import Testing
@testable import UsageTracker

@MainActor
struct OpenAIUsageServiceTests {
    private func fixture(_ name: String) throws -> String {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))

        return try String(contentsOf: url, encoding: .utf8)
    }

    @Test
    func usageRequestCarriesTheRecipe() async throws {
        let web = try FakeWebRequester(routes: ["wham/usage": .ok(json: fixture("openai-wham-usage"))])

        let response = try await OpenAIUsageService(web: web).fetchUsage()

        #expect(web.requests == [WebRequest(path: "wham/usage", method: "GET", body: nil, accept: "application/json")])
        #expect(response.planType == "plus")
    }

    @Test(arguments: [
        #"{"rate_limit":{"primary_window":{"used_percent":3,"limit_window_seconds":18000,"reset_at":"soon"}}}"#,
        #"{"rate_limit":{"secondary_window":{"used_percent":3,"limit_window_seconds":604800,"reset_at":"soon"}}}"#,
    ])
    func anUnreadableSessionResetIsADecodingError(json: String) async throws {
        let service = OpenAIUsageService(web: FakeWebRequester(routes: ["wham/usage": .ok(json: json)]))

        await #expect(throws: FetchError.decoding) {
            try await service.fetchUsage()
        }
    }

    /// The page answers a synthetic 401 when its session has no access token.
    @Test
    func missingAccessTokenIsUnauthorized() async {
        let service = OpenAIUsageService(web: FakeWebRequester(routes: ["wham/usage": .status(401)]))

        await #expect(throws: FetchError.unauthorized) {
            try await service.fetchUsage()
        }
    }

    @Test
    func jsonForbiddenIsUnauthorized() async {
        let web = FakeWebRequester(routes: ["wham/usage": .status(403, headers: ["Content-Type": "application/json"])])

        await #expect(throws: FetchError.unauthorized) {
            try await OpenAIUsageService(web: web).fetchUsage()
        }
    }

    @Test
    func htmlChallengeIsChallenge() async {
        let web = FakeWebRequester(routes: ["wham/usage": .status(403, headers: ["Content-Type": "text/html"])])

        await #expect(throws: FetchError.challenge) {
            try await OpenAIUsageService(web: web).fetchUsage()
        }
    }
}
