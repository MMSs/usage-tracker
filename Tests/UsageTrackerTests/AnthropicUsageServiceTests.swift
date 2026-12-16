import Foundation
import Testing
@testable import UsageTracker

@MainActor
struct AnthropicUsageServiceTests {
    private func fixture(_ name: String) throws -> String {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))

        return try String(contentsOf: url, encoding: .utf8)
    }

    private func routes(overage: Bool = true) throws -> [String: RecordingHTTPClient.Response] {
        var routes: [String: RecordingHTTPClient.Response] = [
            "/organizations": .ok(json: try fixture("anthropic-organizations")),
            "/usage": .ok(json: try fixture("anthropic-usage")),
        ]
        if overage {
            routes["/overage_spend_limit"] = .ok(json: try fixture("anthropic-overage-spend-limit"))
            routes["/overage_credit_grant"] = .ok(json: try fixture("anthropic-overage-credit-grant"))
        }

        return routes
    }

    private func count(_ client: FakeClaudeWebRequester, suffix: String) -> Int {
        client.requests.filter { "/\($0.path)".hasSuffix(suffix) }.count
    }

    @Test func sendsNoSpoofedHeaders() async throws {
        let client = FakeClaudeWebRequester(routes: try routes())
        let service = AnthropicUsageService(web: client)

        _ = try await service.fetchSubscription()

        let organizations = try #require(client.requests.first { $0.path == "organizations" })
        let usage = try #require(client.requests.first { $0.path.hasSuffix("/usage") })
        for request in [organizations, usage] {
            #expect(request == ClaudeWebRequest(path: request.path, method: "GET", body: nil, accept: "application/json"))
        }
        #expect(organizations.path == "organizations")
        #expect(usage.path == "organizations/3f1c2a9e-7b4d-4e8a-9c61-0d2f5b8a7e14/usage")
    }

    @Test(arguments: [401, 403])
    func unauthorizedMapsToFetchErrorUnauthorized(status: Int) async throws {
        var routes = try routes()
        routes["/organizations"] = .status(status, headers: ["Content-Type": "application/json"])
        let service = AnthropicUsageService(web: FakeClaudeWebRequester(routes: routes))

        await #expect(throws: FetchError.unauthorized) {
            try await service.fetchSubscription()
        }
    }

    @Test func tooManyRequestsBacksOffUntilRetryAfter() async throws {
        var routes = try routes()
        routes["/usage"] = .status(429, headers: ["Retry-After": "120"])
        let service = AnthropicUsageService(web: FakeClaudeWebRequester(routes: routes))

        do {
            _ = try await service.fetchSubscription()
            Issue.record("expected a throw")
        } catch FetchError.rateLimited(let until) {
            #expect(until != nil)
        }
    }

    @Test func forgettingTheOrganizationsListsThemAgain() async throws {
        let client = FakeClaudeWebRequester(routes: try routes())
        let service = AnthropicUsageService(web: client)

        _ = try await service.fetchSubscription()
        #expect(service.organizations().count == 1)
        service.forgetOrganizations()
        #expect(service.organizations().isEmpty)
        _ = try await service.fetchSubscription()

        #expect(count(client, suffix: "/organizations") == 2)
    }

    @Test func snapshotCombinesUsagePlanAndOverage() async throws {
        let service = AnthropicUsageService(web: FakeClaudeWebRequester(routes: try routes()))

        let snapshot = try await service.fetchSubscription()

        #expect(snapshot.planName == "Max")
        #expect(snapshot.usage.fiveHour?.utilization == 30)
        // A plain JSONDecoder would drop every resets_at.
        #expect(snapshot.usage.fiveHour?.resetsAt != nil)
        #expect(snapshot.spendLimit != nil)
        #expect(snapshot.creditGrant == AnthropicOverageCreditGrant(granted: false, amountMinorUnits: nil, currency: nil))
    }

    @Test func organizationIsResolvedOnceAndCached() async throws {
        let client = FakeClaudeWebRequester(routes: try routes())
        let service = AnthropicUsageService(web: client)

        _ = try await service.fetchSubscription()
        _ = try await service.fetchSubscription()

        #expect(count(client, suffix: "/organizations") == 1)
        #expect(count(client, suffix: "/usage") == 2)
    }

    @Test func staleOrganizationIsReResolvedAfter404() async throws {
        let first = """
        [{"uuid":"old-org","rate_limit_tier":"default_claude_pro"}]
        """
        let client = switchingOrganizations(
            [first, try fixture("anthropic-organizations")],
            usage: try fixture("anthropic-usage")
        )
        let service = AnthropicUsageService(web: client)

        let snapshot = try await service.fetchSubscription()

        #expect(client.requests.map(\.path).filter { $0 == "organizations" }.count == 2)
        #expect(client.requests.map(\.path).contains { $0.hasSuffix("/old-org/usage") })
        #expect(client.requests.map(\.path).contains { $0.hasSuffix("/3f1c2a9e-7b4d-4e8a-9c61-0d2f5b8a7e14/usage") })
        #expect(snapshot.planName == "Max")
    }

    @Test(arguments: [
        RecordingHTTPClient.Response.status(401),
        .status(404),
        .ok(json: "not json"),
    ])
    func usageFailureClearsTheCacheAndRetriesOnce(response: RecordingHTTPClient.Response) async throws {
        var routes = try routes(overage: false)
        routes["/usage"] = response
        let client = FakeClaudeWebRequester(routes: routes)
        let service = AnthropicUsageService(web: client)

        await #expect(throws: (any Error).self) {
            try await service.fetchSubscription()
        }

        #expect(count(client, suffix: "/organizations") == 2)
        #expect(count(client, suffix: "/usage") == 2)
    }

    @Test(arguments: ["{}", #"{"five_hour":null,"seven_day":null}"#])
    func emptyUsageIsADecodingFailureAfterOneRetry(json: String) async throws {
        var routes = try routes(overage: false)
        routes["/usage"] = .ok(json: json)
        let client = FakeClaudeWebRequester(routes: routes)
        let service = AnthropicUsageService(web: client)

        await #expect(throws: FetchError.decoding) {
            try await service.fetchSubscription()
        }

        #expect(count(client, suffix: "/organizations") == 2)
        #expect(count(client, suffix: "/usage") == 2)
    }

    @Test func windowsListedOnlyUnderLimitsAreUsage() async throws {
        var routes = try routes(overage: false)
        routes["/usage"] = .ok(json: #"{"five_hour":null,"seven_day":null,"limits":[{"kind":"session","percent":3}]}"#)
        let client = FakeClaudeWebRequester(routes: routes)
        let service = AnthropicUsageService(web: client)

        let snapshot = try await service.fetchSubscription()

        #expect(snapshot.usage.limits.map(\.kind) == ["session"])
        #expect(count(client, suffix: "/usage") == 1)
    }

    @Test func anUnreadableResetUnderLimitsIsADecodingFailure() async throws {
        var routes = try routes(overage: false)
        routes["/usage"] = .ok(json: #"{"limits":[{"kind":"session","percent":3,"resets_at":"next tuesday"}]}"#)
        let client = FakeClaudeWebRequester(routes: routes)
        let service = AnthropicUsageService(web: client)

        await #expect(throws: FetchError.decoding) {
            try await service.fetchSubscription()
        }
    }

    @Test func serverErrorOnUsageIsNotRetried() async throws {
        var routes = try routes(overage: false)
        routes["/usage"] = .status(500)
        let client = FakeClaudeWebRequester(routes: routes)
        let service = AnthropicUsageService(web: client)

        await #expect(throws: FetchError.httpStatus(500)) {
            try await service.fetchSubscription()
        }

        #expect(count(client, suffix: "/usage") == 1)
        #expect(count(client, suffix: "/organizations") == 1)
    }

    @Test func overageFailuresDoNotFailTheReport() async throws {
        var routes = try routes(overage: false)
        routes["/overage_spend_limit"] = .status(403, headers: ["Content-Type": "application/json"])
        routes["/overage_credit_grant"] = .status(403, headers: ["Content-Type": "application/json"])
        let service = AnthropicUsageService(web: FakeClaudeWebRequester(routes: routes))

        let snapshot = try await service.fetchSubscription()

        #expect(snapshot.spendLimit == nil)
        #expect(snapshot.creditGrant == nil)
        #expect(snapshot.usage.fiveHour?.utilization == 30)
    }

    @Test func overageDecodingAndNotFoundFailuresYieldNilIndependently() async throws {
        var routes = try routes()
        routes["/overage_spend_limit"] = .ok(json: "{\"unexpected\": true}")
        routes["/overage_credit_grant"] = .status(404)
        let client = FakeClaudeWebRequester(routes: routes)
        let service = AnthropicUsageService(web: client)

        let snapshot = try await service.fetchSubscription()

        #expect(snapshot.spendLimit == nil)
        #expect(snapshot.creditGrant == nil)
        // Overage failures never clear the cache or retry.
        #expect(count(client, suffix: "/organizations") == 1)
        #expect(count(client, suffix: "/usage") == 1)
    }

    @Test func oneOverageFailureKeepsTheOther() async throws {
        var routes = try routes()
        routes["/overage_spend_limit"] = .status(500)
        let service = AnthropicUsageService(web: FakeClaudeWebRequester(routes: routes))

        let snapshot = try await service.fetchSubscription()

        #expect(snapshot.spendLimit == nil)
        #expect(snapshot.creditGrant?.granted == false)
    }

    @Test func htmlChallengeIsReportedAsChallenge() async throws {
        var routes = try routes()
        routes["/organizations"] = .status(403, headers: ["Content-Type": "text/html; charset=utf-8"])
        let service = AnthropicUsageService(web: FakeClaudeWebRequester(routes: routes))

        await #expect(throws: FetchError.challenge) {
            try await service.fetchSubscription()
        }
    }

    @Test func unauthorizedUsageIsExpired() async throws {
        var routes = try routes()
        routes["/usage"] = .status(401)
        let service = AnthropicUsageService(web: FakeClaudeWebRequester(routes: routes))

        await #expect(throws: FetchError.unauthorized) {
            try await service.fetchSubscription()
        }
    }

    @Test func unauthorizedOrganizationsIsNotRetried() async throws {
        var routes = try routes()
        routes["/organizations"] = .status(401)
        let client = FakeClaudeWebRequester(routes: routes)
        let service = AnthropicUsageService(web: client)

        await #expect(throws: FetchError.unauthorized) {
            try await service.fetchSubscription()
        }

        #expect(count(client, suffix: "/organizations") == 1)
    }

    private static let twoOrganizations = """
    [{"uuid":"org-a","name":"Personal","capabilities":["chat","claude_pro"],"rate_limit_tier":"default_claude_pro"},
     {"uuid":"org-b","name":"Team","capabilities":["chat","claude_max"],"rate_limit_tier":"default_claude_max_20x"}]
    """

    @Test func chosenOrganizationIsUsedAndNamesThePlan() async throws {
        var routes = try routes(overage: false)
        routes["/organizations"] = .ok(json: Self.twoOrganizations)
        routes["/org-b/usage"] = .ok(json: try fixture("anthropic-usage"))
        let client = FakeClaudeWebRequester(routes: routes)
        let service = AnthropicUsageService(web: client)

        let snapshot = try await service.fetchSubscription(organizationID: "org-b")

        #expect(count(client, suffix: "/org-b/usage") == 1)
        #expect(count(client, suffix: "/org-a/usage") == 0)
        #expect(snapshot.planName == "Ultra")
    }

    // MARK: Starting a session

    private func startRoutes(
        completion: [RecordingHTTPClient.Response] = [.ok(json: "")],
        delete: RecordingHTTPClient.Response = .status(204)
    ) throws -> FakeClaudeWebRequester {
        FakeClaudeWebRequester(sequences: [
            "/organizations": [.ok(json: try fixture("anthropic-organizations"))],
            "/chat_conversations": [.status(201)],
            "/completion": completion,
            // The conversation id is random, so only the catch-all can match the DELETE.
            "": [delete],
        ])
    }

    private func body(_ request: ClaudeWebRequest) throws -> [String: String] {
        let data = try #require(request.body)

        return try #require(JSONSerialization.jsonObject(with: data) as? [String: String])
    }

    private func startRequests(_ client: FakeClaudeWebRequester) -> [ClaudeWebRequest] {
        client.requests.filter { $0.method != "GET" }
    }

    @Test func startingASessionCreatesSendsAndDeletesAConversation() async throws {
        let client = try startRoutes()
        let service = AnthropicUsageService(web: client)

        try await service.startSession(organizationID: nil, model: "test-model")

        let requests = startRequests(client)
        #expect(requests.map(\.method) == ["POST", "POST", "DELETE"])
        let org = "3f1c2a9e-7b4d-4e8a-9c61-0d2f5b8a7e14"
        let base = "organizations/\(org)/chat_conversations"

        let create = try body(requests[0])
        let conversation = try #require(create["uuid"])
        #expect(conversation == conversation.lowercased())
        #expect(UUID(uuidString: conversation) != nil)
        #expect(create == ["uuid": conversation, "name": ""])
        #expect(requests[0].path == base)
        #expect(requests[1].path == "\(base)/\(conversation)/completion")
        #expect(requests[2].path == "\(base)/\(conversation)")
        #expect(try body(requests[1]) == [
            "prompt": "ping", "model": "test-model", "timezone": TimeZone.current.identifier,
        ])
        #expect(requests[2].body == nil)

        for request in requests {
            #expect(request.accept == (request.path.hasSuffix("/completion") ? "text/event-stream" : "application/json"))
        }
        #expect(requests[1].accept == "text/event-stream")
    }

    @Test func aFailedDeleteStillCountsAsStarted() async throws {
        let client = try startRoutes(delete: .status(500))
        let service = AnthropicUsageService(web: client)

        try await service.startSession(organizationID: nil, model: "test-model")

        #expect(startRequests(client).map(\.method) == ["POST", "POST", "DELETE"])
    }

    @Test func aFailedCompletionThrowsAndStillDeletes() async throws {
        let client = try startRoutes(completion: [.status(403, headers: ["Content-Type": "application/json"])])
        let service = AnthropicUsageService(web: client)

        await #expect(throws: FetchError.unauthorized) {
            try await service.startSession(organizationID: nil, model: "test-model")
        }

        #expect(startRequests(client).map(\.method) == ["POST", "POST", "DELETE"])
    }

    /// A cancelled start must not leave empty chats piling up.
    @Test func aCancelledCompletionStillDeletesTheConversation() async throws {
        let client = try startRoutes()
        client.heldSuffix = "/completion"
        let service = AnthropicUsageService(web: client)

        let start = Task { try await service.startSession(organizationID: nil, model: "test-model") }
        for _ in 0..<200 where !client.isHolding {
            await Task.yield()
        }
        #expect(client.isHolding)
        start.cancel()
        client.gate.resume()

        await #expect(throws: CancellationError.self) { try await start.value }
        let sent = client.sent.filter { $0.method != "GET" }
        #expect(sent.map(\.method) == ["POST", "DELETE"])
    }

    @Test(arguments: [400, 404])
    func aRefusedModelRetriesOnceWithoutIt(status: Int) async throws {
        let client = try startRoutes(completion: [.status(status), .ok(json: "")])
        let service = AnthropicUsageService(web: client)

        try await service.startSession(organizationID: nil, model: "test-model")

        let completions = client.requests.filter { $0.path.hasSuffix("/completion") }
        #expect(completions.count == 2)
        #expect(try body(completions[0])["model"] == "test-model")
        #expect(try body(completions[1])["model"] == nil)
        #expect(try body(completions[1])["prompt"] == "ping")
        #expect(startRequests(client).last?.method == "DELETE")
    }

    @Test func aRefusedRetryThrowsItsError() async throws {
        let client = try startRoutes(completion: [.status(400), .status(500)])
        let service = AnthropicUsageService(web: client)

        await #expect(throws: FetchError.httpStatus(500)) {
            try await service.startSession(organizationID: nil, model: "test-model")
        }
    }

    @Test func severalOrganizationsAndNoChoiceThrowsNeedsOrganization() async throws {
        var routes = try routes()
        routes["/organizations"] = .ok(json: Self.twoOrganizations)
        let service = AnthropicUsageService(web: FakeClaudeWebRequester(routes: routes))

        await #expect(throws: FetchError.needsOrganizationChoice) {
            try await service.startSession(organizationID: nil, model: "test-model")
        }
    }

    @Test func severalOrganizationsAndNoChoiceNeedAChoiceWithoutFetchingUsage() async throws {
        var routes = try routes()
        routes["/organizations"] = .ok(json: Self.twoOrganizations)
        let client = FakeClaudeWebRequester(routes: routes)
        let service = AnthropicUsageService(web: client)

        await #expect(throws: FetchError.needsOrganizationChoice) {
            try await service.fetchSubscription(organizationID: nil)
        }

        #expect(count(client, suffix: "/usage") == 0)
        #expect(count(client, suffix: "/overage_spend_limit") == 0)
        #expect(service.organizations().map(\.uuid) == ["org-a", "org-b"])
    }

    @Test func aChoiceNoLongerListedNeedsANewOne() async throws {
        var routes = try routes()
        routes["/organizations"] = .ok(json: Self.twoOrganizations)
        let client = FakeClaudeWebRequester(routes: routes)
        let service = AnthropicUsageService(web: client)

        await #expect(throws: FetchError.needsOrganizationChoice) {
            try await service.fetchSubscription(organizationID: "gone")
        }

        #expect(count(client, suffix: "/usage") == 0)
    }

    @Test func aLoneOrganizationIsUsedWhateverTheStoredChoice() async throws {
        let client = FakeClaudeWebRequester(routes: try routes())
        let service = AnthropicUsageService(web: client)

        let snapshot = try await service.fetchSubscription(organizationID: "gone")

        #expect(count(client, suffix: "/3f1c2a9e-7b4d-4e8a-9c61-0d2f5b8a7e14/usage") == 1)
        #expect(snapshot.planName == "Max")
    }

    @Test func needingAChoiceListsTheOrganizationsAgainNextTime() async throws {
        var routes = try routes(overage: false)
        routes["/organizations"] = .ok(json: Self.twoOrganizations)
        routes["/org-a/usage"] = .ok(json: try fixture("anthropic-usage"))
        let client = FakeClaudeWebRequester(routes: routes)
        let service = AnthropicUsageService(web: client)

        await #expect(throws: FetchError.needsOrganizationChoice) {
            try await service.fetchSubscription(organizationID: nil)
        }
        let snapshot = try await service.fetchSubscription(organizationID: "org-a")
        _ = try await service.fetchSubscription(organizationID: "org-a")

        #expect(count(client, suffix: "/organizations") == 2)
        #expect(count(client, suffix: "/org-a/usage") == 2)
        #expect(snapshot.planName == "Pro")
    }

    @Test func aChosenOrganizationThatDisappearsNeedsANewChoice() async throws {
        let client = switchingOrganizations(
            [
                #"[{"uuid":"old-org"},{"uuid":"other-org"}]"#,
                #"[{"uuid":"other-org"},{"uuid":"3f1c2a9e-7b4d-4e8a-9c61-0d2f5b8a7e14"}]"#,
            ],
            usage: try fixture("anthropic-usage")
        )
        let service = AnthropicUsageService(web: client)

        await #expect(throws: FetchError.needsOrganizationChoice) {
            try await service.fetchSubscription(organizationID: "old-org")
        }

        #expect(client.requests.map(\.path).filter { $0.hasSuffix("/usage") } == ["organizations/old-org/usage"])
        #expect(service.organizations().map(\.uuid) == ["other-org", "3f1c2a9e-7b4d-4e8a-9c61-0d2f5b8a7e14"])
    }

    @Test func malformedOrganizationElementsAreSkipped() async throws {
        var routes = try routes(overage: false)
        routes["/organizations"] = .ok(json: """
        [{"name":"no uuid","capabilities":["chat"]}, "garbage", {"uuid":7},
         {"uuid":"good-org","capabilities":["chat"]}]
        """)
        routes["/good-org/usage"] = .ok(json: try fixture("anthropic-usage"))
        let client = FakeClaudeWebRequester(routes: routes)
        let service = AnthropicUsageService(web: client)

        _ = try await service.fetchSubscription()

        #expect(count(client, suffix: "/good-org/usage") == 1)
    }

    @Test(arguments: [
        #"{"five_hour":{"utilization":3,"resets_at":"soon"},"seven_day":{"utilization":1,"resets_at":null}}"#,
        #"{"five_hour":{"utilization":3,"resets_at":null},"seven_day":{"utilization":1,"resets_at":"soon"}}"#,
    ])
    func anUnreadableSessionResetIsADecodingError(json: String) async throws {
        var routes = try routes(overage: false)
        routes["/usage"] = .ok(json: json)
        let service = AnthropicUsageService(web: FakeClaudeWebRequester(routes: routes))

        await #expect(throws: FetchError.decoding) {
            try await service.fetchSubscription()
        }
    }

    @Test func emptyOrganizationListIsAFailure() async throws {
        var routes = try routes()
        routes["/organizations"] = .ok(json: "[]")
        let client = FakeClaudeWebRequester(routes: routes)
        let service = AnthropicUsageService(web: client)

        await #expect(throws: FetchError.decoding) {
            try await service.fetchSubscription()
        }

        #expect(count(client, suffix: "/usage") == 0)
    }

    @Test(arguments: ["/organizations", "/usage", "/overage_spend_limit", "/overage_credit_grant"])
    func cancellationPropagatesFromAnyRequestWithoutRetry(failingSuffix: String) async throws {
        let client = FakeClaudeWebRequester(routes: try routes())
        client.failures[failingSuffix] = CancellationError()
        let service = AnthropicUsageService(web: client)

        await #expect(throws: CancellationError.self) {
            try await service.fetchSubscription()
        }

        #expect(count(client, suffix: "/organizations") <= 1)
        #expect(count(client, suffix: "/usage") <= 1)
    }
}

/// Serves a different organization list per `/organizations` call; only the
/// organization with uuid `3f1c...` has a working `/usage`.
@MainActor
private func switchingOrganizations(_ organizations: [String], usage: String) -> FakeClaudeWebRequester {
    FakeClaudeWebRequester(sequences: [
        "/organizations": organizations.map { .ok(json: $0) },
        "/3f1c2a9e-7b4d-4e8a-9c61-0d2f5b8a7e14/usage": [.ok(json: usage)],
    ])
}

@MainActor
struct RoutingHTTPClientTests {
    private func status(_ client: RoutingHTTPClient, _ url: String) async throws -> Int {
        let (_, response) = try await client.data(for: URLRequest(url: URL(string: url)!))

        return (response as! HTTPURLResponse).statusCode
    }

    @Test func longestSuffixWinsQueriesMatchAndUnmatchedIs404() async throws {
        let client = RoutingHTTPClient(routes: [
            "/cost_report": .status(500),
            "?limit=31": .status(401),
            "page=p2": .status(204),
        ])

        #expect(try await status(client, "https://x.test/v1/cost_report") == 500)
        #expect(try await status(client, "https://x.test/v1/cost_report?limit=31&page=p2") == 204)
        #expect(try await status(client, "https://x.test/v1/cost_report?limit=31") == 401)
        #expect(try await status(client, "https://x.test/v1/other") == 404)
        #expect(client.requests.count == 4)
    }
}
