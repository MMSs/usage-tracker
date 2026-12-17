import Foundation
import Testing
import WebKit
@testable import UsageTracker

@MainActor
struct WebSessionTests {
    @Test func fetchScriptUsesRelativeApiPathAndIncludesCredentials() {
        let script = WebSession.fetchScript(apiPrefix: WebSite.claude.apiPrefix)

        #expect(script.contains("\"/api/\" + path"))
        #expect(script.contains("credentials: \"include\""))
        #expect(!script.localizedCaseInsensitiveContains("User-Agent"))
    }

    @Test func requestWaitsForInitialLoad() async throws {
        let (loadFinished, finishLoad) = AsyncStream<Void>.makeStream()
        var evaluated: [[String: Any]] = []
        let session = WebSession(
            site: .claude,
            dataStore: .nonPersistent(),
            loadFinished: loadFinished,
            evaluate: { _, arguments in
                evaluated.append(arguments)
                return [
                    "status": 200,
                    "contentType": "application/json",
                    "retryAfter": NSNull(),
                    "body": Data("{}".utf8).base64EncodedString(),
                ] as [String: Any]
            },
            isOnline: { true }
        )
        let request = WebRequest(path: "organizations", method: "GET", body: nil, accept: "application/json")

        let task = Task { try await session.send(request) }
        for _ in 0..<5 { await Task.yield() }
        #expect(evaluated.isEmpty)

        finishLoad.yield()
        let response = try await task.value

        #expect(evaluated.count == 1)
        #expect(evaluated.first?["path"] as? String == "organizations")
        #expect(evaluated.first?["body"] is NSNull)
        #expect(response.status == 200)
        #expect(response.data == Data("{}".utf8))
    }

    @Test func networkFailureIsOfflineWhenReachabilitySaysSo() async {
        let session = Self.failingSession(isOnline: false)
        await #expect(throws: FetchError.offline) {
            try await session.send(WebRequest(path: "x", method: "GET", body: nil, accept: "*/*"))
        }
    }

    @Test func networkFailureIsTransportWhenOnline() async {
        let session = Self.failingSession(isOnline: true)
        await #expect(throws: FetchError.transport) {
            try await session.send(WebRequest(path: "x", method: "GET", body: nil, accept: "*/*"))
        }
    }

    @Test func errorStatusIsReturnedWithRetryAfterForTheCallerToCheck() async throws {
        let (loadFinished, finishLoad) = AsyncStream<Void>.makeStream()
        finishLoad.yield()
        let session = WebSession(
            site: .claude,
            dataStore: .nonPersistent(),
            loadFinished: loadFinished,
            evaluate: { _, _ in
                ["status": 429, "contentType": NSNull(), "retryAfter": "120", "body": ""] as [String: Any]
            },
            isOnline: { true }
        )

        let response = try await session.send(WebRequest(path: "x", method: "GET", body: nil, accept: "*/*"))

        #expect(response.status == 429)
        #expect(response.retryAfter == "120")
        #expect(response.contentType == nil)
    }

    @Test func stalledLoadTimesOutAsTransport() async {
        let session = Self.neverLoadingSession(timeout: .milliseconds(50))
        await #expect(throws: FetchError.transport) {
            try await session.send(WebRequest(path: "x", method: "GET", body: nil, accept: "*/*"))
        }
    }

    @Test func stalledLoadIsRestartedAfterTimeout() async {
        let session = Self.neverLoadingSession(timeout: .milliseconds(50))
        let request = WebRequest(path: "x", method: "GET", body: nil, accept: "*/*")

        _ = try? await session.send(request)
        #expect(session.loadRestarts == 1)
        _ = try? await session.send(request)
        #expect(session.loadRestarts == 2)
    }

    @Test func cancellingAWaitingRequestThrowsCancellation() async {
        let session = Self.neverLoadingSession(timeout: .seconds(60))
        let task = Task {
            try await session.send(WebRequest(path: "x", method: "GET", body: nil, accept: "*/*"))
        }
        for _ in 0..<5 { await Task.yield() }
        task.cancel()

        await #expect(throws: CancellationError.self) {
            try await task.value
        }
    }

    private static func neverLoadingSession(timeout: Duration) -> WebSession {
        let (loadFinished, _) = AsyncStream<Void>.makeStream()
        return WebSession(
            site: .claude,
            dataStore: .nonPersistent(),
            loadFinished: loadFinished,
            evaluate: { _, _ in
                Issue.record("evaluated before the page loaded")
                return nil
            },
            isOnline: { true },
            loadTimeout: timeout
        )
    }

    private static func failingSession(isOnline: Bool) -> WebSession {
        let (loadFinished, finishLoad) = AsyncStream<Void>.makeStream()
        finishLoad.yield()
        return WebSession(
            site: .claude,
            dataStore: .nonPersistent(),
            loadFinished: loadFinished,
            evaluate: { _, _ in ["networkError": "TypeError: Load failed"] as [String: Any] },
            isOnline: { isOnline }
        )
    }
}

@MainActor
struct WebSessionSignInStateTests {
    @Test func theFirstReadIsReportedAsKnownAndLaterOnesAsChanges() {
        let session = WebSession(site: .claude, dataStore: .nonPersistent(), loadFinished: nil, evaluate: { _, _ in nil }, isOnline: { true })
        var known: [Bool] = []
        var changes: [Bool] = []
        session.onSignInKnown = { known.append($0) }
        session.onSignInChange = { changes.append($0) }
        #expect(session.signInState == nil)

        session.updateSignIn(false)
        #expect(session.signInState == false)
        session.updateSignIn(false)
        session.updateSignIn(true)
        session.updateSignIn(false)

        #expect(known == [false])
        #expect(changes == [true, false])
    }
}

@MainActor
struct WebSiteTests {
    @Test func signOutRemovesOnlyThatSitesRecords() {
        let records = ["claude.ai", "www.claude.ai", "cursor.com", "cursor.sh", "chatgpt.com", "auth.openai.com", "google.com", "notclaude.ai"]

        #expect(WebSite.claude.ownedRecordNames(records) == ["claude.ai", "www.claude.ai"])
        #expect(WebSite.cursor.ownedRecordNames(records) == ["cursor.com", "cursor.sh"])
        #expect(WebSite.chatGPT.ownedRecordNames(records) == ["chatgpt.com", "auth.openai.com"])
    }

    @Test func signInCookieMatchesNameOrPrefixOnTheSitesDomains() {
        #expect(WebSite.claude.isSignInCookie(name: "sessionKey", domain: ".claude.ai"))
        #expect(!WebSite.claude.isSignInCookie(name: "sessionKey", domain: "cursor.com"))
        #expect(!WebSite.claude.isSignInCookie(name: "sessionKeyX", domain: "claude.ai"))
        #expect(WebSite.chatGPT.isSignInCookie(name: "__Secure-next-auth.session-token.0", domain: ".chatgpt.com"))
        #expect(WebSite.cursor.isSignInCookie(name: "WorkosCursorSessionToken", domain: "cursor.com"))
    }

    @Test func fetchScriptUsesTheSitesApiPrefix() {
        #expect(WebSession.fetchScript(apiPrefix: WebSite.chatGPT.apiPrefix).contains("\"/backend-api/\" + path"))
    }

    @Test func bearerScriptKeepsTokenInsideJS() throws {
        let script = WebSession.fetchScript(apiPrefix: WebSite.chatGPT.apiPrefix, bearer: true)

        #expect(script.contains("fetch(\"/api/auth/session\""))
        #expect(script.contains("headers[\"authorization\"] = \"Bearer \" + sessionJSON.accessToken"))
        #expect(script.contains("headers[\"chatgpt-account-id\"] = sessionJSON.account.id"))
        #expect(script.contains("return { status: 401, contentType: null, retryAfter: null, body: \"\" };"))
        // A session page that is not JSON keeps its status, so it decodes as an error, not a sign-out.
        #expect(script.contains("sessionJSON = await session.json();\n} catch (error) {\n    return {\n        status: session.status,"))
        // A failed session read keeps its status and headers, so a challenge is not a sign-out.
        #expect(script.contains("status: session.status,\n        contentType: session.headers.get(\"content-type\")"))

        // Every object the script returns carries only these keys.
        let returns = try Regex(#"return \{([^}]*)\}"#)
        let allowed: Set<String> = ["status", "contentType", "retryAfter", "body", "networkError"]
        let matches = script.matches(of: returns)
        #expect(!matches.isEmpty)
        for match in matches {
            let body = String(match.output[1].substring ?? "")
            let keys = body.matches(of: try Regex(#"(\w+)\s*:"#)).compactMap { $0.output[1].substring.map(String.init) }
            #expect(Set(keys).isSubset(of: allowed), "returned keys: \(keys)")
            #expect(!body.contains("accessToken"))
            #expect(!body.contains("sessionJSON"))
        }
    }

    @Test(arguments: [WebSite.claude, WebSite.cursor])
    func claudeAndCursorScriptsHaveNoBearerStep(site: WebSite) {
        #expect(!site.bearer)
        let script = WebSession.fetchScript(apiPrefix: site.apiPrefix, bearer: site.bearer)

        #expect(!script.contains("/api/auth/session"))
        #expect(!script.contains("authorization"))
    }

    @Test func chatGPTRequestsRunTheBearerScript() async throws {
        var scripts: [String] = []
        let session = WebSession(
            site: .chatGPT,
            dataStore: .nonPersistent(),
            loadFinished: AsyncStream { $0.yield() },
            evaluate: { script, _ in
                scripts.append(script)
                return [
                    "status": 200,
                    "contentType": "application/json",
                    "retryAfter": NSNull(),
                    "body": Data("{}".utf8).base64EncodedString(),
                ] as [String: Any]
            },
            isOnline: { true }
        )

        _ = try await session.send(WebRequest(path: "wham/usage", method: "GET", body: nil, accept: "application/json"))

        #expect(scripts == [WebSession.fetchScript(apiPrefix: "/backend-api/", bearer: true)])
    }
}
