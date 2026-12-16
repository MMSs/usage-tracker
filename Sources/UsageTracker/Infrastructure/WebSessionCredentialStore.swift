import Foundation

/// Answers for fields signed in through a web view (`CredentialEntry.webSignIn`)
/// from the web session rather than Keychain; every other field goes to
/// `inner`. The web session's cookies stay in its own data store: this store
/// only reports whether one is signed in, as the placeholder `"signed-in"`.
final class WebSessionCredentialStore: CredentialStoring {
    static let signedInValue = "signed-in"

    private let inner: CredentialStoring
    /// Nil until the session has read its cookies once. An unknown state
    /// answers as signed in, so launch keeps the last report rather than
    /// clearing it; the session reports the real state once it knows.
    private let isSignedIn: () -> Bool?
    private let signOut: () -> Void
    private let webKeys: Set<CredentialKey>

    init(
        inner: CredentialStoring,
        isSignedIn: @escaping () -> Bool?,
        signOut: @escaping () -> Void,
        webKeys: Set<CredentialKey> = WebSessionCredentialStore.registryWebKeys
    ) {
        self.inner = inner
        self.isSignedIn = isSignedIn
        self.signOut = signOut
        self.webKeys = webKeys
    }

    /// Every field of every provider that is signed in through a web view.
    static let registryWebKeys: Set<CredentialKey> = Set(ProviderRegistry.all.flatMap { descriptor in
        descriptor.fields.filter { $0.entry == .webSignIn }.map { CredentialKey(provider: descriptor.id, fieldID: $0.id) }
    })

    func credential(for key: CredentialKey) throws -> String? {
        guard webKeys.contains(key) else {
            return try inner.credential(for: key)
        }

        return isSignedIn() ?? true ? Self.signedInValue : nil
    }

    func hasCredential(for key: CredentialKey) throws -> Bool {
        guard webKeys.contains(key) else {
            return try inner.hasCredential(for: key)
        }

        return isSignedIn() ?? true
    }

    /// Signing in happens in the web view; there is nothing to save.
    func set(_ value: String, for key: CredentialKey) throws {
        guard webKeys.contains(key) else {
            try inner.set(value, for: key)
            return
        }
    }

    func remove(_ key: CredentialKey) throws {
        guard webKeys.contains(key) else {
            try inner.remove(key)
            return
        }

        signOut()
    }
}
