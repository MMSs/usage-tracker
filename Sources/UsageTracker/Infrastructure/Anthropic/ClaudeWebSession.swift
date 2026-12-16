import Foundation
import WebKit

/// Sends claude.ai web API requests from inside a hidden, signed-in claude.ai
/// page, so they come from the same client, cookies and origin that signed
/// in. Swift never reads a cookie's value; it only checks that a claude.ai
/// `sessionKey` cookie exists.
@MainActor
final class ClaudeWebSession: ClaudeWebRequesting {
    typealias Evaluate = @MainActor (String, [String: Any]) async throws -> Any?

    private static let home = URL(string: "https://claude.ai/")!
    private static let login = URL(string: "https://claude.ai/login")!

    private let dataStore: WKWebsiteDataStore
    private var evaluateOverride: Evaluate?
    private let isOnlineOverride: (@MainActor () -> Bool)?
    private let reachability: NetworkReachabilityObserver?
    private var online = true

    private var hiddenView: WKWebView?
    private var navigationDelegate: NavigationDelegate?
    private var cookieObserver: CookieObserver?
    private var loadSignal: AsyncStream<Void>.Continuation?
    private var isLoaded = false
    private var loadWaiters: [CheckedContinuation<Void, Never>] = []
    private var loadTask: Task<Void, Never>?

    private(set) var isSignedIn = false
    var onSignInChange: ((Bool) -> Void)?

    convenience init(dataStore: WKWebsiteDataStore = .default()) {
        self.init(dataStore: dataStore, loadFinished: nil, evaluate: nil, isOnline: nil)
    }

    /// `loadFinished` and `evaluate` stand in for the hidden web view in
    /// tests; left nil, the real view supplies both.
    init(
        dataStore: WKWebsiteDataStore,
        loadFinished: AsyncStream<Void>?,
        evaluate: Evaluate?,
        isOnline: (@MainActor () -> Bool)?
    ) {
        self.dataStore = dataStore
        evaluateOverride = evaluate

        isOnlineOverride = isOnline
        reachability = isOnline == nil ? NetworkReachabilityObserver() : nil

        let stream: AsyncStream<Void>
        if let loadFinished {
            stream = loadFinished
        } else {
            let (made, continuation) = AsyncStream<Void>.makeStream()
            stream = made
            loadSignal = continuation
        }
        loadTask = Task { [weak self] in
            for await _ in stream {
                self?.markLoaded()
            }
        }

        reachability?.startObserving { [weak self] isOnline in
            self?.online = isOnline
        }

        if evaluate == nil {
            let observer = CookieObserver { [weak self] in self?.refreshSignIn() }
            cookieObserver = observer
            dataStore.httpCookieStore.add(observer)
            refreshSignIn()
        }
    }

    isolated deinit {
        loadTask?.cancel()
        reachability?.stopObserving()
        if let cookieObserver {
            dataStore.httpCookieStore.remove(cookieObserver)
        }
    }

    // MARK: Requests

    func send(_ request: ClaudeWebRequest) async throws -> ClaudeWebResponse {
        try Task.checkCancellation()
        if evaluateOverride == nil {
            reloadIfOffClaude(hiddenWebView())
        }
        await waitForLoad()
        try Task.checkCancellation()

        let arguments: [String: Any] = [
            "path": request.path,
            "method": request.method,
            "body": request.body.map { $0.base64EncodedString() } ?? NSNull(),
            "accept": request.accept,
        ]

        let result: Any?
        do {
            result = try await evaluate(Self.fetchScript(), arguments)
        } catch {
            try Task.checkCancellation()
            throw networkFailure()
        }
        try Task.checkCancellation()

        guard let object = result as? [String: Any] else {
            throw FetchError.invalidResponse
        }
        if object["networkError"] != nil {
            throw networkFailure()
        }
        guard let status = (object["status"] as? NSNumber)?.intValue else {
            throw FetchError.invalidResponse
        }
        let contentType = object["contentType"] as? String
        let retryAfter = object["retryAfter"] as? String
        guard let data = Data(base64Encoded: object["body"] as? String ?? "") else {
            throw FetchError.invalidResponse
        }

        return ClaudeWebResponse(status: status, contentType: contentType, data: data, retryAfter: retryAfter)
    }

    /// Runs inside the claude.ai page via `callAsyncJavaScript`, with `path`,
    /// `method`, `body` (base64 or null) and `accept` as arguments. A network
    /// failure is returned rather than thrown so Swift can tell it apart.
    static func fetchScript() -> String {
        """
        const headers = { accept: accept };
        const init = { method: method, headers: headers, credentials: "include" };
        if (body !== null) {
            headers["content-type"] = "application/json";
            init.body = Uint8Array.from(atob(body), (c) => c.charCodeAt(0));
        }
        let response;
        try {
            response = await fetch("/api/" + path, init);
        } catch (error) {
            return { networkError: String(error && error.name) };
        }
        const bytes = new Uint8Array(await response.arrayBuffer());
        let binary = "";
        for (let i = 0; i < bytes.length; i += 0x8000) {
            binary += String.fromCharCode.apply(null, bytes.subarray(i, i + 0x8000));
        }
        return {
            status: response.status,
            contentType: response.headers.get("content-type"),
            retryAfter: response.headers.get("retry-after"),
            body: btoa(binary)
        };
        """
    }

    private func evaluate(_ script: String, _ arguments: [String: Any]) async throws -> Any? {
        if let evaluateOverride {
            return try await evaluateOverride(script, arguments)
        }
        return try await hiddenWebView().callAsyncJavaScript(
            script,
            arguments: arguments,
            in: nil,
            contentWorld: .defaultClient
        )
    }

    private func networkFailure() -> FetchError {
        currentlyOnline() ? .transport : .offline
    }

    private func currentlyOnline() -> Bool {
        isOnlineOverride?() ?? online
    }

    // MARK: Loading

    private func waitForLoad() async {
        guard !isLoaded else {
            return
        }
        await withCheckedContinuation { loadWaiters.append($0) }
    }

    private func markLoaded() {
        isLoaded = true
        let waiters = loadWaiters
        loadWaiters = []
        waiters.forEach { $0.resume() }
    }

    /// A first load that failed (say, at login before the network is up) or
    /// a crashed web content process leaves no claude.ai page to fetch from.
    private func reloadIfOffClaude(_ view: WKWebView) {
        guard isLoaded, view.url.map({ Self.isClaudeDomain($0.host() ?? "") }) != true else {
            return
        }
        isLoaded = false
        view.load(URLRequest(url: Self.home))
    }

    private func hiddenWebView() -> WKWebView {
        if let hiddenView {
            return hiddenView
        }
        let view = WKWebView(frame: .zero, configuration: makeConfiguration())
        let delegate = NavigationDelegate(
            onFinish: { [weak self] in self?.loadSignal?.yield() },
            onTerminate: { [weak self] in
                self?.isLoaded = false
                self?.hiddenView?.load(URLRequest(url: Self.home))
            }
        )
        navigationDelegate = delegate
        view.navigationDelegate = delegate
        hiddenView = view
        view.load(URLRequest(url: Self.home))
        return view
    }

    private func makeConfiguration() -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        return configuration
    }

    // MARK: Sign-in

    /// A visible view on the same data store, so signing in here signs the
    /// hidden view in too. Process pools are shared implicitly since macOS 12.
    func makeSignInView() -> WKWebView {
        let view = WKWebView(frame: .zero, configuration: makeConfiguration())
        view.load(URLRequest(url: Self.login))
        return view
    }

    func signOut() async {
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await dataStore.dataRecords(ofTypes: types)
        let claude = records.filter { Self.isClaudeDomain($0.displayName) }
        await dataStore.removeData(ofTypes: types, for: claude)
        refreshSignIn()
        if let hiddenView {
            isLoaded = false
            hiddenView.load(URLRequest(url: Self.home))
        }
    }

    private func refreshSignIn() {
        dataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            // Only the name and domain are read, never the value.
            let signedIn = cookies.contains {
                $0.name == "sessionKey" && Self.isClaudeDomain($0.domain)
            }
            MainActor.assumeIsolated {
                self?.updateSignIn(signedIn)
            }
        }
    }

    private func updateSignIn(_ signedIn: Bool) {
        guard signedIn != isSignedIn else {
            return
        }
        isSignedIn = signedIn
        onSignInChange?(signedIn)
    }

    private nonisolated static func isClaudeDomain(_ domain: String) -> Bool {
        let host = domain.hasPrefix(".") ? String(domain.dropFirst()) : domain
        return host == "claude.ai" || host.hasSuffix(".claude.ai")
    }
}

private final class NavigationDelegate: NSObject, WKNavigationDelegate {
    private let onFinish: @MainActor () -> Void
    private let onTerminate: @MainActor () -> Void

    init(onFinish: @escaping @MainActor () -> Void, onTerminate: @escaping @MainActor () -> Void) {
        self.onFinish = onFinish
        self.onTerminate = onTerminate
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        MainActor.assumeIsolated { onTerminate() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        MainActor.assumeIsolated { onFinish() }
    }

    // A failed load still releases waiting requests; their fetch then fails
    // and maps to .offline or .transport instead of hanging, and the next
    // request reloads the page.
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        MainActor.assumeIsolated { onFinish() }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        MainActor.assumeIsolated { onFinish() }
    }
}

private final class CookieObserver: NSObject, WKHTTPCookieStoreObserver {
    private let onChange: @MainActor () -> Void

    init(onChange: @escaping @MainActor () -> Void) {
        self.onChange = onChange
    }

    func cookiesDidChange(in cookieStore: WKHTTPCookieStore) {
        MainActor.assumeIsolated { onChange() }
    }
}
