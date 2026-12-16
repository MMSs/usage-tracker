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
enum ClaudeSignInRowState: Equatable {
    case signedOut
    case signedIn
    /// claude.ai turned the sign-in down (a 401): the half already says so.
    case signInAgain

    static func of(signedIn: Bool, status: HalfStatus) -> Self {
        if status == .expired {
            return .signInAgain
        }

        return signedIn ? .signedIn : .signedOut
    }

    static let signInTitle = "Sign in to Claude…"
    static let signInAgainTitle = "Sign in again…"
    static let signOutTitle = "Sign out"
    static let signedInText = "Signed in"
}

/// The Claude account row: a button that opens the sign-in sheet, or the
/// signed-in state with Sign out.
struct ClaudeSignInRow: View {
    let field: CredentialField
    let session: ClaudeWebSession
    @ObservedObject var appModel: AppModel
    @ObservedObject var half: HalfViewModel
    var opensHelp = false

    @State private var showsHelp: Bool
    @State private var showsSheet = false
    @State private var isSigningOut = false

    init(field: CredentialField, session: ClaudeWebSession, appModel: AppModel, half: HalfViewModel, opensHelp: Bool = false) {
        self.field = field
        self.session = session
        self.appModel = appModel
        self.half = half
        self.opensHelp = opensHelp
        _showsHelp = State(initialValue: opensHelp)
    }

    private var state: ClaudeSignInRowState {
        .of(signedIn: appModel.claudeSignedIn ?? half.isConfigured, status: half.status)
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

                switch state {
                case .signedOut:
                    Button(ClaudeSignInRowState.signInTitle) { showsSheet = true }
                case .signInAgain:
                    Button(ClaudeSignInRowState.signInAgainTitle) { showsSheet = true }
                case .signedIn:
                    Text(ClaudeSignInRowState.signedInText)
                        .foregroundStyle(.secondary)
                    Button(ClaudeSignInRowState.signOutTitle) { signOut() }
                        .disabled(isSigningOut)
                }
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
        .sheet(isPresented: $showsSheet) {
            ClaudeSignInSheet(session: session, appModel: appModel)
        }
    }

    /// The session's sign-out ends with a cookie read; the sign-in change it
    /// reports is what refreshes the half.
    private func signOut() {
        isSigningOut = true
        Task {
            await session.signOut()
            isSigningOut = false
        }
    }
}

/// The claude.ai sign-in page in a sheet. Closes itself once the page has
/// left the login screen with a session cookie in place.
struct ClaudeSignInSheet: View {
    static let size = CGSize(width: 480, height: 640)
    static let note = "Google sign-in may not work here; the email code does."

    let session: ClaudeWebSession
    @ObservedObject var appModel: AppModel
    @Environment(\.dismiss) private var dismiss

    @State private var url: URL?
    @State private var changesAtOpen: Int?
    @State private var didFinish = false

    var body: some View {
        VStack(spacing: 0) {
            ClaudeSignInWebView(session: session, url: $url)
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
        .onAppear { changesAtOpen = appModel.claudeSignInChanges }
        .onChange(of: url) { checkSignIn() }
        .onChange(of: appModel.claudeSignedIn) { checkSignIn() }
    }

    private func checkSignIn() {
        guard !didFinish, Self.isSignInComplete(url: url, signedIn: appModel.claudeSignedIn == true) else {
            return
        }

        didFinish = true
        // A first sign-in was reported as a change, which refreshed the half;
        // one over cookies already there was not.
        if appModel.claudeSignInChanges == changesAtOpen {
            Task { await appModel.claudeSignedInAgain() }
        }
        dismiss()
    }

    /// Signed in once claude.ai shows a page past the login screen while a
    /// session cookie is in place. A Google page or no page at all counts as
    /// still signing in.
    static func isSignInComplete(url: URL?, signedIn: Bool) -> Bool {
        guard signedIn, let url, let host = url.host() else {
            return false
        }

        guard host == "claude.ai" || host.hasSuffix(".claude.ai") else {
            return false
        }

        let path = url.path()
        return !(path == "/login" || path.hasPrefix("/login/") || path.hasPrefix("/magic-link"))
    }
}

/// The session's sign-in view. Reports its URL, which claude.ai changes
/// without a navigation as it routes, and keeps popups (Google sign-in) in
/// the same view rather than dropping them.
private struct ClaudeSignInWebView: NSViewRepresentable {
    let session: ClaudeWebSession
    @Binding var url: URL?

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> WKWebView {
        let view = session.makeSignInView()
        view.uiDelegate = context.coordinator
        context.coordinator.observation = view.observe(\.url, options: [.initial, .new]) { view, _ in
            let current = view.url
            Task { @MainActor in url = current }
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
            webView.load(navigationAction.request)
            return nil
        }
    }
}
