import AppKit
import Foundation
import Testing
@testable import UsageTracker

@MainActor
struct ChatGPTSessionStarterTests {
    private final class FakePage: ChatGPTPageScripting {
        var result: Result<[String: Any], Error>
        private(set) var scripts: [String] = []
        private(set) var urls: [URL] = []

        init(_ result: [String: Any]) {
            self.result = .success(result)
        }

        init(throwing error: Error) {
            result = .failure(error)
        }

        func run(script: String, at url: URL, timeout: Duration) async throws -> [String: Any] {
            scripts.append(script)
            urls.append(url)
            return try result.get()
        }
    }

    private final class StubUsage: OpenAIUsageFetching {
        private(set) var calls = 0
        let response = OpenAIUsageResponse(
            planType: "plus",
            primary: .init(usedPercent: 42, windowSeconds: 18000, resetAt: Date(timeIntervalSince1970: 1_792_810_000)),
            secondary: nil,
            additional: [],
            credits: nil
        )

        func fetchUsage() async throws -> OpenAIUsageResponse {
            calls += 1
            return response
        }
    }

    private func pauseStore(version: String?) -> (UserDefaultsAutoStartPauseStore, UserDefaults) {
        let defaults = UserDefaults(suiteName: "ChatGPTSessionStarterTests.\(UUID().uuidString)")!
        return (UserDefaultsAutoStartPauseStore(defaults: defaults, version: version), defaults)
    }

    private func startError(_ result: [String: Any]) async -> Error? {
        do {
            try await ChatGPTSessionStarter(page: FakePage(result)).start()
            return nil
        } catch {
            return error
        }
    }

    @Test func missingComposerIsPageChanged() async {
        let error = await startError(["error": "pageChanged", "element": "composer"])
        #expect(error as? ChatGPTStartError == .pageChanged(element: "composer"))
    }

    @Test func anUnknownMissingElementIsNotEchoed() async {
        let error = await startError(["error": "pageChanged", "element": "<script>"])
        #expect(error as? ChatGPTStartError == .pageChanged(element: "unknown element"))
    }

    @Test func humanCheckIsReported() async {
        let error = await startError(["error": "humanCheck"])
        #expect(error as? ChatGPTStartError == .humanCheck)
    }

    @Test func noReplyIsReported() async {
        let error = await startError(["error": "noReply"])
        #expect(error as? ChatGPTStartError == .noReply)
    }

    @Test func signedOutIsReported() async {
        let error = await startError(["error": "signedOut"])
        #expect(error as? ChatGPTStartError == .signedOut)
    }

    @Test func anUnreadableResultIsInvalid() async {
        let error = await startError(["something": "else"])
        #expect(error as? FetchError == .invalidResponse)
    }

    @Test func offlineStaysAFetchError() async {
        let starter = ChatGPTSessionStarter(page: FakePage(throwing: FetchError.offline))
        await #expect(throws: FetchError.offline) { try await starter.start() }
    }

    @Test func successfulStartReturns() async throws {
        let page = FakePage(["ok": true])
        try await ChatGPTSessionStarter(page: page).start()

        #expect(page.urls == [URL(string: "https://chatgpt.com/?temporary-chat=true")!])
        #expect(page.scripts.count == 1)
    }

    @Test func scriptUsesSelectorsFromComposerTable() {
        let script = ChatGPTComposer.script
        let selectors = ChatGPTComposer.composer + ChatGPTComposer.send + ChatGPTComposer.replyDone + ChatGPTComposer.humanCheck

        #expect(selectors.count == 8)
        for selector in selectors {
            #expect(script.contains("'\(selector)'"), "\(selector)")
        }
        #expect(script.contains(#"div[contenteditable="true"][aria-label^="Ask ChatGPT"]"#))
        #expect(script.contains("document.execCommand(\"insertText\", false, 'ping')"))
        #expect(script.contains("/api/auth/session"))
        #expect(script.contains("15000"))
        #expect(script.contains("60000"))
        #expect(!script.contains("requestAnimationFrame"))
    }

    @Test func pageChangedPausesAutoStartUntilNewVersion() async {
        let (pauses, defaults) = pauseStore(version: "1.3.0")
        let starter = ChatGPTSessionStarter(page: FakePage(["error": "pageChanged", "element": "send"]), pauses: pauses)

        // The first shows the message but does not pause.
        await #expect(throws: ChatGPTStartError.pageChanged(element: "send")) { try await starter.start() }
        #expect(!pauses.isPaused(.openai))
        #expect(defaults.integer(forKey: "autoStartPageChangedCount.openai") == 1)

        await #expect(throws: ChatGPTStartError.pageChanged(element: "send")) { try await starter.start() }

        #expect(defaults.string(forKey: "autoStartPausedForVersion.openai") == "1.3.0")
        #expect(pauses.isPaused(.openai))
        #expect(!pauses.isPaused(.anthropic))
        let updated = UserDefaultsAutoStartPauseStore(defaults: defaults, version: "1.3.1")
        #expect(!updated.isPaused(.openai))
    }

    @Test(arguments: [true, false])
    func anotherOutcomeBetweenPageChangesResetsTheCount(succeeds: Bool) async {
        let (pauses, defaults) = pauseStore(version: "1.3.0")
        let changed = FakePage(["error": "pageChanged", "element": "composer"])
        let other = FakePage(succeeds ? ["ok": true] : ["error": "noReply"])

        _ = try? await ChatGPTSessionStarter(page: changed, pauses: pauses).start()
        _ = try? await ChatGPTSessionStarter(page: other, pauses: pauses).start()
        #expect(defaults.object(forKey: "autoStartPageChangedCount.openai") == nil)
        _ = try? await ChatGPTSessionStarter(page: changed, pauses: pauses).start()

        #expect(!pauses.isPaused(.openai))
    }

    @Test func aCountFromAnOlderVersionDoesNotCarryOver() async {
        let (old, defaults) = pauseStore(version: "1.3.0")
        old.recordPageChanged(.openai)
        old.recordPageChanged(.openai)
        #expect(old.isPaused(.openai))

        let updated = UserDefaultsAutoStartPauseStore(defaults: defaults, version: "1.3.1")
        #expect(!updated.isPaused(.openai))
        let page = FakePage(["error": "pageChanged", "element": "composer"])
        _ = try? await ChatGPTSessionStarter(page: page, pauses: updated).start()

        #expect(!updated.isPaused(.openai))
        #expect(defaults.integer(forKey: "autoStartPageChangedCount.openai") == 1)
        updated.recordPageChanged(.openai)
        #expect(updated.isPaused(.openai))
    }

    @Test func theStartWindowStaysOutOfTheUsersWay() {
        let window = WebSession.makeOffscreenWindow(size: NSSize(width: 1024, height: 768))
        defer { window.close() }

        #expect(window.frame.size == NSSize(width: 1024, height: 768))
        #expect(!(NSScreen.screens.contains { $0.frame.intersects(window.frame) }))
        #expect(window.alphaValue == 0)
        #expect(window.ignoresMouseEvents)
        #expect(window.isExcludedFromWindowsMenu)
        #expect(window.collectionBehavior.isSuperset(of: [.transient, .ignoresCycle, .stationary]))
        #expect(!window.canBecomeKey)
        #expect(!window.canBecomeMain)
        #expect(!window.isReleasedWhenClosed)
    }

    @Test func aComposerThatTookNoTextIsAGenericFailure() async {
        let (pauses, _) = pauseStore(version: "1.3.0")
        for _ in 0..<2 {
            await #expect(throws: FetchError.invalidResponse) {
                try await ChatGPTSessionStarter(page: FakePage(["error": "inputFailed"]), pauses: pauses).start()
            }
        }
        #expect(!pauses.isPaused(.openai))
        #expect(ChatGPTComposer.script.contains("inputFailed"))
        #expect(ChatGPTComposer.script.contains("textContent"))
    }

    @Test func otherFailuresDoNotPauseAutoStart() async {
        let (pauses, _) = pauseStore(version: "1.3.0")
        for result: [String: Any] in [["error": "humanCheck"], ["error": "noReply"], ["error": "signedOut"]] {
            _ = try? await ChatGPTSessionStarter(page: FakePage(result), pauses: pauses).start()
        }

        #expect(!pauses.isPaused(.openai))
    }

    @Test func aBuildWithoutAVersionNeverPauses() {
        let (pauses, defaults) = pauseStore(version: nil)
        pauses.recordPageChanged(.openai)
        pauses.recordPageChanged(.openai)

        #expect(defaults.string(forKey: "autoStartPausedForVersion.openai") == nil)
        #expect(!pauses.isPaused(.openai))
    }

    @Test func startFailureDoesNotAffectUsageFetch() async throws {
        let usage = StubUsage()
        let starter = ChatGPTSessionStarter(page: FakePage(["error": "pageChanged", "element": "composer"]))
        let service = OpenAISubscriptionReportService(usage: usage, starter: starter)
        let today = Date(timeIntervalSince1970: 1_792_800_000)

        await #expect(throws: ChatGPTStartError.self) { try await service.startSession(credentials: [:]) }
        let report = try await service.fetchReport(credentials: [:], today: today)

        #expect(usage.calls == 1)
        #expect(report == OpenAIReportMapper.subscription(usage.response, now: today))
    }

    @Test func aFailedPageScriptLeavesWebRequestsWorking() async throws {
        let session = WebSession(
            site: .chatGPT,
            dataStore: .nonPersistent(),
            loadFinished: AsyncStream { $0.yield() },
            evaluate: { script, _ in
                if script == ChatGPTComposer.script {
                    throw URLError(.cannotConnectToHost)
                }
                return ["status": 200, "contentType": "application/json", "body": Data("{}".utf8).base64EncodedString()]
            },
            isOnline: { true }
        )

        await #expect(throws: FetchError.transport) {
            _ = try await session.run(script: ChatGPTComposer.script, at: ChatGPTComposer.startURL, timeout: .seconds(1))
        }
        let response = try await session.send(WebRequest(path: "/x", method: "GET", body: nil, accept: "application/json"))
        #expect(response.status == 200)
    }

    private func session(evaluate: @escaping WebSession.Evaluate) -> WebSession {
        WebSession(
            site: .chatGPT,
            dataStore: .nonPersistent(),
            loadFinished: AsyncStream { $0.yield() },
            evaluate: evaluate,
            isOnline: { true }
        )
    }

    @Test func aPageScriptThatNeverSettlesTimesOut() async {
        let session = session { _, _ in
            try await Task.sleep(for: .seconds(30))
            return ["ok": true]
        }
        let clock = ContinuousClock()
        let started = clock.now

        await #expect(throws: FetchError.transport) {
            _ = try await session.run(script: "", at: ChatGPTComposer.startURL, timeout: .milliseconds(50))
        }
        // Well under the 30 s script; WebKit setup alone can take seconds on CI.
        #expect(clock.now - started < .seconds(20))
    }

    @Test func aPageScriptThatIgnoresCancellationStillTimesOut() async {
        let session = session { _, _ in
            // Never settles, and never checks for cancellation.
            await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
            return nil
        }

        await #expect(throws: FetchError.transport) {
            _ = try await session.run(script: "", at: ChatGPTComposer.startURL, timeout: .milliseconds(50))
        }
    }

    @Test func aScriptExceptionIsAnInvalidResponse() async {
        let session = session { _, _ in throw FetchError.invalidResponse }

        await #expect(throws: FetchError.invalidResponse) {
            _ = try await session.run(script: "", at: ChatGPTComposer.startURL, timeout: .seconds(1))
        }
    }

    @Test func aPageScriptNetworkErrorIsOffline() async {
        let session = WebSession(
            site: .chatGPT,
            dataStore: .nonPersistent(),
            loadFinished: AsyncStream { $0.yield() },
            evaluate: { _, _ in ["networkError": "TypeError"] },
            isOnline: { false }
        )

        await #expect(throws: FetchError.offline) {
            _ = try await session.run(script: ChatGPTComposer.script, at: ChatGPTComposer.startURL, timeout: .seconds(1))
        }
    }

    @Test(arguments: [
        (ChatGPTStartError.pageChanged(element: "composer"), "Couldn't start a session: chatgpt.com changed. Usage Tracker needs an update."),
        (.humanCheck, "Couldn't start a session: chatgpt.com wants to verify you're human. Open chatgpt.com, then try again."),
        (.noReply, "Couldn't start a session: chatgpt.com didn't reply. Try again later."),
        (.signedOut, "Couldn't start a session: sign in to ChatGPT again."),
    ])
    func userMessage(error: ChatGPTStartError, message: String) {
        #expect(error.userMessage == message)
        #expect(!error.userMessage.contains("composer"))
    }
}
