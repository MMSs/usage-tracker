import Foundation

@MainActor
final class OpenAISubscriptionReportService: ReportFetching, SessionStarting {
    private let usage: OpenAIUsageFetching

    init(usage: OpenAIUsageFetching) {
        self.usage = usage
    }

    func fetchReport(credentials: [String: String], today: Date) async throws -> ProviderReport {
        OpenAIReportMapper.subscription(try await usage.fetchUsage(), now: today)
    }

    /// Temporary: no session starter reaches chatgpt.com through the web
    /// session yet. Replaced in Task 9.
    func startSession(credentials: [String: String]) async throws {
        throw FetchError.unauthorized
    }
}
