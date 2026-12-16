import Foundation

/// What this Mac shares with the user's other Macs through iCloud: the
/// settings bundle, and usage and credentials provider by provider. Which
/// providers and halves are on always stays per Mac.
struct SyncChoices: Equatable, Sendable {
    /// Appearance, menu-bar visibility, refresh rates, alerts and budgets.
    var sharesSettings: Bool
    /// Each shared provider's credentials go through iCloud Keychain and its
    /// reports, history, fetch turns, session starts and organization choice
    /// through CloudKit, so the Macs take turns asking it.
    var sharedProviders: Set<Provider>
    /// The halves kept on each Mac, from the provider registry. Tests stand
    /// in their own, since no subscription half is shared in production.
    var localOnlyHalves: [Provider: Set<Half>]

    init(
        sharesSettings: Bool = false,
        sharedProviders: Set<Provider> = [],
        localOnlyHalves: [Provider: Set<Half>] = Self.registryLocalOnlyHalves
    ) {
        self.sharesSettings = sharesSettings
        self.sharedProviders = sharedProviders
        self.localOnlyHalves = localOnlyHalves
    }

    static let registryLocalOnlyHalves = Dictionary(
        uniqueKeysWithValues: ProviderRegistry.all.map { ($0.id, $0.localOnlyHalves) }
    )

    static let nothing = SyncChoices()
    static let everything = SyncChoices(sharesSettings: true, sharedProviders: Set(Provider.allCases))

    var isOff: Bool { !sharesSettings && sharedProviders.isEmpty }
    var sharesAnyUsage: Bool { !sharedProviders.isEmpty }

    func sharesUsage(of provider: Provider) -> Bool {
        sharedProviders.contains(provider)
    }

    /// Whether the half's usage goes through iCloud: its provider is shared
    /// and the half is not kept on each Mac.
    func sharesUsage(of target: RefreshTarget) -> Bool {
        sharesUsage(of: target.provider)
            && !(localOnlyHalves[target.provider]?.contains(target.half) ?? false)
    }

    /// Whether the provider's subscription-side history, organization choice
    /// and session starts go through iCloud.
    func sharesSubscriptionData(of provider: Provider) -> Bool {
        sharesUsage(of: RefreshTarget(provider: provider, half: .subscription))
    }

    /// The single choice the app offered before providers were shared one by one.
    init?(legacyMode: String) {
        switch legacyMode {
        case "off": self = .nothing
        case "settingsOnly": self = SyncChoices(sharesSettings: true)
        case "everything": self = .everything
        default: return nil
        }
    }
}
