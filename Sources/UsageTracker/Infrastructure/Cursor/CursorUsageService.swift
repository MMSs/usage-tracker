import Foundation

@MainActor
protocol UsageFetching {
    func fetchUsage() async throws -> CursorUsageResponse
}

@MainActor
protocol DailySpendFetching {
    func fetchDailySpend(periodStart: Date, periodEnd: Date) async throws -> DailySpendResponse
    /// When the user joined the team; nothing earlier can have data.
    func membershipStart() async throws -> Date?
    /// Forgets the team and user, for a sign-out or an account change.
    func forgetIdentity()
}

/// Reads cursor.com through the signed-in web session, which carries the
/// cookie itself.
final class CursorUsageService: UsageFetching, DailySpendFetching {
    private static let baseURL = "https://cursor.com/api"

    private let web: WebRequesting

    init(web: WebRequesting) {
        self.web = web
    }

    private var identity: Identity?

    func fetchUsage() async throws -> CursorUsageResponse {
        let data = try await send(WebRequest(path: "usage-summary", method: "GET", body: nil, accept: "application/json"))

        return try HTTPResponseHandler.decode(CursorUsageResponse.self, from: data, dates: .iso8601)
    }

    func forgetIdentity() {
        identity = nil
    }

    func membershipStart() async throws -> Date? {
        try await resolveIdentity().membershipStart
    }

    func fetchDailySpend(periodStart: Date, periodEnd: Date) async throws -> DailySpendResponse {
        let calendar = Calendar.current
        let startMs = CursorDayConversion.apiMilliseconds(forLocalDay: periodStart, calendar: calendar)
        let endMs = CursorDayConversion.apiMilliseconds(forLocalDay: periodEnd, calendar: calendar) - 1

        do {
            return try await requestDailySpend(startMs: startMs, endMs: endMs)
        } catch FetchError.httpStatus, FetchError.decoding {
            // Cached identifiers may be stale; resolve them once more.
            identity = nil
            return try await requestDailySpend(startMs: startMs, endMs: endMs)
        }
    }

    private func requestDailySpend(startMs: Int64, endMs: Int64) async throws -> DailySpendResponse {
        let ids = try await resolveIdentity()
        var body: [String: Any] = [
            "periodStartMs": startMs,
            "periodEndMs": endMs,
            "groupBy": 1,
            "spendType": 2,
        ]
        // Personal accounts have no team; the endpoint scopes to the caller.
        if let team = ids.team {
            body["teamId"] = team.teamId
            body["userId"] = team.userId
        }
        let data = try await send(post("get-daily-spend-by-category", body: body))

        return try decode(DailySpendResponse.self, from: data)
    }

    private func resolveIdentity() async throws -> Identity {
        if let identity {
            return identity
        }

        let organizations = try decode(
            OrganizationsResponse.self,
            from: try await send(post("get-user-organizations", body: [:]))
        )

        guard let firstTeam = organizations.organizations?.first?.teams?.first else {
            let personal = Identity(team: nil, membershipStart: nil)
            identity = personal

            return personal
        }

        let teamId = firstTeam.teamId

        let team = try decode(
            TeamResponse.self,
            from: try await send(post("team", body: ["teamId": teamId]))
        )
        let resolved = Identity(
            team: .init(teamId: teamId, userId: team.userId),
            membershipStart: firstTeam.teamOrganizationMembershipCreatedAtMs
                .flatMap(Double.init)
                .map { Date(timeIntervalSince1970: $0 / 1000) }
        )
        identity = resolved

        return resolved
    }

    private func post(_ path: String, body: [String: Any]) throws -> WebRequest {
        WebRequest(
            path: "dashboard/\(path)",
            method: "POST",
            body: try JSONSerialization.data(withJSONObject: body),
            accept: "application/json"
        )
    }

    private func send(_ request: WebRequest) async throws -> Data {
        let endpoint = LogFormat.endpoint(URL(string: "\(Self.baseURL)/\(request.path)"))
        let start = ContinuousClock.now
        let response = try await web.send(request)
        let milliseconds = Int((ContinuousClock.now - start) / .milliseconds(1))

        return try HTTPResponseHandler.check(
            status: response.status,
            contentType: response.contentType,
            data: response.data,
            method: request.method,
            endpoint: endpoint,
            retryAfter: response.retryAfter,
            milliseconds: milliseconds
        )
    }

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try HTTPResponseHandler.decode(type, from: data)
    }
}

private struct OrganizationsResponse: Decodable {
    struct Organization: Decodable {
        struct Team: Decodable {
            let teamId: Int
            let teamOrganizationMembershipCreatedAtMs: String?
        }

        let teams: [Team]?
    }

    let organizations: [Organization]?
}

private struct TeamResponse: Decodable {
    let userId: Int
}

private struct Identity {
    struct Team {
        let teamId: Int
        let userId: Int
    }

    /// Nil for personal accounts, which belong to no team.
    let team: Team?
    let membershipStart: Date?
}
