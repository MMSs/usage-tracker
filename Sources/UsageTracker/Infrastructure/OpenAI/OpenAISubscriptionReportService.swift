import Foundation

@MainActor
final class OpenAISubscriptionReportService: ReportFetching, SessionStarting {
    private let usage: OpenAIUsageFetching
    private let starter: ChatGPTSessionStarter?

    init(usage: OpenAIUsageFetching, starter: ChatGPTSessionStarter? = nil) {
        self.usage = usage
        self.starter = starter
    }

    func fetchReport(credentials: [String: String], today: Date) async throws -> ProviderReport {
        OpenAIReportMapper.subscription(try await usage.fetchUsage(), now: today)
    }

    /// Sends one message in a ChatGPT Temporary chat, which opens the Codex
    /// 5-hour window. Without a starter there is no signed-in page to send from.
    func startSession(credentials: [String: String]) async throws {
        guard let starter else {
            throw FetchError.unauthorized
        }
        try await starter.start()
    }
}
