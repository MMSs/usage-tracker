import Foundation
@testable import UsageTracker

/// Answers each request from the response whose key is the longest suffix of
/// the request's path; anything unmatched is a 404. A route given several
/// responses answers with the next one each time it is matched and repeats
/// the last. Requests whose path ends in `heldSuffix` wait for `gate` first,
/// and a request from a cancelled task throws `CancellationError`, as the
/// real bridge does.
@MainActor
final class FakeClaudeWebRequester: ClaudeWebRequesting {
    private(set) var requests: [ClaudeWebRequest] = []
    /// Requests that were answered rather than cancelled.
    private(set) var sent: [ClaudeWebRequest] = []
    let gate = SuspendedGate()
    private(set) var isHolding = false
    var heldSuffix: String?
    /// Paths ending in a key throw its error instead of answering.
    var failures: [String: any Error] = [:]
    private let routes: [(suffix: String, responses: [RecordingHTTPClient.Response])]
    private var served: [String: Int] = [:]

    convenience init(routes: [String: RecordingHTTPClient.Response]) {
        self.init(sequences: routes.mapValues { [$0] })
    }

    init(sequences: [String: [RecordingHTTPClient.Response]]) {
        routes = sequences
            .map { (suffix: $0.key, responses: $0.value) }
            .sorted { $0.suffix.count > $1.suffix.count }
    }

    func send(_ request: ClaudeWebRequest) async throws -> ClaudeWebResponse {
        requests.append(request)
        if let heldSuffix, request.path.hasSuffix(heldSuffix) {
            isHolding = true
            await gate.wait()
        }
        try Task.checkCancellation()
        if let failure = failures.first(where: { "/\(request.path)".hasSuffix($0.key) }) {
            throw failure.value
        }
        sent.append(request)

        let response: RecordingHTTPClient.Response
        if let route = routes.first(where: { "/\(request.path)".hasSuffix($0.suffix) }), !route.responses.isEmpty {
            let index = served[route.suffix, default: 0]
            served[route.suffix] = index + 1
            response = route.responses[min(index, route.responses.count - 1)]
        } else {
            response = .status(404)
        }

        switch response {
        case let .ok(json):
            return ClaudeWebResponse(status: 200, contentType: "application/json", data: Data(json.utf8))
        case let .status(code, headers):
            return ClaudeWebResponse(status: code, contentType: headers["Content-Type"], data: Data(), retryAfter: headers["Retry-After"])
        }
    }
}
