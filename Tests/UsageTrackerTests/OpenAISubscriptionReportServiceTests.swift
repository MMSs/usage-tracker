import Foundation
import Testing
@testable import UsageTracker

@MainActor
struct OpenAISubscriptionReportServiceTests {
    private final class StubUsage: OpenAIUsageFetching {
        var result: Result<OpenAIUsageResponse, FetchError>
        private(set) var calls = 0

        init(_ result: Result<OpenAIUsageResponse, FetchError>) {
            self.result = result
        }

        func fetchUsage() async throws -> OpenAIUsageResponse {
            calls += 1
            return try result.get()
        }
    }

    private static let today = Date(timeIntervalSince1970: 1_792_800_000)

    private let response = OpenAIUsageResponse(
        planType: "plus",
        primary: .init(usedPercent: 42, windowSeconds: 18000, resetAt: Date(timeIntervalSince1970: 1_792_810_000)),
        secondary: nil,
        additional: [],
        credits: nil
    )

    @Test func reportMapsTheSignedInUsage() async throws {
        let service = OpenAISubscriptionReportService(usage: StubUsage(.success(response)))

        let report = try await service.fetchReport(credentials: [:], today: Self.today)

        #expect(report == OpenAIReportMapper.subscription(response, now: Self.today))
    }

    @Test func aSignedOutSessionIsUnauthorized() async {
        let usage = StubUsage(.failure(.unauthorized))
        let service = OpenAISubscriptionReportService(usage: usage)

        await #expect(throws: FetchError.unauthorized) {
            try await service.fetchReport(credentials: [:], today: Self.today)
        }
        #expect(usage.calls == 1)
    }

    @Test func theTemporarySessionStarterRefuses() async {
        let service = OpenAISubscriptionReportService(usage: StubUsage(.success(response)))

        await #expect(throws: FetchError.unauthorized) {
            try await service.startSession(credentials: [:])
        }
    }
}
