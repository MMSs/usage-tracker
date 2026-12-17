import Foundation

/// A request to a signed-in site's web API. It has no header field on purpose: the
/// bridge sends it from inside a signed-in web page, which supplies the
/// cookies, origin and user agent itself.
struct WebRequest: Equatable, Sendable {
    let path: String
    let method: String
    let body: Data?
    let accept: String
}

struct WebResponse: Sendable {
    let status: Int
    let contentType: String?
    let data: Data
    /// The response's `Retry-After` header, so a 429 backs off like other providers.
    var retryAfter: String? = nil
}

@MainActor
protocol WebRequesting: AnyObject {
    /// `path` is relative to the site's API prefix (https://claude.ai/api/ for Claude). Throws FetchError.offline / .transport / CancellationError.
    func send(_ request: WebRequest) async throws -> WebResponse
}
