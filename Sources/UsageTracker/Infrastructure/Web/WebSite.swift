import Foundation

/// A site the app signs in to in a web view, and what tells its sign-in apart.
struct WebSite: Sendable, Equatable {
    let provider: Provider
    let displayName: String
    /// The page the hidden view loads to send requests from.
    let home: URL
    /// The page the sign-in sheet opens on.
    let login: URL
    /// Registrable domains whose cookies and website data belong to this site.
    let domains: [String]
    /// The cookie whose presence means signed in: its exact name, or a name
    /// prefix when `matchesPrefix` (a cookie split into numbered chunks).
    let signInCookie: String
    let matchesPrefix: Bool
    /// Paths that mean the sheet is still signing in.
    let loginPathPrefixes: [String]
    /// Hosts of the site's own domains that only serve sign-in, whatever the path.
    let loginHosts: [String]
    /// The prefix of the site's web API, which request paths are relative to.
    let apiPrefix: String
    /// Whether requests carry a bearer token the page fetches first.
    let bearer: Bool

    static let claude = WebSite(
        provider: .anthropic,
        displayName: "Claude",
        home: URL(string: "https://claude.ai/")!,
        login: URL(string: "https://claude.ai/login")!,
        domains: ["claude.ai"],
        signInCookie: "sessionKey",
        matchesPrefix: false,
        loginPathPrefixes: ["/login", "/magic-link"],
        loginHosts: [],
        apiPrefix: "/api/",
        bearer: false
    )

    static let cursor = WebSite(
        provider: .cursor,
        displayName: "Cursor",
        home: URL(string: "https://cursor.com/dashboard")!,
        login: URL(string: "https://cursor.com/dashboard")!,
        domains: ["cursor.com", "cursor.sh"],
        signInCookie: "WorkosCursorSessionToken",
        matchesPrefix: false,
        loginPathPrefixes: ["/login", "/sign-in"],
        loginHosts: ["authenticator.cursor.sh"],
        apiPrefix: "/api/",
        bearer: false
    )

    static let chatGPT = WebSite(
        provider: .openai,
        displayName: "ChatGPT",
        home: URL(string: "https://chatgpt.com/")!,
        login: URL(string: "https://chatgpt.com/auth/login")!,
        domains: ["chatgpt.com", "openai.com"],
        signInCookie: "__Secure-next-auth.session-token",
        matchesPrefix: true,
        loginPathPrefixes: ["/auth"],
        loginHosts: [],
        apiPrefix: "/backend-api/",
        bearer: true
    )

    /// Whether a host, cookie domain or website-data record name belongs to
    /// this site: one of its domains or a subdomain of one.
    func owns(_ domain: String) -> Bool {
        let host = (domain.hasPrefix(".") ? String(domain.dropFirst()) : domain).lowercased()
        return domains.contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// Whether a cookie with this name and domain means signed in. Only the
    /// name and domain are read, never the value.
    func isSignInCookie(name: String, domain: String) -> Bool {
        let nameMatches = matchesPrefix ? name.hasPrefix(signInCookie) : name == signInCookie
        return nameMatches && owns(domain)
    }

    /// Whether a host only serves signing in.
    func isLoginHost(_ host: String) -> Bool {
        loginHosts.contains(host.lowercased())
    }

    /// Whether a page path is still part of signing in.
    func isLoginPath(_ path: String) -> Bool {
        loginPathPrefixes.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// The website-data record names that belong to this site, which sign-out removes.
    func ownedRecordNames(_ names: [String]) -> [String] {
        names.filter(owns)
    }
}
