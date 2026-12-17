import Foundation

/// Where chatgpt.com's composer lives, and the script that sends the one
/// session-starting message through it. The only place its selectors live
/// (verified on chatgpt.com 2026-12-16); each has a fallback.
enum ChatGPTComposer {
    /// The message box; the Temporary chat page labels it "Ask ChatGPT, Temporary chat".
    static let composer = [#"div[contenteditable="true"][aria-label^="Ask ChatGPT"]"#, #"main div[contenteditable="true"]"#]
    static let send = [#"button[aria-label="Send"]"#, #"form button[type="submit"]"#]
    /// Action buttons only an assistant reply has; they appear once it is done.
    static let replyDone = [#"button[aria-label="Read aloud"]"#, #"button[aria-label="Feedback"]"#]
    static let humanCheck = [#"iframe[src*="challenges.cloudflare.com"]"#, #"[id*="turnstile"]"#]

    /// A Temporary chat, so the message stays out of the user's history.
    static let startURL = URL(string: "https://chatgpt.com/?temporary-chat=true")!
    static let message = "ping"
    static let elementWait: Duration = .seconds(15)
    static let replyTimeout: Duration = .seconds(60)
    /// The Swift backstop for the whole run; the script's own waits end first.
    static let runTimeout: Duration = .seconds(120)

    /// The element names a script may report missing; anything else is logged as unknown.
    static let elementNames: Set<String> = ["composer", "send"]

    /// Runs in the loaded `startURL` page. Returns `{ok: true}`, or
    /// `{error: "signedOut" | "humanCheck" | "noReply" | "inputFailed"}`, or
    /// `{error: "pageChanged", element}`, or `{networkError}`. A session read
    /// that fails or is not JSON is not a sign-out: the page decides.
    /// Waits poll with `setTimeout`, not animation frames, which an
    /// invisible off-screen page is not guaranteed to get.
    static var script: String {
        """
        const composerSelectors = \(literal(composer));
        const sendSelectors = \(literal(send));
        const replySelectors = \(literal(replyDone));
        const humanSelectors = \(literal(humanCheck));
        const find = (selectors) => {
            for (const selector of selectors) {
                const element = document.querySelector(selector);
                if (element) { return element; }
            }
            return null;
        };
        const humanCheck = () => find(humanSelectors) !== null;
        const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
        const waitFor = async (test, ms) => {
            const deadline = Date.now() + ms;
            while (Date.now() < deadline) {
                const found = test();
                if (found) { return found; }
                if (humanCheck()) { return null; }
                await sleep(250);
            }
            return test();
        };
        const missing = (element) => humanCheck() ? { error: "humanCheck" } : { error: "pageChanged", element: element };

        let session;
        try {
            session = await fetch("/api/auth/session", { credentials: "include", headers: { accept: "application/json" } });
        } catch (error) {
            return { networkError: String(error && error.name) };
        }
        if (session.ok) {
            let json;
            let isJSON = true;
            try { json = await session.json(); } catch (error) { isJSON = false; }
            if (isJSON && (!json || typeof json.accessToken !== "string" || json.accessToken === "")) {
                return { error: "signedOut" };
            }
            json = null;
        }

        const composer = await waitFor(() => find(composerSelectors), \(milliseconds(elementWait)));
        if (!composer) { return missing("composer"); }
        composer.focus();
        document.execCommand("insertText", false, '\(message)');
        if (!(composer.textContent || "").includes('\(message)')) { return { error: "inputFailed" }; }

        const enabled = () => {
            const button = find(sendSelectors);
            return button && !button.disabled && button.getAttribute("aria-disabled") !== "true" ? button : null;
        };
        const send = await waitFor(enabled, \(milliseconds(elementWait)));
        if (!send) { return missing("send"); }
        send.click();

        const reply = await waitFor(() => find(replySelectors), \(milliseconds(replyTimeout)));
        if (!reply) { return humanCheck() ? { error: "humanCheck" } : { error: "noReply" }; }
        return { ok: true };
        """
    }

    /// Single-quoted JS strings, so each selector appears in the script as written.
    private static func literal(_ selectors: [String]) -> String {
        "[" + selectors.map { "'\($0)'" }.joined(separator: ", ") + "]"
    }

    private static func milliseconds(_ duration: Duration) -> Int64 {
        duration.components.seconds * 1000
    }
}
