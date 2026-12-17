import AppKit
import Foundation
import WebKit

/// Sends a site's web API requests from inside a hidden, signed-in page of
/// that site, so they come from the same client, cookies and origin that
/// signed in. Swift never reads a cookie's value; it only checks that the
/// site's sign-in cookie exists.
@MainActor
final class WebSession: WebRequesting {
    typealias Evaluate = @MainActor (String, [String: Any]) async throws -> Any?

    let site: WebSite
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
    private var loadFailed = false
    private var currentNavigation: WKNavigation?
    private var loadWaiters: [UUID: CheckedContinuation<LoadOutcome, Never>] = [:]
    private let loadTimeout: Duration
    /// How many stalled loads were restarted; read by tests.
    private(set) var loadRestarts = 0
    private var loadTask: Task<Void, Never>?

    private(set) var isSignedIn = false
    /// False until the first cookie read completes; until then `isSignedIn`
    /// means nothing.
    private(set) var isSignInKnown = false
    /// The sign-in state, or nil before the first cookie read.
    var signInState: Bool? { isSignInKnown ? isSignedIn : nil }
    /// Called once, when the first cookie read completes.
    var onSignInKnown: ((Bool) -> Void)?
    /// Called on each later change: a sign-in or a sign-out.
    var onSignInChange: ((Bool) -> Void)?

    convenience init(site: WebSite, dataStore: WKWebsiteDataStore = .default()) {
        self.init(site: site, dataStore: dataStore, loadFinished: nil, evaluate: nil, isOnline: nil, loadTimeout: .seconds(30))
    }

    /// `loadFinished` and `evaluate` stand in for the hidden web view in
    /// tests; left nil, the real view supplies both.
    init(
        site: WebSite,
        dataStore: WKWebsiteDataStore,
        loadFinished: AsyncStream<Void>?,
        evaluate: Evaluate?,
        isOnline: (@MainActor () -> Bool)?,
        loadTimeout: Duration = .seconds(30)
    ) {
        self.site = site
        self.dataStore = dataStore
        self.loadTimeout = loadTimeout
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

    func send(_ request: WebRequest) async throws -> WebResponse {
        try Task.checkCancellation()
        if evaluateOverride == nil {
            reloadIfOffSite(hiddenWebView())
        }
        try await waitForLoad()

        let arguments: [String: Any] = [
            "path": request.path,
            "method": request.method,
            "body": request.body.map { $0.base64EncodedString() } ?? NSNull(),
            "accept": request.accept,
        ]

        let result: Any?
        do {
            result = try await evaluate(Self.fetchScript(apiPrefix: site.apiPrefix, bearer: site.bearer), arguments)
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

        return WebResponse(status: status, contentType: contentType, data: data, retryAfter: retryAfter)
    }

    /// Runs inside the site's page via `callAsyncJavaScript`, with `path`,
    /// `method`, `body` (base64 or null) and `accept` as arguments. A network
    /// failure is returned rather than thrown so Swift can tell it apart.
    /// `apiPrefix` is one of the fixed `WebSite` values, never user input.
    ///
    /// With `bearer`, the page first reads its own session and sends the
    /// access token and account it names on the request. The token stays in
    /// the page: only the request's status, headers and body come back. A
    /// session without a token answers a synthetic 401, which reads as signed
    /// out. A session read that failed or is not JSON (an interstitial page) passes its status and headers through, never
    /// its body, so a challenge or a 429 is not read as signed out.
    static func fetchScript(apiPrefix: String, bearer: Bool = false) -> String {
        let bearerStep = bearer ? """
        let session;
        try {
            session = await fetch("/api/auth/session", { credentials: "include", headers: { accept: "application/json" } });
        } catch (error) {
            return { networkError: String(error && error.name) };
        }
        if (!session.ok) {
            return {
                status: session.status,
                contentType: session.headers.get("content-type"),
                retryAfter: session.headers.get("retry-after"),
                body: ""
            };
        }
        let sessionJSON;
        try {
            sessionJSON = await session.json();
        } catch (error) {
            return {
                status: session.status,
                contentType: session.headers.get("content-type"),
                retryAfter: session.headers.get("retry-after"),
                body: ""
            };
        }
        if (!sessionJSON || typeof sessionJSON.accessToken !== "string" || sessionJSON.accessToken === "") {
            return { status: 401, contentType: null, retryAfter: null, body: "" };
        }
        headers["authorization"] = "Bearer " + sessionJSON.accessToken;
        if (sessionJSON.account && typeof sessionJSON.account.id === "string") {
            headers["chatgpt-account-id"] = sessionJSON.account.id;
        }
        sessionJSON = null;

        """ : ""

        return """
        const headers = { accept: accept };
        const init = { method: method, headers: headers, credentials: "include" };
        if (body !== null) {
            headers["content-type"] = "application/json";
            init.body = Uint8Array.from(atob(body), (c) => c.charCodeAt(0));
        }
        \(bearerStep)let response;
        try {
            response = await fetch("\(apiPrefix)" + path, init);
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

    // MARK: Page scripts

    /// Loads `url` in a second hidden view on the same data store and runs
    /// `script` there, so a long-running page script neither navigates away
    /// the page usage requests run in nor dies when that page reloads. The
    /// view is dropped afterwards. A load failure, a `{networkError}` result
    /// or `timeout` fails as `.offline` or `.transport`; a script that threw
    /// once the page loaded is `.invalidResponse`. The timeout is raced in
    /// Swift, so a script that never settles cannot hold the caller.
    func runPageScript(_ script: String, url: URL, timeout: Duration) async throws -> [String: Any] {
        try Task.checkCancellation()
        var stop: (@MainActor () -> Void)?
        let result: Any?
        do {
            result = try await Self.race(timeout: timeout, onTimeout: { stop?() }) { [self] in
                if let evaluateOverride {
                    return try await evaluateOverride(script, [:])
                }
                return try await runInFreshView(script, url: url, stop: { stop = $0 })
            }
        } catch FetchError.invalidResponse {
            try Task.checkCancellation()
            throw FetchError.invalidResponse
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
        return object
    }

    /// Runs `operation`, or fails with `.transport` once `timeout` passes,
    /// whichever comes first; the loser is cancelled and `onTimeout` runs.
    static func race(
        timeout: Duration,
        onTimeout: @escaping @MainActor () -> Void,
        operation: @escaping @MainActor () async throws -> Any?
    ) async throws -> Any? {
        // The value stays on the main actor; only completion crosses the continuation.
        final class Box {
            var continuation: CheckedContinuation<Void, Error>?
            var value: Any?
            var work: Task<Void, Never>?
            var timer: Task<Void, Never>?
        }
        let box = Box()
        let finish: @MainActor (Result<Any?, Error>) -> Void = { result in
            guard let continuation = box.continuation else { return }
            box.continuation = nil
            box.work?.cancel()
            box.timer?.cancel()
            switch result {
            case let .success(value):
                box.value = value
                continuation.resume()
            case let .failure(error):
                continuation.resume(throwing: error)
            }
        }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.continuation = continuation
                box.work = Task { @MainActor in
                    do {
                        finish(.success(try await operation()))
                    } catch {
                        finish(.failure(error))
                    }
                }
                box.timer = Task { @MainActor in
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled, box.continuation != nil else { return }
                    onTimeout()
                    finish(.failure(FetchError.transport))
                }
            }
        } onCancel: {
            Task { @MainActor in
                onTimeout()
                finish(.failure(CancellationError()))
            }
        }
        return box.value
    }

    /// A transparent, borderless window far off-screen that can never become
    /// key or main and stays out of the Window menu, Cmd-` cycling, Mission
    /// Control and Exposé.
    static func makeOffscreenWindow(size: NSSize) -> NSWindow {
        let window = OffscreenWindow(
            contentRect: NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: size),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.isExcludedFromWindowsMenu = true
        window.collectionBehavior = [.transient, .ignoresCycle, .stationary]
        window.hidesOnDeactivate = false
        return window
    }

    /// The view gets a real size in a transparent, off-screen window, and
    /// keeps running while unseen, so the site lays out and its scripts run
    /// as in a browser window.
    private func runInFreshView(
        _ script: String, url: URL, stop: (@escaping @MainActor () -> Void) -> Void
    ) async throws -> Any? {
        let configuration = makeConfiguration()
        configuration.preferences.inactiveSchedulingPolicy = .none
        let frame = NSRect(x: 0, y: 0, width: 1024, height: 768)
        let view = WKWebView(frame: frame, configuration: configuration)
        let window = Self.makeOffscreenWindow(size: frame.size)
        window.contentView = view
        window.orderBack(nil)
        let loader = PageLoader()
        view.navigationDelegate = loader
        // Blanking the page ends the load or the running script, whichever is pending.
        stop { [weak view] in
            _ = view?.load(URLRequest(url: URL(string: "about:blank")!))
        }
        defer {
            view.stopLoading()
            view.navigationDelegate = nil
            window.contentView = nil
            window.orderOut(nil)
            window.close()
        }

        guard await loader.load(url, in: view) else {
            throw FetchError.transport
        }
        try Task.checkCancellation()
        do {
            return try await view.callAsyncJavaScript(script, arguments: [:], in: nil, contentWorld: .defaultClient)
        } catch {
            try Task.checkCancellation()
            // The page loaded, so the script itself failed.
            throw FetchError.invalidResponse
        }
    }

    // MARK: Loading

    private enum LoadOutcome {
        case loaded, timedOut, cancelled
    }

    /// Waits for the page, but not forever: a page stuck on, say, a challenge
    /// fails the request as `.transport` after `loadTimeout`.
    private func waitForLoad() async throws {
        guard !isLoaded else {
            return
        }
        let id = UUID()
        let timeout = loadTimeout
        let timer = Task { [weak self] in
            try? await Task.sleep(for: timeout)
            self?.resumeWaiter(id, with: .timedOut)
        }
        defer { timer.cancel() }

        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<LoadOutcome, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: .cancelled)
                } else {
                    loadWaiters[id] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resumeWaiter(id, with: LoadOutcome.cancelled) }
        }

        switch outcome {
        case .loaded:
            try Task.checkCancellation()
        case .timedOut:
            restartLoad()
            throw FetchError.transport
        case .cancelled:
            throw CancellationError()
        }
    }

    private func resumeWaiter(_ id: UUID, with outcome: LoadOutcome) {
        loadWaiters.removeValue(forKey: id)?.resume(returning: outcome)
    }

    private func markLoaded() {
        isLoaded = true
        let waiters = loadWaiters
        loadWaiters = [:]
        waiters.values.forEach { $0.resume(returning: .loaded) }
    }

    /// A first load that failed (say, at login before the network is up) or
    /// a crashed web content process leaves no page of the site to fetch
    /// from. WebKit may still report the site's URL after a failed load, so a
    /// failure reloads too.
    private func reloadIfOffSite(_ view: WKWebView) {
        let onSite = view.url.map { site.owns($0.host() ?? "") } == true
        guard isLoaded, loadFailed || !onSite else {
            return
        }
        loadHome(in: view)
    }

    /// Restarts loading after a stall that sent no callback at all, so
    /// the next request waits on a fresh navigation, not the stuck one.
    private func restartLoad() {
        loadRestarts += 1
        if let hiddenView {
            loadHome(in: hiddenView)
        }
    }

    private func loadHome(in view: WKWebView) {
        isLoaded = false
        loadFailed = false
        currentNavigation = view.load(URLRequest(url: site.home))
    }

    /// Only the latest navigation counts: one that `loadHome` replaced is
    /// cancelled, and its failure must not mark the new page loaded.
    private func navigationEnded(_ navigation: WKNavigation?, error: (any Error)?) {
        guard let navigation, navigation === currentNavigation else {
            return
        }
        if let error, (error as NSError).domain == NSURLErrorDomain, (error as NSError).code == NSURLErrorCancelled {
            return
        }
        loadFailed = error != nil
        loadSignal?.yield()
    }

    private func hiddenWebView() -> WKWebView {
        if let hiddenView {
            return hiddenView
        }
        let view = WKWebView(frame: .zero, configuration: makeConfiguration())
        let delegate = NavigationDelegate(
            onEnd: { [weak self] navigation, error in self?.navigationEnded(navigation, error: error) },
            onTerminate: { [weak self] in
                guard let self, let hiddenView = self.hiddenView else { return }
                self.loadHome(in: hiddenView)
            }
        )
        navigationDelegate = delegate
        view.navigationDelegate = delegate
        hiddenView = view
        loadHome(in: view)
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
        view.load(URLRequest(url: site.login))
        return view
    }

    func signOut() async {
        let types = WKWebsiteDataStore.allWebsiteDataTypes()
        let records = await dataStore.dataRecords(ofTypes: types)
        let owned = Set(site.ownedRecordNames(records.map(\.displayName)))
        await dataStore.removeData(ofTypes: types, for: records.filter { owned.contains($0.displayName) })
        refreshSignIn()
        if let hiddenView {
            loadHome(in: hiddenView)
        }
    }

    private func refreshSignIn() {
        let site = site
        dataStore.httpCookieStore.getAllCookies { [weak self] cookies in
            // Only the name and domain are read, never the value.
            let signedIn = cookies.contains {
                site.isSignInCookie(name: $0.name, domain: $0.domain)
            }
            MainActor.assumeIsolated {
                self?.updateSignIn(signedIn)
            }
        }
    }

    /// Internal so tests can stand in for a cookie read.
    func updateSignIn(_ signedIn: Bool) {
        guard !isSignInKnown else {
            guard signedIn != isSignedIn else {
                return
            }
            isSignedIn = signedIn
            onSignInChange?(signedIn)
            return
        }

        isSignInKnown = true
        isSignedIn = signedIn
        onSignInKnown?(signedIn)
    }
}

private final class NavigationDelegate: NSObject, WKNavigationDelegate {
    private let onEnd: @MainActor (WKNavigation?, (any Error)?) -> Void
    private let onTerminate: @MainActor () -> Void

    init(
        onEnd: @escaping @MainActor (WKNavigation?, (any Error)?) -> Void,
        onTerminate: @escaping @MainActor () -> Void
    ) {
        self.onEnd = onEnd
        self.onTerminate = onTerminate
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        MainActor.assumeIsolated { onTerminate() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        MainActor.assumeIsolated { onEnd(navigation, nil) }
    }

    // A failed load still releases waiting requests; their fetch then fails
    // and maps to .offline or .transport instead of hanging, and the next
    // request reloads the page.
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        MainActor.assumeIsolated { onEnd(navigation, error) }
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        MainActor.assumeIsolated { onEnd(navigation, error) }
    }
}

/// Never key or main, so it cannot take focus from the user's windows.
private final class OffscreenWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// Reports whether one page load finished.
@MainActor
private final class PageLoader: NSObject, WKNavigationDelegate {
    private var navigation: WKNavigation?
    private var continuation: CheckedContinuation<Bool, Never>?

    /// False on failure, and at once on cancellation, so the caller tears
    /// its window down without waiting for the load.
    func load(_ url: URL, in view: WKWebView) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: false)
                    return
                }
                self.continuation = continuation
                navigation = view.load(URLRequest(url: url))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finish(false)
            }
        }
    }

    private func end(_ navigation: WKNavigation?, loaded: Bool) {
        guard navigation === self.navigation else {
            // A later navigation (the blank page that stops a stalled load) ends this one.
            if !loaded { finish(false) }
            return
        }
        finish(loaded)
    }

    private func finish(_ loaded: Bool) {
        continuation?.resume(returning: loaded)
        continuation = nil
    }

    nonisolated func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        MainActor.assumeIsolated { end(navigation, loaded: true) }
    }

    nonisolated func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        MainActor.assumeIsolated { end(navigation, loaded: false) }
    }

    nonisolated func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        MainActor.assumeIsolated { end(navigation, loaded: false) }
    }

    nonisolated func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        MainActor.assumeIsolated { finish(false) }
    }
}

extension WebSession: ChatGPTPageScripting {
    func run(script: String, at url: URL, timeout: Duration) async throws -> [String: Any] {
        try await runPageScript(script, url: url, timeout: timeout)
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
