import Foundation
import Testing
@testable import UsageTracker

final class MemorySyncPreferencesStore: SyncPreferencesStoring {
    var choices: SyncChoices
    let deviceID: String

    init(choices: SyncChoices, deviceID: String) {
        self.choices = choices
        self.deviceID = deviceID
    }
}

extension SyncChoices {
    static let settingsOnly = SyncChoices(sharesSettings: true)
}

/// A clock several Macs share, moved by hand.
final class TestClock: @unchecked Sendable {
    var date = Date(timeIntervalSince1970: 1_800_000_000)

    func advance(_ seconds: TimeInterval) {
        date = date.addingTimeInterval(seconds)
    }
}

/// One simulated Mac: its own app model, stores and fetcher, on a shared iCloud.
@MainActor
struct SimulatedMac {
    let model: AppModel
    let sync: SyncCoordinator
    let transport: InMemorySyncTransport
    let fetcher: StubReportFetcher
    let history: MemoryUsageHistoryStore
    let local: MemoryCredentialStore

    static let openAIAuth = CredentialKey(provider: .openai, fieldID: "auth-json")
    static let anthropicKey = CredentialKey(provider: .anthropic, fieldID: "admin-key")

    /// OpenAI with a pasted, shared subscription half. No subscription half
    /// is shared in production, but the sync of one (history, session
    /// starts, usage) stays covered through this stand-in.
    static let sharedOpenAI: ProviderDescriptor = {
        let openai = ProviderRegistry.descriptor(for: .openai)
        let pasted = CredentialField(
            id: openAIAuth.fieldID,
            half: .subscription,
            title: "Token",
            isMultiline: false,
            helpSteps: [],
            copyChip: nil
        )
        return ProviderDescriptor(
            id: openai.id,
            displayName: openai.displayName,
            capabilities: openai.capabilities,
            fields: [pasted] + openai.apiFields,
            services: openai.services,
            shortWindowID: openai.shortWindowID,
            longWindowID: openai.longWindowID,
            meterNames: openai.meterNames,
            dashboards: openai.dashboards,
            localOnlyHalves: []
        )
    }()

    /// The registry's local-only halves, but OpenAI's subscription half shared, as `sharedOpenAI` is.
    static func localOnlyHalves(_ provider: Provider) -> Set<Half> {
        provider == .openai ? [] : SyncChoices.registryLocalOnlyHalves(provider)
    }

    init(
        _ deviceID: String,
        server: InMemorySyncServer,
        sharedKeychain: MemoryCredentialStore,
        clock: TestClock,
        choices: SyncChoices = .everything,
        report: ProviderReport = makeReport(1)
    ) {
        let now = { clock.date }
        local = MemoryCredentialStore()
        let credentials = SyncingCredentialStore(local: local, shared: sharedKeychain)
        transport = InMemorySyncTransport(server: server)
        sync = SyncCoordinator(
            transport: transport,
            credentials: credentials,
            preferences: MemorySyncPreferencesStore(choices: choices, deviceID: deviceID),
            credentialKeys: [Self.openAIAuth, Self.anthropicKey],
            localOnlyHalves: Self.localOnlyHalves,
            now: now
        )
        fetcher = StubReportFetcher(result: .success(report))
        history = MemoryUsageHistoryStore()

        let shared = ProviderViewModel(
            descriptor: Self.sharedOpenAI,
            subscriptionFetcher: fetcher,
            apiFetcher: nil,
            credentialStore: credentials,
            cache: MemoryReportCache(),
            history: history,
            now: now
        )
        let others = ProviderRegistry.all.filter { $0.id != .openai }.map { descriptor in
            ProviderViewModel(descriptor: descriptor, subscriptionFetcher: nil, apiFetcher: nil, credentialStore: credentials, cache: MemoryReportCache())
        }

        model = AppModel(
            providers: [shared] + others,
            credentialStore: credentials,
            providerSettingsStore: MemoryProviderSettingsStore([.openai: ProviderSettings()]),
            appearanceStore: MemoryMenuBarAppearanceStore(),
            budgetStore: MemoryAPIBudgetStore(),
            loginItem: .stub(),
            sleepObserver: ControllableSleepObserver(),
            networkObserver: ControllableNetworkObserver(),
            sleep: { _ in },
            now: now,
            sync: sync
        )
    }

    /// The half the simulated Macs share: a pasted-credential half, which syncs.
    var sharedHalf: HalfViewModel { model.provider(.openai).subscription! }

    func scheduledRefresh() async {
        await model.refresh(RefreshTarget(provider: .openai, half: .subscription), manual: false)
    }
}

@MainActor
final class RecordingSyncDelegate: SyncApplying {
    var adopted: [RefreshTarget] = []
    var mergedHistory: [Provider] = []
    var organizations: [Provider] = []

    func syncedSettings() -> [SyncedSetting] { [] }
    func applySynced(_ setting: SyncedSetting) {}
    func sharedState(for target: RefreshTarget) -> SharedHalfState? { nil }
    func adoptShared(_ state: SharedHalfState, for target: RefreshTarget) { adopted.append(target) }
    func historySamples(for provider: Provider) -> [String: [UsageSample]] { [:] }
    func mergeHistory(_ samples: [String: [UsageSample]], for provider: Provider) { mergedHistory.append(provider) }
    func selectedOrganization(for provider: Provider) -> String? { nil }
    func adoptOrganization(_ id: String?, for provider: Provider) { organizations.append(provider) }
    func syncedCredentialsChanged() {}
}

@Suite @MainActor struct SyncTests {
    let server = InMemorySyncServer()
    let keychain = MemoryCredentialStore()
    let clock = TestClock()
    let target = RefreshTarget(provider: .openai, half: .subscription)

    init() {
        keychain.values[SimulatedMac.openAIAuth] = "tok"
    }

    private func mac(_ id: String, choices: SyncChoices = .everything, report: ProviderReport = makeReport(1)) async -> SimulatedMac {
        let mac = SimulatedMac(id, server: server, sharedKeychain: keychain, clock: clock, choices: choices, report: report)
        await mac.sync.start()
        return mac
    }

    // MARK: Fetch turns

    @Test func oneMacFetchesAndTheOtherAdoptsItsAnswer() async {
        let first = await mac("A", report: makeReport(42))
        let second = await mac("B")

        await first.scheduledRefresh()
        clock.advance(60)
        await second.scheduledRefresh()

        #expect(first.fetcher.callCount == 1)
        #expect(second.fetcher.callCount == 0)
        #expect(second.sharedHalf.report == makeReport(42))
        #expect(second.sharedHalf.status == .ready)
    }

    @Test func anAnswerOlderThanTheIntervalIsFetchedAgain() async {
        let first = await mac("A")
        let second = await mac("B")

        await first.scheduledRefresh()
        clock.advance(TimeInterval(RefreshInterval.default.seconds))
        await second.scheduledRefresh()

        #expect(second.fetcher.callCount == 1)
    }

    @Test func aMacFetchingNowHoldsTheTurn() async throws {
        let second = await mac("B")
        let lease = FetchLease(device: "A", expiresAt: clock.date.addingTimeInterval(30))
        _ = server.put(SyncRecordName.lease(target), payload: try SyncCoding.encode(lease))

        await second.scheduledRefresh()

        #expect(second.fetcher.callCount == 0)
    }

    @Test func anExpiredTurnIsTakenOver() async throws {
        let second = await mac("B")
        let lease = FetchLease(device: "A", expiresAt: clock.date.addingTimeInterval(-1))
        _ = server.put(SyncRecordName.lease(target), payload: try SyncCoding.encode(lease))

        await second.scheduledRefresh()

        #expect(second.fetcher.callCount == 1)
    }

    @Test func theTurnIsHandedBackAfterAFetch() async throws {
        let first = await mac("A")

        await first.scheduledRefresh()

        let lease = try SyncCoding.decode(FetchLease.self, from: try #require(server.payload(SyncRecordName.lease(target))))
        #expect(lease.expiresAt <= clock.date)
    }

    @Test func withoutICloudEachMacFetchesForItself() async {
        let second = await mac("B")
        server.isReachable = false

        await second.scheduledRefresh()

        #expect(second.fetcher.callCount == 1)
    }

    @Test func aManualRefreshAlwaysAsksAndShares() async {
        let first = await mac("A")
        let second = await mac("B", report: makeReport(77))

        await first.scheduledRefresh()
        clock.advance(10)
        await second.model.refresh(.openai, manual: true)
        await first.sync.pull()

        #expect(second.fetcher.callCount == 1)
        #expect(first.sharedHalf.report == makeReport(77))
    }

    @Test func anUnsharedProviderIsFetchedOnEveryMac() async {
        let first = await mac("A", choices: .settingsOnly)
        let second = await mac("B", choices: .settingsOnly)
        first.local.values[SimulatedMac.openAIAuth] = "a"
        second.local.values[SimulatedMac.openAIAuth] = "b"

        await first.scheduledRefresh()
        await second.scheduledRefresh()

        #expect(first.fetcher.callCount == 1)
        #expect(second.fetcher.callCount == 1)
        #expect(server.payload(SyncRecordName.usage(target)) == nil)
    }

    // MARK: History

    @Test func aMacThatWasAwayGetsTheHistoryItMissed() async {
        let first = await mac("A")
        let sample = UsageSample(date: clock.date, percent: 12)
        first.history.stored = ["weekly": [sample]]

        await first.scheduledRefresh()
        let second = await mac("B")

        #expect(second.history.stored["weekly"]?.contains(sample) == true)
    }

    // MARK: Settings

    @Test func aSettingChangedOnOneMacReachesTheOther() async {
        let first = await mac("A")
        let second = await mac("B")
        var appearance = MenuBarAppearance.default
        appearance.colored.toggle()

        first.model.setGlobalAppearance(appearance)
        await first.sync.pull()
        await second.sync.pull()

        #expect(second.model.globalAppearance == appearance)
    }

    @Test func anAppliedSettingIsNotSentBack() async {
        let first = await mac("A")
        let second = await mac("B")
        var appearance = MenuBarAppearance.default
        appearance.colored.toggle()
        first.model.setGlobalAppearance(appearance)
        await first.sync.pull()
        let saves = server.saveCount

        await second.sync.pull()
        await second.sync.pull()

        #expect(server.saveCount == saves)
    }

    @Test func joiningTakesWhatICloudAlreadyHolds() async {
        let first = await mac("A", choices: .settingsOnly)
        var appearance = MenuBarAppearance.default
        appearance.colored.toggle()
        first.model.setGlobalAppearance(appearance)
        await first.sync.pull()

        let second = await mac("B", choices: .nothing)
        await second.sync.setSharesSettings(true)

        #expect(second.model.globalAppearance == appearance)
    }

    @Test func aProviderSwitchedOffOnOneMacStaysOnOnTheOther() async {
        let first = await mac("A", choices: .settingsOnly)
        let second = await mac("B", choices: .settingsOnly)
        var settings = first.model.settings(for: .openai)
        settings.isEnabled = false
        settings.setEnabled(false, for: .subscription)

        first.model.setSettings(settings, for: .openai)
        await first.sync.pull()
        await second.sync.pull()

        #expect(second.model.settings(for: .openai).isEnabled)
        #expect(second.model.settings(for: .openai).isEnabled(.subscription))
    }

    @Test func aProvidersOtherSettingsStillReachTheOtherMac() async {
        let first = await mac("A", choices: .settingsOnly)
        let second = await mac("B", choices: .settingsOnly)
        var settings = first.model.settings(for: .openai)
        settings.alertsEnabled = false
        settings.setRefreshInterval(.thirtyMinutes, for: .subscription)

        first.model.setSettings(settings, for: .openai)
        await first.sync.pull()
        await second.sync.pull()

        #expect(!second.model.settings(for: .openai).alertsEnabled)
        #expect(second.model.settings(for: .openai).refreshInterval(for: .subscription) == .thirtyMinutes)
    }

    // MARK: Sharing a provider

    @Test func sharingAProviderMovesOnlyItsCredentials() async {
        keychain.values[SimulatedMac.openAIAuth] = nil
        let mac = await mac("A", choices: .nothing)
        mac.local.values[SimulatedMac.openAIAuth] = "a"
        mac.local.values[SimulatedMac.anthropicKey] = "x"

        await mac.sync.setSharesUsage(true, of: .openai)

        #expect(keychain.values[SimulatedMac.openAIAuth] == "a")
        #expect(keychain.values[SimulatedMac.anthropicKey] == nil)
        #expect(mac.sync.choices.sharesUsage(of: .openai))
        #expect(!mac.sync.choices.sharesUsage(of: .anthropic))
    }

    @Test func onlyASharedProviderTakesTurns() async {
        let first = await mac("A", choices: SyncChoices(sharedProviders: [.openai]))
        let second = await mac("B", choices: SyncChoices(sharedProviders: [.anthropic]))
        second.local.values[SimulatedMac.openAIAuth] = "b"

        await first.scheduledRefresh()
        clock.advance(60)
        await second.scheduledRefresh()

        #expect(first.fetcher.callCount == 1)
        #expect(second.fetcher.callCount == 1)
        #expect(server.payload(SyncRecordName.usage(target)) != nil)
    }

    @Test func unsharingAProviderKeepsItsCredentialsHere() async {
        let mac = await mac("A", choices: SyncChoices(sharedProviders: [.openai]))

        await mac.sync.setSharesUsage(false, of: .openai)

        #expect(mac.local.values[SimulatedMac.openAIAuth] == "tok")
        #expect(mac.sync.choices == .nothing)
        #expect(mac.sync.status == .off)
    }

    @Test func nothingSharedTouchesNothing() async {
        let mac = await mac("A", choices: .nothing)
        var appearance = MenuBarAppearance.default
        appearance.colored.toggle()

        mac.model.setGlobalAppearance(appearance)
        await mac.scheduledRefresh()

        #expect(server.entries.isEmpty)
        #expect(mac.transport.prepareCount == 0)
        #expect(mac.sync.status == .off)
    }

    // MARK: Session starts

    @Test func onlyOneMacMayStartASession() async {
        let first = await mac("A")
        let second = await mac("B")

        let firstClaimed = await first.sync.claimSessionStart(.openai, within: 600)
        let secondClaimed = await second.sync.claimSessionStart(.openai, within: 600)
        clock.advance(601)
        let laterClaimed = await second.sync.claimSessionStart(.openai, within: 600)

        #expect(firstClaimed)
        #expect(!secondClaimed)
        #expect(laterClaimed)
    }

    @Test func anthropicSessionStartIsNotClaimed() async {
        let first = await mac("A")

        let claimed = await first.sync.claimSessionStart(.anthropic, within: 600)

        #expect(claimed)
        #expect(server.payload(SyncRecordName.session(.anthropic)) == nil)
    }

    // MARK: Local-only halves

    @Test func anthropicSubscriptionIsNotShared() {
        let choices = SyncChoices.everything

        #expect(!choices.sharesUsage(of: RefreshTarget(provider: .anthropic, half: .subscription)))
        #expect(choices.sharesUsage(of: RefreshTarget(provider: .anthropic, half: .api)))
        #expect(!choices.sharesSubscriptionData(of: .anthropic))
        #expect(!choices.sharesSubscriptionData(of: .cursor))
    }

    @Test func anthropicSubscriptionFetchesLocally() async throws {
        let target = RefreshTarget(provider: .anthropic, half: .subscription)
        let first = await mac("A")
        let state = SharedHalfState(report: makeReport(7), fetchedAt: clock.date, failure: nil, rateLimitedUntil: nil, retriesBlocked: false)
        _ = server.put(SyncRecordName.usage(target), payload: try SyncCoding.encode(SyncEnvelope(device: "Z", stamp: clock.date, body: state)))
        let before = server.entries.keys.sorted()

        let decision = await first.sync.prepareScheduledFetch(target, interval: 600)
        await first.sync.publishRefresh(target)

        #expect(decision == .fetch)
        #expect(server.entries.keys.sorted() == before)
    }

    @Test func ignoresRemoteAnthropicSubscriptionRecords() async throws {
        let first = await mac("A")
        let recorder = RecordingSyncDelegate()
        first.sync.delegate = recorder
        let subscription = RefreshTarget(provider: .anthropic, half: .subscription)
        let api = RefreshTarget(provider: .anthropic, half: .api)
        let state = SharedHalfState(report: makeReport(7), fetchedAt: clock.date, failure: nil, rateLimitedUntil: nil, retriesBlocked: false)
        func put(_ name: String, _ body: some Codable) throws {
            _ = server.put(name, payload: try SyncCoding.encode(SyncEnvelope(device: "Z", stamp: clock.date, body: body)))
        }
        try put(SyncRecordName.usage(subscription), state)
        try put(SyncRecordName.usage(api), state)
        try put(SyncRecordName.history(.anthropic), SharedHistory([:]))
        try put(SyncRecordName.organization(.anthropic), SharedOrganization(id: "org"))

        await first.sync.pull()

        #expect(recorder.adopted == [api])
        #expect(recorder.mergedHistory.isEmpty)
        #expect(recorder.organizations.isEmpty)
    }

    // MARK: Availability

    @Test func aBuildWithoutICloudOffersOnlyOff() {
        let sync = SyncCoordinator(
            transport: nil, credentials: nil,
            preferences: MemorySyncPreferencesStore(choices: .everything, deviceID: "A")
        )

        #expect(sync.choices == .nothing)
        #expect(!sync.canShareSettings)
        #expect(!sync.canShareUsage)
        #expect(sync.settingsUnavailableReason != nil)
    }

    @Test func aProviderWithNothingLeftToShareIsDropped() {
        let preferences = MemorySyncPreferencesStore(choices: SyncChoices(sharedProviders: [.cursor]), deviceID: "A")
        let sync = SyncCoordinator(
            transport: InMemorySyncTransport(server: server),
            credentials: SyncingCredentialStore(local: MemoryCredentialStore(), shared: MemoryCredentialStore()),
            preferences: preferences
        )

        #expect(sync.choices == .nothing)
        #expect(sync.choices.isOff)
        #expect(preferences.choices == .nothing)
    }

    @Test func aProviderWithAShareableHalfIsKept() {
        let sync = SyncCoordinator(
            transport: InMemorySyncTransport(server: server),
            credentials: SyncingCredentialStore(local: MemoryCredentialStore(), shared: MemoryCredentialStore()),
            preferences: MemorySyncPreferencesStore(choices: .everything, deviceID: "A")
        )

        #expect(sync.choices.sharedProviders == [.anthropic, .openai])
        #expect(sync.choices.sharesSettings)
    }

    @Test func signedOutOfICloudSaysSo() async {
        server.account = .noAccount
        let mac = await mac("A")

        #expect(mac.sync.status == .unavailable("Sign in to iCloud in System Settings to sync."))
    }
}

@Suite @MainActor struct SyncSectionTests {
    @Test func theFooterSaysWhatIsSharedAndHowItIsGoing() {
        let nothing = SyncSection.footer(choices: .nothing, status: .off, reason: nil)
        let everything = SyncSection.footer(choices: .everything, status: .upToDate(.now), reason: nil)
        let failing = SyncSection.footer(choices: .settingsOnly, status: .failed("Can't reach iCloud right now."), reason: nil)
        let cursorOnly = SyncSection.footer(choices: SyncChoices(sharedProviders: [.cursor]), status: .upToDate(.now), reason: nil)

        #expect(nothing == "Syncs \(SyncSection.settingsScope) across your Macs through iCloud when on.")
        #expect(everything.hasPrefix("Syncs \(SyncSection.settingsScope), Anthropic API usage and OpenAI API usage across your Macs through iCloud."))
        #expect(!everything.contains("Cursor"))
        #expect(everything.hasSuffix("Up to date."))
        #expect(failing == "Syncs \(SyncSection.settingsScope) across your Macs through iCloud. Can't reach iCloud right now.")
        // Cursor has nothing to share: its only half is signed in on each Mac.
        #expect(!cursorOnly.contains("Cursor"))
    }

    @Test func aBuildThatCannotSyncSaysWhyWhileOff() {
        let footer = SyncSection.footer(choices: .nothing, status: .off, reason: "Builds made from source don't sync.")

        #expect(footer.hasSuffix("Builds made from source don't sync."))
    }
}

@Suite @MainActor struct SettingsOnlyCatchUpTests {
    @Test func aScheduledRefreshPicksUpAnotherMacsSettings() async {
        let server = InMemorySyncServer()
        let keychain = MemoryCredentialStore()
        let clock = TestClock()
        let first = SimulatedMac("A", server: server, sharedKeychain: keychain, clock: clock, choices: .settingsOnly)
        let second = SimulatedMac("B", server: server, sharedKeychain: keychain, clock: clock, choices: .settingsOnly)
        await first.sync.start()
        await second.sync.start()
        var appearance = MenuBarAppearance.default
        appearance.colored.toggle()

        first.model.setGlobalAppearance(appearance)
        await first.sync.pull()
        await second.scheduledRefresh()

        #expect(second.model.globalAppearance == appearance)
    }
}
