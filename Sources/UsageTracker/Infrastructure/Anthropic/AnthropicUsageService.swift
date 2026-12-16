import Foundation
import os

@MainActor
protocol AnthropicUsageFetching {
    /// What the last listing found; empty before the first one and after `forgetOrganizations()`.
    func organizations() -> [AnthropicOrganizationsResponse.Organization]
    /// Forgets the listing, for a sign-out or an account change.
    func forgetOrganizations()
    /// `organizationID` is the user's choice. A lone organization is used
    /// whatever it is; with several, one of them must be chosen, or this
    /// throws `FetchError.needsOrganizationChoice` without fetching usage.
    func fetchSubscription(organizationID: String?) async throws -> AnthropicSubscriptionSnapshot
    /// Opens the 5-hour session by creating a conversation, sending one
    /// message and deleting it again. Resolves the organization like
    /// `fetchSubscription` does.
    func startSession(organizationID: String?, model: String) async throws
}

final class AnthropicUsageService: AnthropicUsageFetching {
    private static let baseURL = "https://claude.ai/api"

    private struct Organization {
        let uuid: String
        let planName: String?
    }

    private let web: ClaudeWebRequesting
    private var listedOrganizations: [AnthropicOrganizationsResponse.Organization] = []
    /// False when the listing may be out of date, so the next fetch lists again.
    private var listingIsCurrent = false

    init(web: ClaudeWebRequesting) {
        self.web = web
    }

    func organizations() -> [AnthropicOrganizationsResponse.Organization] {
        listedOrganizations
    }

    func forgetOrganizations() {
        listedOrganizations = []
        listingIsCurrent = false
    }

    func fetchSubscription(
        organizationID: String? = nil
    ) async throws -> AnthropicSubscriptionSnapshot {
        var organization = try await resolveOrganization(organizationID: organizationID)
        let usage: AnthropicUsageResponse

        do {
            usage = try await fetchUsage(organization: organization)
        } catch let error as FetchError where Self.isStaleOrganization(error) {
            // The listed organization may be gone; list them once more.
            listingIsCurrent = false
            organization = try await resolveOrganization(organizationID: organizationID)
            usage = try await fetchUsage(organization: organization)
        }

        // Accounts without extra usage answer these with 403 or 404; that is not an error.
        let spendLimit = try await fetchOptional(
            AnthropicOverageSpendLimit.self,
            path: "organizations/\(organization.uuid)/overage_spend_limit"
        )
        let creditGrant = try await fetchOptional(
            AnthropicOverageCreditGrant.self,
            path: "organizations/\(organization.uuid)/overage_credit_grant"
        )

        return AnthropicSubscriptionSnapshot(
            usage: usage,
            planName: organization.planName,
            spendLimit: spendLimit,
            creditGrant: creditGrant
        )
    }

    func startSession(organizationID: String?, model: String) async throws {
        let organization = try await resolveOrganization(organizationID: organizationID)
        let conversations = "organizations/\(organization.uuid)/chat_conversations"
        let conversation = UUID().uuidString.lowercased()

        _ = try await send(Self.jsonRequest(path: conversations, method: "POST", body: ["uuid": conversation, "name": ""]))

        // Whatever happens to the message, the empty chat must not stay behind.
        do {
            try await sendPing(path: "\(conversations)/\(conversation)/completion", model: model)
        } catch {
            await deleteConversation(path: "\(conversations)/\(conversation)")
            throw error
        }
        await deleteConversation(path: "\(conversations)/\(conversation)")
    }

    /// Retries once without the model on a 400 or 404, which is how the
    /// web endpoint answers a model the plan does not offer.
    private func sendPing(path: String, model: String) async throws {
        func completion(model: String?) -> ClaudeWebRequest {
            var body = ["prompt": "ping", "timezone": TimeZone.current.identifier]
            body["model"] = model

            return Self.jsonRequest(path: path, method: "POST", body: body, accept: "text/event-stream")
        }

        do {
            _ = try await send(completion(model: model))
        } catch FetchError.httpStatus(let code) where code == 400 || code == 404 {
            Log.http.info("completion refused the model with http \(code, privacy: .public); retrying without it")
            _ = try await send(completion(model: nil))
        }
    }

    /// A failure only leaves an empty chat behind, so it never fails the start.
    /// Sent from a task of its own, which a cancelled start does not cancel:
    /// otherwise every cancelled start would leave an empty chat behind.
    private func deleteConversation(path: String) async {
        let request = Self.jsonRequest(path: path, method: "DELETE", body: nil)
        await Task {
            do {
                _ = try await send(request)
            } catch let FetchError.httpStatus(code) {
                Log.http.notice("DELETE conversation failed: http \(code, privacy: .public)")
            } catch {
                Log.http.notice("DELETE conversation failed")
            }
        }.value
    }

    private static func isStaleOrganization(_ error: FetchError) -> Bool {
        switch error {
        case .unauthorized, .httpStatus(404), .decoding:
            true
        default:
            false
        }
    }

    /// Lists the organizations once per listing, then takes the chosen
    /// one, or the only one.
    private func resolveOrganization(organizationID: String?) async throws -> Organization {
        if !listingIsCurrent {
            let data = try await send(Self.get("organizations"))
            let response = try HTTPResponseHandler.decode(AnthropicOrganizationsResponse.self, from: data)
            listedOrganizations = response.organizations
            listingIsCurrent = true
        }

        // A session with no organization has nothing to report.
        guard !listedOrganizations.isEmpty else {
            listingIsCurrent = false
            Log.http.error("organizations response lists no usable organization")
            throw FetchError.decoding
        }

        let chosen = listedOrganizations.first { $0.uuid == organizationID }
            ?? (listedOrganizations.count == 1 ? listedOrganizations[0] : nil)

        guard let chosen else {
            // Listed again next time, so a manual refresh sees a membership change.
            listingIsCurrent = false
            let count = listedOrganizations.count
            Log.http.info("\(count, privacy: .public) organizations and none chosen; waiting for a choice")
            throw FetchError.needsOrganizationChoice
        }

        return Organization(uuid: chosen.uuid, planName: chosen.planName)
    }

    private func fetchUsage(organization: Organization) async throws -> AnthropicUsageResponse {
        let data = try await send(Self.get("organizations/\(organization.uuid)/usage"))

        // The default decoder would silently drop every resets_at.
        let usage: AnthropicUsageResponse
        do {
            usage = try AnthropicUsageResponse.decoder().decode(AnthropicUsageResponse.self, from: data)
        } catch {
            HTTPResponseHandler.logDecodingFailure(error, decoding: AnthropicUsageResponse.self)
            throw FetchError.decoding
        }

        // A response with neither window is a shape change, not an idle account.
        guard usage.sessionWindow != nil || usage.weeklyWindow != nil else {
            Log.http.error("usage response has neither the 5-hour nor the weekly window")
            throw FetchError.decoding
        }

        // An unreadable reset would read as a closed session, which auto-start acts on.
        if usage.sessionWindow?.hasUnreadableReset == true || usage.weeklyWindow?.hasUnreadableReset == true {
            Log.http.error("usage response has an unreadable reset time")
            throw FetchError.decoding
        }

        return usage
    }

    /// Nil on any failure except cancellation.
    private func fetchOptional<T: Decodable>(_ type: T.Type, path: String) async throws -> T? {
        do {
            let data = try await send(Self.get(path))

            return try HTTPResponseHandler.decode(type, from: data, optional: true)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return nil
        }
    }

    private static func get(_ path: String) -> ClaudeWebRequest {
        ClaudeWebRequest(path: path, method: "GET", body: nil, accept: "application/json")
    }

    private static func jsonRequest(
        path: String,
        method: String,
        body: [String: String]?,
        accept: String = "application/json"
    ) -> ClaudeWebRequest {
        ClaudeWebRequest(
            path: path,
            method: method,
            body: body.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) },
            accept: accept
        )
    }

    private func send(_ request: ClaudeWebRequest) async throws -> Data {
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
}
