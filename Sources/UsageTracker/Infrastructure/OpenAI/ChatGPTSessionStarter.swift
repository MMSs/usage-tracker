import Foundation

/// Runs a script in a freshly loaded page of the signed-in site.
@MainActor
protocol ChatGPTPageScripting: AnyObject {
    func run(script: String, at url: URL, timeout: Duration) async throws -> [String: Any]
}

/// A session-start failure with copy written for the user.
protocol SessionStartFailure: Error {
    var userMessage: String { get }
}

enum ChatGPTStartError: SessionStartFailure, Equatable {
    case pageChanged(element: String)
    case humanCheck
    case noReply
    case signedOut

    var userMessage: String {
        switch self {
        case .pageChanged:
            "Couldn't start a session: chatgpt.com changed. Usage Tracker needs an update."
        case .humanCheck:
            "Couldn't start a session: chatgpt.com wants to verify you're human. Open chatgpt.com, then try again."
        case .noReply:
            "Couldn't start a session: chatgpt.com didn't reply. Try again later."
        case .signedOut:
            "Couldn't start a session: sign in to ChatGPT again."
        }
    }
}

/// Remembers that a provider's auto-start is paused until the app updates.
@MainActor
protocol AutoStartPauseStoring: AnyObject {
    /// Counts a start that found the page changed; the second in a row pauses.
    func recordPageChanged(_ provider: Provider)
    /// Any other outcome, success included, ends the run of page changes.
    func recordOtherOutcome(_ provider: Provider)
    func isPaused(_ provider: Provider) -> Bool
}

/// Keeps the run of page changes under `autoStartPageChangedCount.<provider>`
/// and the paused version under `autoStartPausedForVersion.<provider>`. A
/// build made from source has no version, so it never pauses: nothing would
/// end the pause.
@MainActor
final class UserDefaultsAutoStartPauseStore: AutoStartPauseStoring {
    private let defaults: UserDefaults
    private let version: String?

    init(defaults: UserDefaults = .standard, version: String? = BuildInfo.main.version) {
        self.defaults = defaults
        self.version = version
    }

    /// Page changes in a row before auto-start pauses; one could be a page
    /// that was still loading.
    static let pauseAfter = 2

    static func key(for provider: Provider) -> String {
        "autoStartPausedForVersion.\(provider.rawValue)"
    }

    static func countKey(for provider: Provider) -> String {
        "autoStartPageChangedCount.\(provider.rawValue)"
    }

    /// The version the count was kept under; a count from another version is stale.
    static func countVersionKey(for provider: Provider) -> String {
        "autoStartPageChangedCountVersion.\(provider.rawValue)"
    }

    func recordPageChanged(_ provider: Provider) {
        let countedVersion = defaults.string(forKey: Self.countVersionKey(for: provider))
        let previous = countedVersion == version ? defaults.integer(forKey: Self.countKey(for: provider)) : 0
        let count = previous + 1
        defaults.set(count, forKey: Self.countKey(for: provider))
        defaults.set(version, forKey: Self.countVersionKey(for: provider))
        guard count >= Self.pauseAfter, let version else {
            return
        }
        defaults.set(version, forKey: Self.key(for: provider))
    }

    func recordOtherOutcome(_ provider: Provider) {
        defaults.removeObject(forKey: Self.countKey(for: provider))
        defaults.removeObject(forKey: Self.countVersionKey(for: provider))
    }

    func isPaused(_ provider: Provider) -> Bool {
        guard let version, let stored = defaults.string(forKey: Self.key(for: provider)) else {
            return false
        }
        return stored == version
    }
}

/// Opens the Codex 5-hour window by sending one message in a ChatGPT
/// Temporary chat, through the hidden signed-in chatgpt.com page. Never works
/// around a bot check: one fails the start.
@MainActor
final class ChatGPTSessionStarter {
    private let page: ChatGPTPageScripting
    private let pauses: AutoStartPauseStoring?

    init(page: ChatGPTPageScripting, pauses: AutoStartPauseStoring? = nil) {
        self.page = page
        self.pauses = pauses
    }

    func start() async throws {
        do {
            try await run()
        } catch ChatGPTStartError.pageChanged(let element) {
            // Twice in a row, the page changed under this version; only an update can fix it.
            pauses?.recordPageChanged(.openai)
            throw ChatGPTStartError.pageChanged(element: element)
        } catch {
            pauses?.recordOtherOutcome(.openai)
            throw error
        }
        pauses?.recordOtherOutcome(.openai)
    }

    private func run() async throws {
        let result = try await page.run(script: ChatGPTComposer.script, at: ChatGPTComposer.startURL, timeout: ChatGPTComposer.runTimeout)
        if result["ok"] as? Bool == true {
            return
        }

        switch result["error"] as? String {
        case "pageChanged":
            let reported = result["element"] as? String ?? ""
            let element = ChatGPTComposer.elementNames.contains(reported) ? reported : "unknown element"
            Log.refresh.error("chatgpt.com start: \(element, privacy: .public) not found")
            throw ChatGPTStartError.pageChanged(element: element)
        case "humanCheck":
            Log.refresh.notice("chatgpt.com start: human check shown")
            throw ChatGPTStartError.humanCheck
        case "noReply":
            throw ChatGPTStartError.noReply
        case "signedOut":
            throw ChatGPTStartError.signedOut
        case "inputFailed":
            // The composer took no text: not proof the page changed, so the generic failure.
            Log.refresh.error("chatgpt.com start: composer took no text")
            throw FetchError.invalidResponse
        default:
            throw FetchError.invalidResponse
        }
    }
}
