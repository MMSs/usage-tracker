import SwiftUI
import WebKit

/// How Settings shows a credential field.
enum CredentialFieldPresentation: Equatable {
    /// A write-only text field kept in Keychain.
    case textField
    /// A sign-in row that opens a web sign-in sheet.
    case signIn

    static func of(_ field: CredentialField) -> Self {
        switch field.entry {
        case .pasted: .textField
        case .webSignIn: .signIn
        }
    }
}

/// What the sign-in row offers.
enum WebSignInRowState: Equatable {
    case signedOut
    case signedIn
    /// The site turned the sign-in down (a 401): the half already says so.
    case signInAgain

    static func of(signedIn: Bool, status: HalfStatus) -> Self {
        if status == .expired {
            return .signInAgain
        }

        return signedIn ? .signedIn : .signedOut
    }

    /// A sign-in asked for from elsewhere opens the sheet unless already signed in.
    static func opensSheetOnRequest(_ state: Self) -> Bool {
        state != .signedIn
    }

    static func signInTitle(for site: WebSite) -> String {
        "Sign in to \(site.displayName)…"
    }

    static let signInAgainTitle = "Sign in again…"
    static let signOutTitle = "Sign out"
    static let signedInText = "Signed in"

    enum Action: Hashable {
        case signIn, signInAgain, signOut

        func title(for site: WebSite) -> String {
            switch self {
            case .signIn: WebSignInRowState.signInTitle(for: site)
            case .signInAgain: WebSignInRowState.signInAgainTitle
            case .signOut: WebSignInRowState.signOutTitle
            }
        }
    }

    /// The row's buttons, left to right. After a 401 the stale cookie may
    /// still be there, so Sign out is offered next to Sign in again.
    var buttons: [Action] {
        switch self {
        case .signedOut: [.signIn]
        case .signedIn: [.signOut]
        case .signInAgain: [.signOut, .signInAgain]
        }
    }
}

/// Signs out before a sign-in from the expired state, so the sheet starts
/// from a real signed-out state and its sign-in is reported as a change that
/// refreshes the half. Sign out stays busy until signed-out is observed.
@MainActor
final class WebSignInFlow: ObservableObject {
    @Published var showsSheet = false
    @Published private(set) var isSigningOut = false
    /// The cookie was still there after the sign-out and its grace period.
    @Published private(set) var signOutFailed = false
    static let signOutFailedText = "Couldn't sign out. Try again."
    private var opensAfterSignOut = false
    private var attempt = 0
    private let signOut: @MainActor () async -> Void
    private let grace: @MainActor () async -> Void
    /// The running sign-out, through its grace period; tests await it.
    private(set) var signOutTask: Task<Void, Never>?

    /// `grace` waits as long as the signed-out read may take after `signOut` returns.
    init(
        grace: @escaping @MainActor () async -> Void = { try? await Task.sleep(for: .seconds(3)) },
        signOut: @escaping @MainActor () async -> Void
    ) {
        self.grace = grace
        self.signOut = signOut
    }

    /// `signedIn` is the session's last read; nil before the first.
    func signIn(from state: WebSignInRowState, signedIn: Bool?) {
        guard state == .signInAgain, signedIn != false else {
            showsSheet = true
            return
        }

        opensAfterSignOut = true
        startSignOut()
    }

    func signOutTapped() {
        startSignOut()
    }

    /// Fed each sign-in read; a signed-out one ends the sign-out.
    func observe(signedIn: Bool?) {
        // A sign-out that finished late is still a sign-out.
        if signedIn == false {
            signOutFailed = false
        }
        guard signedIn == false, isSigningOut else {
            return
        }

        isSigningOut = false
        if opensAfterSignOut {
            opensAfterSignOut = false
            showsSheet = true
        }
    }

    private func startSignOut() {
        guard !isSigningOut else {
            return
        }

        isSigningOut = true
        signOutFailed = false
        attempt += 1
        let current = attempt
        signOutTask = Task {
            await signOut()
            await grace()
            guard isSigningOut, attempt == current else {
                return
            }
            // Still signed in: give the buttons back rather than leave them disabled.
            isSigningOut = false
            opensAfterSignOut = false
            signOutFailed = true
        }
    }
}

/// A site's account row: a button that opens the sign-in sheet, or the
/// signed-in state with Sign out.
struct WebSignInRow: View {
    let field: CredentialField
    let session: WebSession
    @ObservedObject var appModel: AppModel
    @ObservedObject var half: HalfViewModel
    var opensHelp = false
    /// Asked from the popover: open the sheet on arrival unless signed in.
    var startsSignIn = false
    var onSignInStarted: () -> Void = {}

    @State private var showsHelp: Bool
    @StateObject private var flow: WebSignInFlow

    init(
        field: CredentialField, session: WebSession, appModel: AppModel, half: HalfViewModel,
        opensHelp: Bool = false, startsSignIn: Bool = false, onSignInStarted: @escaping () -> Void = {}
    ) {
        self.field = field
        self.session = session
        self.appModel = appModel
        self.half = half
        self.opensHelp = opensHelp
        self.startsSignIn = startsSignIn
        self.onSignInStarted = onSignInStarted
        _showsHelp = State(initialValue: opensHelp)
        _flow = StateObject(wrappedValue: WebSignInFlow(signOut: { [weak session] in await session?.signOut() }))
    }

    private var site: WebSite { session.site }

    private func startSignInIfAsked() {
        guard startsSignIn else {
            return
        }

        onSignInStarted()
        if WebSignInRowState.opensSheetOnRequest(state) {
            flow.signIn(from: state, signedIn: signedIn)
        }
    }

    private var signedIn: Bool? { appModel.webSignInState(for: site.provider) }

    private var state: WebSignInRowState {
        .of(signedIn: signedIn ?? half.isConfigured, status: half.status)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(field.title)
                    .font(.subheadline.weight(.medium))

                Button {
                    showsHelp.toggle()
                } label: {
                    Image(systemName: "questionmark.circle")
                }
                .buttonStyle(.borderless)
                .help("How do I sign in?")
                .accessibilityLabel("How do I sign in?")

                Spacer(minLength: 0)

                if state == .signedIn {
                    Text(WebSignInRowState.signedInText)
                        .foregroundStyle(.secondary)
                }

                ForEach(state.buttons, id: \.self) { button in
                    switch button {
                    case .signOut:
                        Button(button.title(for: site)) { flow.signOutTapped() }
                            .disabled(flow.isSigningOut)
                    case .signIn, .signInAgain:
                        Button(button.title(for: site)) { flow.signIn(from: state, signedIn: signedIn) }
                            .disabled(flow.isSigningOut)
                    }
                }
            }

            if flow.signOutFailed {
                Text(WebSignInFlow.signOutFailedText)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if showsHelp {
                CredentialHelpBox(steps: field.helpSteps)
            }
        }
        .onChange(of: opensHelp) { _, opens in
            if opens {
                showsHelp = true
            }
        }
        .onChange(of: signedIn) { _, signedIn in
            flow.observe(signedIn: signedIn)
        }
        .onAppear(perform: startSignInIfAsked)
        .onChange(of: startsSignIn) { startSignInIfAsked() }
        .sheet(isPresented: $flow.showsSheet) {
            WebSignInSheet(session: session, appModel: appModel)
        }
    }
}

/// The site's sign-in page in a sheet, opened only while signed out.
/// Closes itself once signed in and off the login screen; the sign-in change
/// the session reports refreshes the half.
struct WebSignInSheet: View {
    static let size = CGSize(width: 480, height: 640)
    static let note = "If Google sign-in doesn't work, use your email instead."

    let session: WebSession
    @ObservedObject var appModel: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var url: URL?
    @State private var didFinish = false

    var body: some View {
        VStack(spacing: 0) {
            WebSignInWebView(session: session, url: $url)
            Divider()
            HStack {
                Text(Self.note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .onChange(of: url) { checkSignIn() }
        .onChange(of: appModel.webSignInState(for: session.site.provider)) { checkSignIn() }
    }

    private func checkSignIn() {
        let signedIn = appModel.webSignInState(for: session.site.provider) == true
        guard !didFinish, Self.isSignInComplete(url: url, signedIn: signedIn, site: session.site) else {
            return
        }

        didFinish = true
        dismiss()
    }

    /// Signed in, and the site shows a page past its login screen. A Google
    /// page or no page at all counts as still signing in.
    static func isSignInComplete(url: URL?, signedIn: Bool, site: WebSite) -> Bool {
        guard signedIn, let url, let host = url.host(), site.owns(host) else {
            return false
        }

        return !site.isLoginHost(host) && !site.isLoginPath(url.path())
    }
}

/// The session's sign-in view. Reports its URL, which the site changes
/// without a navigation as it routes, and keeps popups (Google sign-in) in
/// the same view rather than dropping them.
struct WebSignInWebView: NSViewRepresentable {
    let session: WebSession
    @Binding var url: URL?

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> WKWebView {
        let view = session.makeSignInView()
        view.uiDelegate = context.coordinator
        let binding = $url
        context.coordinator.observation = view.observe(\.url, options: [.initial, .new]) { _, change in
            // The change carries the value, so the main-actor view isn't read off it.
            let current = change.newValue ?? nil
            Task { @MainActor in binding.wrappedValue = current }
        }
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {}

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.observation = nil
        view.stopLoading()
    }

    final class Coordinator: NSObject, WKUIDelegate {
        var observation: NSKeyValueObservation?

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if Self.loadsInPlace(navigationAction.request.url) {
                webView.load(navigationAction.request)
            }
            return nil
        }

        /// A popup with no page to show would only blank the sign-in page.
        nonisolated static func loadsInPlace(_ url: URL?) -> Bool {
            guard let url, !url.absoluteString.isEmpty else {
                return false
            }
            return url.absoluteString != "about:blank"
        }
    }
}
