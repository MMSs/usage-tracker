import Foundation

/// A request to claude.ai's web API. It has no header field on purpose: the
/// bridge sends it from inside a signed-in web page, which supplies the
/// cookies, origin and user agent itself.
struct ClaudeWebRequest: Equatable, Sendable {
    let path: String
    let method: String
    let body: Data?
    let accept: String
}

struct ClaudeWebResponse: Sendable {
    let status: Int
    let contentType: String?
    let data: Data
    /// The response's `Retry-After` header, so a 429 backs off like other providers.
    var retryAfter: String? = nil
}

@MainActor
protocol ClaudeWebRequesting: AnyObject {
    /// `path` is relative to https://claude.ai/api/. Throws FetchError.offline / .transport / CancellationError.
    func send(_ request: ClaudeWebRequest) async throws -> ClaudeWebResponse
}
