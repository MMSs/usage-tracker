import Foundation

@MainActor
protocol OpenAIUsageFetching {
    func fetchUsage() async throws -> OpenAIUsageResponse
}

/// Reads chatgpt.com through the signed-in web session, whose page adds the
/// access token itself; Swift never sees it.
final class OpenAIUsageService: OpenAIUsageFetching {
    private static let baseURL = "https://chatgpt.com/backend-api"

    private let web: WebRequesting

    init(web: WebRequesting) {
        self.web = web
    }

    func fetchUsage() async throws -> OpenAIUsageResponse {
        let request = WebRequest(path: "wham/usage", method: "GET", body: nil, accept: "application/json")
        let endpoint = LogFormat.endpoint(URL(string: "\(Self.baseURL)/\(request.path)"))
        let start = ContinuousClock.now
        let response = try await web.send(request)
        let milliseconds = Int((ContinuousClock.now - start) / .milliseconds(1))

        let data = try HTTPResponseHandler.check(
            status: response.status,
            contentType: response.contentType,
            data: response.data,
            method: request.method,
            endpoint: endpoint,
            retryAfter: response.retryAfter,
            milliseconds: milliseconds
        )
        let usage = try HTTPResponseHandler.decode(OpenAIUsageResponse.self, from: data)

        // An unreadable reset would read as a closed session, which auto-start acts on.
        if usage.primary?.hasUnreadableReset == true || usage.secondary?.hasUnreadableReset == true {
            Log.http.error("usage response has an unreadable reset time")
            throw FetchError.decoding
        }

        return usage
    }
}
