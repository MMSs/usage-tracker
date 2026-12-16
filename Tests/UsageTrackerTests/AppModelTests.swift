import Combine
import Foundation
import Testing
@testable import UsageTracker

@Suite @MainActor struct AppModelTests {
    let credentials = MemoryCredentialStore()
    let cache = MemoryReportCache()
    let settingsStore = MemoryProviderSettingsStore()
    let budgets = MemoryAPIBudgetStore()
    let sleeper = ControllableSleeper()
    let notifier = RecordingNotifier()
    let alertStore = MemoryAlertStateStore()
    let fetchers: [Provider: StubReportFetcher] = [
        .cursor: StubReportFetcher(result: .success(makeReport(1))),
        .anthropic: StubReportFetcher(result: .success(makeReport(2))),
        .openai: StubReportFetcher(result: .success(makeReport(3))),
    ]

    private func makeModel(updates: UpdatesModel = UpdatesModel(updater: nil, build: BuildInfo(infoDictionary: nil))) -> AppModel {
        let providers = ProviderRegistry.all.map { descriptor in
            ProviderViewModel(
                descriptor: descriptor,
                subscriptionFetcher: fetchers[descriptor.id],
                apiFetcher: nil,
                credentialStore: credentials, cache: cache
            )
        }

        return AppModel(
            providers: providers,
            credentialStore: credentials,
            providerSettingsStore: settingsStore,
            appearanceStore: MemoryMenuBarAppearanceStore(),
            budgetStore: budgets,
            loginItem: .stub(),
            updates: updates,
            sleepObserver: ControllableSleepObserver(),
            networkObserver: ControllableNetworkObserver(),
            sleep: { [sleeper] duration in await sleeper.sleep(duration) },
            alertMonitor: AlertMonitor(notifier: notifier, store: alertStore)
        )
    }

    private func makeModel(apiFetchers: [Provider: StubReportFetcher]) -> AppModel {
        let providers = ProviderRegistry.all.map { descriptor in
            ProviderViewModel(
                descriptor: descriptor,
                subscriptionFetcher: fetchers[descriptor.id],
                apiFetcher: apiFetchers[descriptor.id],
                credentialStore: credentials, cache: cache
            )
        }

        return AppModel(
            providers: providers,
            credentialStore: credentials,
            providerSettingsStore: settingsStore,
            appearanceStore: MemoryMenuBarAppearanceStore(),
            budgetStore: budgets,
            loginItem: .stub(),
            sleepObserver: ControllableSleepObserver(),
            networkObserver: ControllableNetworkObserver(),
            sleep: { [sleeper] duration in await sleeper.sleep(duration) },
            alertMonitor: AlertMonitor(notifier: notifier, store: alertStore)
        )
    }

    // MARK: Auto-start

    private final class Clock {
        var date = Date(timeIntervalSince1970: 1_000_000)
    }

    private func sessionReport(open: Bool, at date: Date) -> ProviderReport {
        ProviderReport(
            planName: nil,
            windows: [LimitWindow(
                id: "session", label: "Session", percentUsed: 10,
                resetsAt: open ? date.addingTimeInterval(3600) : nil, parentID: nil
            )],
            extras: [],
            spend: nil
        )
    }

    /// A model whose Anthropic subscription half is `starter`, with the clock `clock`.
    private func makeAutoStartModel(
        starter: StubSessionFetcher, clock: Clock, autoStart: Bool = true, apiFetcher: StubReportFetcher? = nil,
        autoStartPauses: AutoStartPauseStoring? = nil
    ) -> AppModel {
        let providers = ProviderRegistry.all.map { descriptor in
            ProviderViewModel(
                descriptor: descriptor,
                subscriptionFetcher: descriptor.id == .anthropic ? starter : fetchers[descriptor.id],
                apiFetcher: descriptor.id == .anthropic ? apiFetcher : nil,
                credentialStore: credentials, cache: cache, now: { clock.date }
            )
        }
        let model = AppModel(
            providers: providers,
            credentialStore: credentials,
            providerSettingsStore: settingsStore,
            appearanceStore: MemoryMenuBarAppearanceStore(),
            budgetStore: budgets,
            loginItem: .stub(),
            sleepObserver: ControllableSleepObserver(),
            networkObserver: ControllableNetworkObserver(),
            sleep: { [sleeper] duration in await sleeper.sleep(duration) },
            now: { clock.date },
            alertMonitor: AlertMonitor(notifier: notifier, store: alertStore),
            autoStartPauses: autoStartPauses
        )
        model.setSettings(ProviderSettings(autoStartSessions: autoStart), for: .anthropic)
        return model
    }

    @Test func autoStartFiresOnAScheduledRefreshWhenTheSessionIsClosed() async {
        configureAll()
        let clock = Clock()
        let starter = StubSessionFetcher(fetchResult: .success(sessionReport(open: false, at: clock.date)))
        let model = makeAutoStartModel(starter: starter, clock: clock)

        await model.refreshAll(manual: false)

        #expect(starter.startCount == 1)
    }

    @Test func autoStartFiresOnAPeriodicRefresh() async {
        configureAll()
        let clock = Clock()
        let starter = StubSessionFetcher(fetchResult: .success(sessionReport(open: false, at: clock.date)))
        let model = makeAutoStartModel(starter: starter, clock: clock)
        model.start()
        await sleeper.waitForSleepCount(1)
        // The initial refresh runs without sleeping; let it finish, then drive a periodic tick.
        await waitUntil { starter.startCount == 1 }
        clock.date.addTimeInterval(AppModel.autoStartInterval)
        sleeper.resume()
        await waitUntil { starter.startCount == 2 }

        #expect(starter.startCount == 2)
    }

    @Test func aPausedProviderIsNotAutoStartedButCanStillBeStartedByHand() async {
        configureAll()
        let clock = Clock()
        let starter = StubSessionFetcher(fetchResult: .success(sessionReport(open: false, at: clock.date)))
        let defaults = UserDefaults(suiteName: "AppModelTests.pause.\(UUID().uuidString)")!
        let pauses = UserDefaultsAutoStartPauseStore(defaults: defaults, version: "1.3.0")
        pauses.recordPageChanged(.anthropic)
        pauses.recordPageChanged(.anthropic)
        let model = makeAutoStartModel(starter: starter, clock: clock, autoStartPauses: pauses)

        await model.refreshAll(manual: false)
        #expect(starter.startCount == 0)

        await model.provider(.anthropic).subscription?.startSession()
        #expect(starter.startCount == 1)
    }

    @Test func autoStartIsOffByDefault() async {
        configureAll()
        let clock = Clock()
        let starter = StubSessionFetcher(fetchResult: .success(sessionReport(open: false, at: clock.date)))
        let model = makeAutoStartModel(starter: starter, clock: clock, autoStart: false)

        await model.refreshAll(manual: false)

        #expect(starter.startCount == 0)
    }

    @Test func autoStartWaitsTenMinutesBetweenAttempts() async {
        configureAll()
        let clock = Clock()
        let starter = StubSessionFetcher(fetchResult: .success(sessionReport(open: false, at: clock.date)))
        // A failed attempt counts too.
        starter.startResults = [.failure(FetchError.transport)]
        let model = makeAutoStartModel(starter: starter, clock: clock)

        await model.refreshAll(manual: false)
        #expect(starter.startCount == 1)

        clock.date.addTimeInterval(9 * 60)
        await model.refreshAll(manual: false)
        #expect(starter.startCount == 1)

        clock.date.addTimeInterval(60)
        await model.refreshAll(manual: false)
        #expect(starter.startCount == 2)
    }

    @Test func aManualStartCountsTowardTheAutoStartWait() async {
        configureAll()
        let clock = Clock()
        let starter = StubSessionFetcher(fetchResult: .success(sessionReport(open: false, at: clock.date)))
        let model = makeAutoStartModel(starter: starter, clock: clock)
        await model.refreshAll(manual: true)

        // The popover's Start session button.
        await model.provider(.anthropic).subscription?.startSession()
        #expect(starter.startCount == 1)

        clock.date.addTimeInterval(5 * 60)
        await model.refreshAll(manual: false)
        #expect(model.provider(.anthropic).sessionIsClosed)
        #expect(starter.startCount == 1)

        clock.date.addTimeInterval(5 * 60)
        await model.refreshAll(manual: false)
        #expect(starter.startCount == 2)
    }

    @Test func autoStartPausesAfterThreeStartsLeaveTheSessionClosed() async {
        configureAll()
        let clock = Clock()
        let starter = StubSessionFetcher(fetchResult: .success(sessionReport(open: false, at: clock.date)))
        let model = makeAutoStartModel(starter: starter, clock: clock)

        for _ in 0..<3 {
            await model.refreshAll(manual: false)
            clock.date.addTimeInterval(AppModel.autoStartInterval)
        }
        #expect(starter.startCount == 3)

        await model.refreshAll(manual: false)
        clock.date.addTimeInterval(AppModel.autoStartInterval)
        await model.refreshAll(manual: false)
        #expect(model.provider(.anthropic).sessionIsClosed)
        #expect(starter.startCount == 3)

        // The Start session button still works.
        await model.provider(.anthropic).subscription?.startSession()
        #expect(starter.startCount == 4)
    }

    @Test func autoStartResumesOnceARefreshSeesTheSessionOpen() async {
        configureAll()
        let clock = Clock()
        let starter = StubSessionFetcher(fetchResult: .success(sessionReport(open: false, at: clock.date)))
        let model = makeAutoStartModel(starter: starter, clock: clock)
        for _ in 0..<4 {
            await model.refreshAll(manual: false)
            clock.date.addTimeInterval(AppModel.autoStartInterval)
        }
        #expect(starter.startCount == 3)

        starter.fetchResult = .success(sessionReport(open: true, at: clock.date))
        await model.refreshAll(manual: true)
        #expect(starter.startCount == 3)

        // The session ran out again: auto-start is back, with a fresh count.
        starter.fetchResult = .success(sessionReport(open: false, at: clock.date))
        for _ in 0..<4 {
            clock.date.addTimeInterval(AppModel.autoStartInterval)
            await model.refreshAll(manual: false)
        }
        #expect(starter.startCount == 6)
    }

    @Test func autoStartSkipsHalvesThatAreNotReady() async {
        configureAll()
        let clock = Clock()
        let starter = StubSessionFetcher(fetchResult: .success(sessionReport(open: false, at: clock.date)))
        let model = makeAutoStartModel(starter: starter, clock: clock)
        await model.refreshAll(manual: true)
        #expect(starter.startCount == 0)

        starter.fetchResult = .failure(.transport)
        clock.date.addTimeInterval(3600)
        await model.refreshAll(manual: false)
        #expect(model.provider(.anthropic).subscription?.status == .error)
        #expect(starter.startCount == 0)

        starter.fetchResult = .failure(.unauthorized)
        clock.date.addTimeInterval(3600)
        await model.refreshAll(manual: false)
        #expect(model.provider(.anthropic).subscription?.status == .expired)
        #expect(starter.startCount == 0)
    }

    @Test func manualRefreshNeverAutoStarts() async {
        configureAll()
        let clock = Clock()
        let starter = StubSessionFetcher(fetchResult: .success(sessionReport(open: false, at: clock.date)))
        let model = makeAutoStartModel(starter: starter, clock: clock)

        await model.refreshAll(manual: true)

        #expect(starter.startCount == 0)
    }

    @Test func anOpenSessionIsNotStarted() async {
        configureAll()
        let clock = Clock()
        let starter = StubSessionFetcher(fetchResult: .success(sessionReport(open: true, at: clock.date)))
        let model = makeAutoStartModel(starter: starter, clock: clock)

        await model.refreshAll(manual: false)

        #expect(starter.startCount == 0)
    }

    @Test func aSwitchedOffSubscriptionHalfIsNotAutoStarted() async {
        configureAll()
        let clock = Clock()
        let starter = StubSessionFetcher(fetchResult: .success(sessionReport(open: false, at: clock.date)))
        let model = makeAutoStartModel(starter: starter, clock: clock)
        await model.refreshAll(manual: true)
        #expect(model.provider(.anthropic).sessionIsClosed)

        var settings = model.settings(for: .anthropic)
        settings.isSubscriptionEnabled = false
        model.setSettings(settings, for: .anthropic)
        await model.refreshAll(manual: false)

        #expect(starter.startCount == 0)
    }

    @Test func aScheduledAPIRefreshNeverAutoStarts() async {
        configureAll()
        credentials.values[CredentialKey(provider: .anthropic, fieldID: "admin-key")] = "adm"
        let clock = Clock()
        let starter = StubSessionFetcher(fetchResult: .success(sessionReport(open: false, at: clock.date)))
        let apiFetcher = StubReportFetcher(result: .success(makeReport(2)))
        let model = makeAutoStartModel(starter: starter, clock: clock, apiFetcher: apiFetcher)
        await model.refreshAll(manual: true)
        #expect(model.provider(.anthropic).sessionIsClosed)

        await model.refresh(RefreshTarget(provider: .anthropic, half: .api), manual: false)

        #expect(apiFetcher.callCount == 2)
        #expect(starter.startCount == 0)

        await model.refresh(RefreshTarget(provider: .anthropic, half: .subscription), manual: false)

        #expect(starter.startCount == 1)
    }

    @Test func aScheduledAPIRefreshLeavesThePlanUsageAlone() async {
        configureAll()
        credentials.values[CredentialKey(provider: .anthropic, fieldID: "admin-key")] = "adm"
        let apiFetcher = StubReportFetcher(result: .success(makeReport(2)))
        let model = makeModel(apiFetchers: [.anthropic: apiFetcher])

        await model.refresh(RefreshTarget(provider: .anthropic, half: .api), manual: false)

        #expect(apiFetcher.callCount == 1)
        #expect(fetchers[.anthropic]?.callCount == 0)
    }

    @Test func aHalfHiddenFromTheMenuBarIsStillScheduledAndFetched() async {
        configureAll()
        credentials.values[CredentialKey(provider: .anthropic, fieldID: "admin-key")] = "adm"
        let apiFetcher = StubReportFetcher(result: .success(makeReport(2)))
        let model = makeModel(apiFetchers: [.anthropic: apiFetcher])
        var settings = ProviderSettings(subscriptionRefreshInterval: .thirtySeconds, apiRefreshInterval: .oneHour)
        settings.setShowsInMenuBar(false, for: .api)
        model.setSettings(settings, for: .anthropic)

        model.start()
        await sleeper.waitForSleepCount(3)
        await settle()

        #expect(sleeper.durations.contains(.seconds(3600)))

        await model.refresh(RefreshTarget(provider: .anthropic, half: .api), manual: false)

        #expect(apiFetcher.callCount >= 1)
        #expect(model.menuBarHalves(for: .anthropic) == MenuBarHalves(subscription: true, api: false))

        model.scheduler.stop()
        sleeper.resume()
    }

    @Test func aSwitchedOffHalfHasNoSchedule() async {
        configureAll()
        credentials.values[CredentialKey(provider: .anthropic, fieldID: "admin-key")] = "adm"
        let model = makeModel(apiFetchers: [.anthropic: StubReportFetcher(result: .success(makeReport(2)))])
        model.setSettings(
            ProviderSettings(subscriptionRefreshInterval: .thirtySeconds, apiRefreshInterval: .oneHour, isAPIEnabled: false),
            for: .anthropic
        )

        model.start()
        await sleeper.waitForSleepCount(3)
        await settle()

        #expect(sleeper.durations.count == 3)
        #expect(!sleeper.durations.contains(.seconds(3600)))

        model.setSettings(
            ProviderSettings(subscriptionRefreshInterval: .thirtySeconds, apiRefreshInterval: .oneHour, isAPIEnabled: true),
            for: .anthropic
        )
        await sleeper.waitForSleepCount(4)

        #expect(sleeper.durations.last == .seconds(3600))

        model.scheduler.stop()
        sleeper.resume()
    }

    private func hotReport(_ percent: Double = 90) -> ProviderReport {
        ProviderReport(
            planName: nil,
            windows: [LimitWindow(
                id: "session", label: "Session", percentUsed: percent,
                resetsAt: Date().addingTimeInterval(3600), parentID: nil
            )],
            extras: [],
            spend: nil
        )
    }

    private func useHotReport(for provider: Provider = .cursor) {
        for (id, fetcher) in fetchers {
            fetcher.result = .success(id == provider ? hotReport() : makeReport(1))
        }
    }

    private func configureAll() {
        for descriptor in ProviderRegistry.all {
            for field in descriptor.subscriptionFields {
                credentials.values[CredentialKey(provider: descriptor.id, fieldID: field.id)] = "secret"
            }
        }
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() {
            await Task.yield()
        }
    }

    @Test func providersFollowRegistryOrder() {
        let model = makeModel()
        #expect(model.providers.map(\.id) == Provider.allCases)
        #expect(model.provider(.openai).id == .openai)
    }

    @Test func menuBarDisplayOrderIsOpenAIAnthropicCursor() {
        #expect(AppModel.menuBarDisplayOrder(Provider.allCases) == [.openai, .anthropic, .cursor])
    }

    @Test func theSetUpItemTakesTheFirstSlot() {
        let model = makeModel()

        #expect(model.showsSetUpItem)
        #expect(model.insertedProviders == [.cursor])
    }

    @Test func listedProvidersFollowTheMenuBarOrder() {
        #expect(makeModel().listedProviders.map(\.id) == [.openai, .anthropic, .cursor])
    }

    @Test func refreshAllFetchesEveryProviderOnce() async {
        configureAll()
        let model = makeModel()

        await model.refreshAll(manual: true)

        for provider in Provider.allCases {
            #expect(fetchers[provider]?.callCount == 1)
        }
    }

    @Test func providerSettingsPersistAndReachTheProvider() {
        let model = makeModel()
        let settings = ProviderSettings(isEnabled: false, subscriptionRefreshInterval: .oneHour, appearanceOverride: nil)

        model.setSettings(settings, for: .cursor)

        #expect(settingsStore.stored[.cursor] == settings)
        #expect(model.settings(for: .cursor) == settings)
        #expect(!model.provider(.cursor).isEnabled)
    }

    @Test func appearanceFallsBackToGlobalUnlessOverridden() {
        let model = makeModel()
        let global = MenuBarAppearance(showText: false, countdown: true, showGraph: true, graphStyle: .bars, colored: false)
        let override = MenuBarAppearance(showText: true, countdown: false, showGraph: false, graphStyle: .rings, colored: true)

        model.setGlobalAppearance(global)
        #expect(model.appearance(for: .cursor) == global)
        #expect(model.appearance(for: .anthropic) == global)

        model.setSettings(ProviderSettings(appearanceOverride: override), for: .cursor)
        #expect(model.appearance(for: .cursor) == override)
        #expect(model.appearance(for: .anthropic) == global)
    }

    @Test func menuBarHalvesFollowEachProvidersSettings() {
        let model = makeModel()
        #expect(model.menuBarHalves(for: .anthropic) == .all)

        var settings = ProviderSettings()
        settings.setShowsInMenuBar(false, for: .api)
        model.setSettings(settings, for: .anthropic)

        #expect(model.menuBarHalves(for: .anthropic) == MenuBarHalves(subscription: true, api: false))
        #expect(model.menuBarHalves(for: .cursor) == .all)
    }

    /// A model reading Anthropic's settings from `defaults`, with both its halves.
    private func makeModel(defaults: UserDefaults) -> AppModel {
        let providers = ProviderRegistry.all.map { descriptor in
            ProviderViewModel(
                descriptor: descriptor,
                subscriptionFetcher: fetchers[descriptor.id],
                apiFetcher: descriptor.id == .anthropic ? StubReportFetcher(result: .success(makeReport(2))) : nil,
                credentialStore: credentials, cache: cache
            )
        }

        return AppModel(
            providers: providers,
            credentialStore: credentials,
            providerSettingsStore: UserDefaultsProviderSettingsStore(defaults: defaults),
            appearanceStore: MemoryMenuBarAppearanceStore(),
            budgetStore: budgets,
            loginItem: .stub(),
            sleepObserver: ControllableSleepObserver(),
            networkObserver: ControllableNetworkObserver(),
            sleep: { [sleeper] duration in await sleeper.sleep(duration) },
            alertMonitor: AlertMonitor(notifier: notifier, store: alertStore)
        )
    }

    @Test func aLegacyHiddenHalfBesideAnUnconfiguredHalfStaysShown() throws {
        configureAll()
        try withIsolatedDefaults { defaults in
            defaults.set(false, forKey: UserDefaultsMenuBarAppearanceStore.showPlanUsageKey)

            let model = makeModel(defaults: defaults)

            // The old item drew plan usage, as the API spend half had no credential to draw.
            #expect(model.menuBarHalves(for: .anthropic) == .all)
            let data = try #require(defaults.data(forKey: UserDefaultsProviderSettingsStore.key(for: .anthropic)))
            let saved = try JSONDecoder().decode(ProviderSettings.self, from: data)
            #expect(saved.showsSubscriptionInMenuBar)
            #expect(UserDefaultsProviderSettingsStore(defaults: defaults).loadSettings(for: .anthropic).legacyHiddenHalves.isEmpty)
        }
    }

    @Test func aFreshInstallStartsWithEveryHalfOff() {
        withIsolatedDefaults { defaults in
            let model = makeModel(defaults: defaults)

            for provider in model.providers {
                let settings = model.settings(for: provider.id)
                #expect(!settings.isSubscriptionEnabled && !settings.isAPIEnabled)
                #expect(provider.subscription?.isEnabled == false)
                #expect(provider.api?.isEnabled != true)
            }
            // Saved, so a credential added later leaves the switch to the user.
            #expect(UserDefaultsProviderSettingsStore(defaults: defaults).loadSettings(for: .cursor).unsetHalves.isEmpty)
        }
    }

    @Test func aHalfThatAlreadyHoldsACredentialStaysOn() {
        configureAll()
        withIsolatedDefaults { defaults in
            let model = makeModel(defaults: defaults)

            #expect(model.settings(for: .cursor).isSubscriptionEnabled)
            #expect(model.settings(for: .anthropic).isSubscriptionEnabled)
            #expect(!model.settings(for: .anthropic).isAPIEnabled, "no admin key")
            #expect(model.insertedProviders == [.cursor, .anthropic, .openai])
        }
    }

    @Test func aLegacyHiddenHalfBesideAConfiguredHalfStaysHidden() {
        configureAll()
        credentials.values[CredentialKey(provider: .anthropic, fieldID: "admin-key")] = "adm"
        withIsolatedDefaults { defaults in
            defaults.set(false, forKey: UserDefaultsMenuBarAppearanceStore.showPlanUsageKey)

            let model = makeModel(defaults: defaults)

            #expect(model.menuBarHalves(for: .anthropic) == MenuBarHalves(subscription: false, api: true))
            // Saved once, so a credential removed later does not bring it back.
            let store = UserDefaultsProviderSettingsStore(defaults: defaults)
            #expect(store.loadSettings(for: .anthropic).legacyHiddenHalves.isEmpty)
            #expect(!store.settings(for: .anthropic).showsSubscriptionInMenuBar)
        }
    }

    @Test func onlyTheLeftmostItemCarriesTheUpdateDot() {
        configureAll()
        let updater = FakeSoftwareUpdater()
        let model = makeModel(updates: UpdatesModel(updater: updater, build: BuildInfo(infoDictionary: nil)))

        #expect(model.updateBadgeProvider == nil, "nothing pending")

        updater.pendingSubject.send(true)
        // Display order is registry order reversed, so OpenAI sits leftmost.
        #expect(model.updateBadgeProvider == .openai)

        model.setSettings(ProviderSettings(isEnabled: false), for: .openai)
        #expect(model.updateBadgeProvider == .anthropic, "moves to the next visible item")

        updater.pendingSubject.send(false)
        #expect(model.updateBadgeProvider == nil)
    }

    @Test func theSetUpItemCarriesNoUpdateDot() {
        let updater = FakeSoftwareUpdater()
        updater.pendingSubject.send(true)
        let model = makeModel(updates: UpdatesModel(updater: updater, build: BuildInfo(infoDictionary: nil)))

        #expect(model.showsSetUpItem)
        #expect(model.updateBadgeProvider == nil)
    }

    @Test func disabledProvidersAreNeitherInsertedNorRefreshed() async {
        configureAll()
        let model = makeModel()

        model.setSettings(ProviderSettings(isEnabled: false), for: .anthropic)
        await model.refreshAll(manual: true)

        #expect(model.insertedProviders == [.cursor, .openai])
        #expect(fetchers[.anthropic]?.callCount == 0)
        #expect(fetchers[.cursor]?.callCount == 1)
    }

    @Test func enablingAProviderRefreshesItAtOnce() async {
        configureAll()
        let model = makeModel()
        model.setSettings(ProviderSettings(isEnabled: false), for: .cursor)

        model.setSettings(ProviderSettings(isEnabled: true), for: .cursor)
        await waitUntil { fetchers[.cursor]?.callCount == 1 }

        #expect(fetchers[.cursor]?.callCount == 1)

        model.setSettings(ProviderSettings(isEnabled: true, subscriptionRefreshInterval: .oneHour), for: .cursor)
        await settle()

        #expect(fetchers[.cursor]?.callCount == 1, "a change while already enabled does not refetch")
    }

    @Test func turningOnTheAPIHalfRefreshesOnlyIt() async {
        configureAll()
        credentials.values[CredentialKey(provider: .anthropic, fieldID: "admin-key")] = "adm"
        let clock = Clock()
        let starter = StubSessionFetcher(fetchResult: .success(sessionReport(open: false, at: clock.date)))
        let apiFetcher = StubReportFetcher(result: .success(makeReport(2)))
        let model = makeAutoStartModel(starter: starter, clock: clock, apiFetcher: apiFetcher)
        model.setSettings(ProviderSettings(isAPIEnabled: false, autoStartSessions: true), for: .anthropic)
        await settle()

        model.setSettings(ProviderSettings(isAPIEnabled: true, autoStartSessions: true), for: .anthropic)
        await waitUntil { apiFetcher.callCount == 1 }
        await settle()

        #expect(apiFetcher.callCount == 1)
        #expect(starter.fetchCount == 0)
        #expect(starter.startCount == 0)
    }

    @Test func turningOnAProviderRefreshesBothHalves() async {
        configureAll()
        credentials.values[CredentialKey(provider: .anthropic, fieldID: "admin-key")] = "adm"
        let apiFetcher = StubReportFetcher(result: .success(makeReport(2)))
        let model = makeModel(apiFetchers: [.anthropic: apiFetcher])
        model.setSettings(ProviderSettings(isEnabled: false), for: .anthropic)
        await settle()

        model.setSettings(ProviderSettings(isEnabled: true), for: .anthropic)
        await waitUntil { apiFetcher.callCount == 1 && fetchers[.anthropic]?.callCount == 1 }

        #expect(apiFetcher.callCount == 1)
        #expect(fetchers[.anthropic]?.callCount == 1)
    }

    @Test func turningOnAProviderSkipsItsOffHalf() async {
        configureAll()
        credentials.values[CredentialKey(provider: .anthropic, fieldID: "admin-key")] = "adm"
        let apiFetcher = StubReportFetcher(result: .success(makeReport(2)))
        let model = makeModel(apiFetchers: [.anthropic: apiFetcher])
        model.setSettings(ProviderSettings(isEnabled: false, isAPIEnabled: false), for: .anthropic)
        await settle()

        model.setSettings(ProviderSettings(isEnabled: true, isAPIEnabled: false), for: .anthropic)
        await waitUntil { fetchers[.anthropic]?.callCount == 1 }
        await settle()

        #expect(fetchers[.anthropic]?.callCount == 1)
        #expect(apiFetcher.callCount == 0)
    }

    @Test func aDisabledHalfIsNeitherShownNorFetched() async {
        configureAll()
        let model = makeModel()

        model.setSettings(ProviderSettings(isSubscriptionEnabled: false), for: .cursor)
        await model.refreshAll(manual: true)

        #expect(model.provider(.cursor).snapshot(.subscription) == nil)
        #expect(!model.provider(.cursor).hasActiveHalf)
        #expect(model.insertedProviders == [.anthropic, .openai])
        #expect(fetchers[.cursor]?.callCount == 0)

        model.setSettings(ProviderSettings(isSubscriptionEnabled: true), for: .cursor)
        await waitUntil { fetchers[.cursor]?.callCount == 1 }

        #expect(model.provider(.cursor).snapshot(.subscription) != nil)
        #expect(model.insertedProviders == [.cursor, .anthropic, .openai])
    }

    @Test func disablingEveryConfiguredProviderLeavesTheMenuBarEmpty() {
        credentials.values[CredentialKey(provider: .cursor, fieldID: "cursor-sign-in")] = WebSessionCredentialStore.signedInValue
        let model = makeModel()

        model.setSettings(ProviderSettings(isEnabled: false), for: .cursor)

        #expect(model.insertedProviders == [])
    }

    @Test func startPerformsLaunchRefreshOnlyOnce() async {
        configureAll()
        let model = makeModel()

        model.start()
        await waitUntil { Provider.allCases.allSatisfy { fetchers[$0]?.callCount == 1 } }
        for provider in Provider.allCases {
            #expect(fetchers[provider]?.callCount == 1)
        }

        model.start()
        model.start()
        await settle()
        for provider in Provider.allCases {
            #expect(fetchers[provider]?.callCount == 1)
        }

        model.scheduler.stop()
        sleeper.resume()
    }

    @Test func insertedProvidersFallsBackToFirstProviderWhenNothingIsConfigured() {
        let model = makeModel()
        #expect(model.showsSetUpItem)
        #expect(model.insertedProviders == [.cursor])
    }

    @Test func aConfiguredProviderReplacesTheSetUpItemEvenWhenSwitchedOff() {
        credentials.values[CredentialKey(provider: .cursor, fieldID: "cursor-sign-in")] = WebSessionCredentialStore.signedInValue
        let model = makeModel()

        #expect(!model.showsSetUpItem)

        model.setSettings(ProviderSettings(isEnabled: false), for: .cursor)
        #expect(!model.showsSetUpItem)
    }

    @Test func anEnabledPlanWithNoSignInGetsAnItemThatAsksForOne() throws {
        let model = makeModel()
        model.setSettings(ProviderSettings(isAPIEnabled: false), for: .anthropic)

        #expect(!model.showsSetUpItem)
        #expect(model.insertedProviders == [.anthropic])
        let item = try #require(model.providers.first { $0.id == .anthropic }?.snapshot(.subscription))
        #expect(item.status == .needsSignIn)

        model.setSettings(ProviderSettings(isSubscriptionEnabled: false, isAPIEnabled: false), for: .anthropic)
        #expect(model.showsSetUpItem)
    }

    @Test func insertedProvidersContainsOnlyConfiguredProviders() {
        credentials.values[CredentialKey(provider: .anthropic, fieldID: "admin-key")] = "secret"
        let model = makeModel(apiFetchers: [.anthropic: StubReportFetcher(result: .success(makeReport(2)))])
        #expect(model.insertedProviders == [.anthropic])
    }

    @Test func settingABudgetPublishesAndClearingRemovesIt() {
        let model = makeModel()
        var changes = 0
        let subscription = model.objectWillChange.sink { changes += 1 }
        defer { subscription.cancel() }

        #expect(model.budget(for: .anthropic) == nil)

        model.setBudget(50, for: .anthropic)

        #expect(model.budget(for: .anthropic) == 50)
        #expect(model.budget(for: .cursor) == nil)
        #expect(changes == 1)

        model.setBudget(nil, for: .anthropic)

        #expect(model.budget(for: .anthropic) == nil)
        #expect(changes == 2)
    }

    @Test func budgetsAlreadyStoredAreAvailableAtLaunch() {
        budgets.setBudget(20, for: .anthropic)

        let model = makeModel()

        #expect(model.budget(for: .anthropic) == 20)
    }

    @Test func aBudgetIsPersistedToTheStore() {
        let model = makeModel()

        model.setBudget(35, for: .anthropic)

        #expect(budgets.budget(for: .anthropic) == 35)
    }

    @Test(arguments: [Decimal(0), Decimal(-5)])
    func aBudgetTheStoreRejectsReadsBackAsNone(budget: Decimal) {
        withIsolatedDefaults { defaults in
            let model = AppModel(
                providers: ProviderRegistry.all.map { descriptor in
                    ProviderViewModel(
                        descriptor: descriptor,
                        subscriptionFetcher: nil,
                        apiFetcher: nil,
                        credentialStore: credentials, cache: cache
                    )
                },
                credentialStore: credentials,
                providerSettingsStore: settingsStore,
                appearanceStore: MemoryMenuBarAppearanceStore(),
                budgetStore: UserDefaultsAPIBudgetStore(defaults: defaults),
                loginItem: .stub(),
                sleepObserver: ControllableSleepObserver(),
                networkObserver: ControllableNetworkObserver()
            )
            model.setBudget(40, for: .anthropic)
            #expect(model.budget(for: .anthropic) == 40)

            model.setBudget(budget, for: .anthropic)

            #expect(model.budget(for: .anthropic) == nil)
        }
    }

    // MARK: Session reset alert

    private var sessionAlerts: [UsageAlert] {
        notifier.delivered.filter { $0.key.contains(".session.") }
    }

    /// A model that has seen an open Anthropic session, then the clock passes its
    /// reset and the fetcher reports the session closed.
    private func makeEndedSessionModel(
        autoStart: Bool = false, clock: Clock
    ) async -> (model: AppModel, starter: StubSessionFetcher) {
        configureAll()
        let starter = StubSessionFetcher(fetchResult: .success(sessionReport(open: true, at: clock.date)))
        let model = makeAutoStartModel(starter: starter, clock: clock, autoStart: autoStart)
        await model.refreshAll(manual: false)
        clock.date.addTimeInterval(3601)
        starter.fetchResult = .success(sessionReport(open: false, at: clock.date))

        return (model, starter)
    }

    private let scheduledSubscription = RefreshTarget(provider: .anthropic, half: .subscription)

    @Test func aSessionResetAlertsOnce() async {
        let clock = Clock()
        let (model, _) = await makeEndedSessionModel(clock: clock)

        await model.refresh(scheduledSubscription, manual: false)
        await model.refresh(scheduledSubscription, manual: false)

        #expect(sessionAlerts.map(\.title) == ["Anthropic session reset"])
        #expect(sessionAlerts.map(\.body) == ["You're back to 0%."])
    }

    @Test func theLaunchRefreshAlertsAnEndedSessionToo() async {
        let clock = Clock()
        let (model, _) = await makeEndedSessionModel(clock: clock)

        await model.refreshAll(manual: false)
        await model.refreshAll(manual: false)

        #expect(sessionAlerts.map(\.body) == ["You're back to 0%."])
    }

    @Test func autoStartMakesItOneCombinedAlert() async {
        let clock = Clock()
        let (model, starter) = await makeEndedSessionModel(autoStart: true, clock: clock)
        starter.afterStart = { [clock] in
            starter.fetchResult = .success(self.sessionReport(open: true, at: clock.date))
        }

        await model.refresh(scheduledSubscription, manual: false)

        #expect(starter.startCount == 1)
        #expect(sessionAlerts.map(\.body) == ["New session started."])
    }

    @Test func aFailedAutoStartKeepsThePlainAlert() async {
        let clock = Clock()
        let (model, starter) = await makeEndedSessionModel(autoStart: true, clock: clock)

        await model.refresh(scheduledSubscription, manual: false)

        #expect(starter.startCount == 1)
        #expect(sessionAlerts.map(\.body) == ["You're back to 0%."])
    }

    @Test func aManualRefreshPostsThePlainAlert() async {
        let clock = Clock()
        let (model, starter) = await makeEndedSessionModel(autoStart: true, clock: clock)

        await model.refresh(.anthropic, manual: true)

        #expect(starter.startCount == 0)
        #expect(sessionAlerts.map(\.body) == ["You're back to 0%."])
    }

    @Test func aNewerWindowSaysANewSessionStarted() async {
        let clock = Clock()
        let (model, starter) = await makeEndedSessionModel(clock: clock)
        // Used elsewhere since: a newer session is already running.
        starter.fetchResult = .success(sessionReport(open: true, at: clock.date))

        await model.refresh(scheduledSubscription, manual: false)
        await model.refresh(scheduledSubscription, manual: false)

        #expect(starter.startCount == 0)
        #expect(sessionAlerts.map(\.body) == ["New session started."])
    }

    @Test(arguments: [true, false])
    func aSessionThatEndedWhileOffDoesNotAlertWhenBackOn(wholeProvider: Bool) async {
        let clock = Clock()
        let (model, starter) = await makeEndedSessionModel(clock: clock)
        var settings = model.settings(for: .anthropic)

        if wholeProvider {
            settings.isEnabled = false
        } else {
            settings.isSubscriptionEnabled = false
        }
        model.setSettings(settings, for: .anthropic)
        if wholeProvider {
            settings.isEnabled = true
        } else {
            settings.isSubscriptionEnabled = true
        }
        model.setSettings(settings, for: .anthropic)
        await waitUntil { starter.fetchCount == 2 }
        await model.refresh(scheduledSubscription, manual: false)

        #expect(sessionAlerts.isEmpty)
    }

    @Test func theSessionKindGatesIt() async {
        let clock = Clock()
        let (model, _) = await makeEndedSessionModel(clock: clock)
        model.setAlertKind(.session, enabled: false)

        await model.refreshAll(manual: false)
        model.setAlertKind(.session, enabled: true)
        await model.refreshAll(manual: false)

        #expect(sessionAlerts.isEmpty)
    }

    @Test func cursorNeverPostsASessionAlert() async {
        configureAll()
        let clock = Clock()
        fetchers[.cursor]?.result = .success(sessionReport(open: true, at: clock.date))
        let starter = StubSessionFetcher(fetchResult: .success(sessionReport(open: true, at: clock.date)))
        let model = makeAutoStartModel(starter: starter, clock: clock)
        await model.refreshAll(manual: false)
        clock.date.addTimeInterval(3601)
        fetchers[.cursor]?.result = .success(sessionReport(open: false, at: clock.date))
        starter.fetchResult = .success(sessionReport(open: true, at: clock.date))

        await model.refreshAll(manual: false)

        #expect(sessionAlerts.filter { $0.title.hasPrefix("Cursor") }.isEmpty)
    }

    @Test func aRefreshEvaluatesAlertsForReadyHalves() async {
        configureAll()
        useHotReport()
        let model = makeModel()

        await model.refreshAll(manual: false)

        #expect(notifier.delivered.map { $0.key.hasSuffix(".80") } == [true])
    }

    @Test func providerAlertsOffDeliversNothing() async {
        configureAll()
        useHotReport()
        let model = makeModel()
        var settings = model.settings(for: .cursor)
        settings.alertsEnabled = false
        model.setSettings(settings, for: .cursor)

        await model.refreshAll(manual: false)

        #expect(notifier.delivered.isEmpty)
    }

    @Test func masterAlertsOffDeliversNothing() async {
        configureAll()
        useHotReport()
        let model = makeModel()
        model.setAlertsEnabled(false)

        await model.refreshAll(manual: false)

        #expect(notifier.delivered.isEmpty)
        #expect(!alertStore.isEnabled)
    }

    @Test func startAsksForPermissionWhenAlertsAreOn() {
        let model = makeModel()

        model.start()

        #expect(notifier.authorizationRequests == 1)
    }

    @Test func startDoesNotAskWhenEveryKindIsOff() {
        for kind in AlertKind.allCases {
            alertStore.setEnabled(false, for: kind)
        }
        let model = makeModel()

        model.start()

        #expect(notifier.authorizationRequests == 0)
    }

    @Test func startDoesNotAskWhenTheMasterIsOff() {
        alertStore.isEnabled = false
        let model = makeModel()

        model.start()

        #expect(notifier.authorizationRequests == 0)
    }

    @Test func turningAKindOnAsks() {
        alertStore.setEnabled(false, for: .failures)
        let model = makeModel()

        model.setAlertKind(.failures, enabled: true)

        #expect(model.alertKinds.contains(.failures))
        #expect(alertStore.isEnabled(.failures))
        #expect(notifier.authorizationRequests == 1)
    }

    @Test func usageAlertsFollowTheirKind() async {
        configureAll()
        useHotReport()
        let model = makeModel()
        model.setAlertKind(.usage, enabled: false)

        await model.refreshAll(manual: false)

        #expect(notifier.delivered.isEmpty)
        #expect(!alertStore.keys.isEmpty)

        model.setAlertKind(.usage, enabled: true)
        await model.refreshAll(manual: false)

        #expect(notifier.delivered.isEmpty)
    }

    @Test func aSwitchedOffHalfDoesNotAlertFromItsKeptReport() async {
        configureAll()
        useHotReport()
        let model = makeModel()
        var settings = model.settings(for: .cursor)
        settings.alertsEnabled = false
        model.setSettings(settings, for: .cursor)

        // A hot report is kept, with its alert keys forgotten so only the
        // switched-off half can keep the next pass quiet.
        await model.refreshAll(manual: false)
        for key in alertStore.keys {
            alertStore.clearDelivered(key)
        }
        settings.alertsEnabled = true
        settings.isSubscriptionEnabled = false
        model.setSettings(settings, for: .cursor)

        await model.refreshAll(manual: false)

        #expect(model.provider(.cursor).subscription?.status == .ready)
        #expect(notifier.delivered.isEmpty)
    }

    @Test func aFailedRefreshDoesNotAlertFromItsKeptReport() async {
        configureAll()
        useHotReport()
        let model = makeModel()
        var settings = model.settings(for: .cursor)
        settings.alertsEnabled = false
        model.setSettings(settings, for: .cursor)

        // A hot report is kept, with its alert keys forgotten so only the
        // status guard can keep the next pass quiet.
        await model.refreshAll(manual: false)
        for key in alertStore.keys {
            alertStore.clearDelivered(key)
        }
        settings.alertsEnabled = true
        model.setSettings(settings, for: .cursor)
        fetchers[.cursor]?.result = .failure(.transport)

        await model.refreshAll(manual: false)

        #expect(model.provider(.cursor).subscription?.report != nil)
        #expect(model.provider(.cursor).subscription?.status != .ready)
        #expect(notifier.delivered.isEmpty)
    }

    // MARK: Refresh failure alert

    private var failureAlerts: [UsageAlert] {
        notifier.delivered.filter { $0.key.hasSuffix(".failure") }
    }

    @Test func aProviderRefreshReportsSuccess() async {
        configureAll()
        let model = makeModel()

        let succeeded = await model.refresh(.cursor, manual: true)

        #expect(succeeded)
    }

    @Test func aProviderRefreshReportsFailure() async {
        configureAll()
        let model = makeModel()
        fetchers[.cursor]?.result = .failure(.unauthorized)

        let failed = await model.refresh(.cursor, manual: true)
        #expect(!failed)

        fetchers[.cursor]?.result = .success(makeReport(1))
        let recovered = await model.refresh(.cursor, manual: true)
        #expect(recovered)
    }

    @Test func aProviderRefreshIgnoresAnOldFailure() async {
        configureAll()
        let clock = Clock()
        let providers = ProviderRegistry.all.map { descriptor in
            ProviderViewModel(
                descriptor: descriptor,
                subscriptionFetcher: fetchers[descriptor.id],
                apiFetcher: nil,
                credentialStore: credentials, cache: cache, now: { clock.date }
            )
        }
        let model = AppModel(
            providers: providers,
            credentialStore: credentials,
            providerSettingsStore: settingsStore,
            appearanceStore: MemoryMenuBarAppearanceStore(),
            budgetStore: budgets,
            loginItem: .stub(),
            sleepObserver: ControllableSleepObserver(),
            networkObserver: ControllableNetworkObserver(),
            sleep: { [sleeper] duration in await sleeper.sleep(duration) },
            now: { clock.date }
        )
        fetchers[.cursor]?.result = .failure(.unauthorized)
        await model.refresh(.cursor, manual: true)

        // A cancelled fetch keeps the earlier failure, which this refresh did not record.
        clock.date.addTimeInterval(60)
        fetchers[.cursor]?.thrownError = CancellationError()
        let ignored = await model.refresh(.cursor, manual: true)
        #expect(model.provider(.cursor).subscription?.lastFailure != nil)
        #expect(ignored)

        fetchers[.cursor]?.thrownError = nil
        clock.date.addTimeInterval(60)
        let failed = await model.refresh(.cursor, manual: true)
        #expect(!failed)
    }

    @Test func aFailingHalfAlertsOncePerStreak() async {
        configureAll()
        let model = makeModel()
        model.setAlertKind(.failures, enabled: true)
        fetchers[.cursor]?.result = .failure(.unauthorized)

        await model.refreshAll(manual: false)
        await model.refresh(RefreshTarget(provider: .cursor, half: .subscription), manual: true)
        await model.refresh(RefreshTarget(provider: .cursor, half: .subscription), manual: true)

        #expect(failureAlerts.map(\.title) == ["Cursor plan usage couldn't refresh"])
        #expect(failureAlerts.map(\.body) == ["Credential expired."])

        fetchers[.cursor]?.result = .success(makeReport(1))
        await model.refresh(RefreshTarget(provider: .cursor, half: .subscription), manual: true)
        fetchers[.cursor]?.result = .failure(.unauthorized)
        await model.refresh(RefreshTarget(provider: .cursor, half: .subscription), manual: true)

        #expect(failureAlerts.count == 2)
    }

    @Test func aProviderRefreshAlertsForEachFailingHalf() async {
        configureAll()
        credentials.values[CredentialKey(provider: .anthropic, fieldID: "admin-key")] = "adm"
        let apiFetcher = StubReportFetcher(result: .failure(.httpStatus(500)))
        let model = makeModel(apiFetchers: [.anthropic: apiFetcher])
        model.setAlertKind(.failures, enabled: true)
        fetchers[.anthropic]?.result = .failure(.unauthorized)

        await model.refresh(.anthropic, manual: true)

        #expect(Set(failureAlerts.map(\.key)) == ["anthropic.subscription.failure", "anthropic.api.failure"])
        #expect(fetchers[.cursor]?.callCount == 0)
    }

    @Test(arguments: [true, false])
    func aStreakEndsWhenTheHalfIsSwitchedOff(wholeProvider: Bool) async {
        configureAll()
        let model = makeModel()
        model.setAlertKind(.failures, enabled: true)
        let target = RefreshTarget(provider: .cursor, half: .subscription)
        fetchers[.cursor]?.result = .failure(.unauthorized)
        await model.refresh(target, manual: true)
        var settings = model.settings(for: .cursor)

        if wholeProvider {
            settings.isEnabled = false
        } else {
            settings.isSubscriptionEnabled = false
        }
        model.setSettings(settings, for: .cursor)
        if wholeProvider {
            settings.isEnabled = true
        } else {
            settings.isSubscriptionEnabled = true
        }
        model.setSettings(settings, for: .cursor)
        await model.refresh(target, manual: true)

        #expect(failureAlerts.count == 2)
    }

    @Test func offlineFailuresNeverAlert() async {
        configureAll()
        let model = makeModel()
        model.setAlertKind(.failures, enabled: true)
        fetchers[.cursor]?.result = .failure(.offline)

        await model.refreshAll(manual: false)

        #expect(failureAlerts.isEmpty)
    }

    @Test func aTimeoutAlerts() async {
        configureAll()
        let model = makeModel()
        model.setAlertKind(.failures, enabled: true)
        fetchers[.cursor]?.result = .failure(.transport)

        await model.refreshAll(manual: false)

        #expect(failureAlerts.map(\.body) == ["Couldn't reach the server."])
    }

    @Test func goingOfflineDoesNotEndAStreak() async {
        configureAll()
        let model = makeModel()
        model.setAlertKind(.failures, enabled: true)
        let target = RefreshTarget(provider: .cursor, half: .subscription)
        fetchers[.cursor]?.result = .failure(.unauthorized)
        await model.refresh(target, manual: true)
        fetchers[.cursor]?.result = .failure(.offline)
        await model.refresh(target, manual: true)
        fetchers[.cursor]?.result = .failure(.unauthorized)
        await model.refresh(target, manual: true)

        #expect(failureAlerts.count == 1)
    }

    @Test func theFailuresKindGatesIt() async {
        configureAll()
        let model = makeModel()
        fetchers[.cursor]?.result = .failure(.unauthorized)

        await model.refreshAll(manual: false)

        #expect(failureAlerts.isEmpty)
    }

    @Test func eachHalfHasItsOwnStreak() async {
        configureAll()
        credentials.values[CredentialKey(provider: .anthropic, fieldID: "admin-key")] = "adm"
        let apiFetcher = StubReportFetcher(result: .failure(.httpStatus(500)))
        let model = makeModel(apiFetchers: [.anthropic: apiFetcher])
        model.setAlertKind(.failures, enabled: true)
        fetchers[.anthropic]?.result = .failure(.unauthorized)

        await model.refreshAll(manual: false)
        await model.refresh(RefreshTarget(provider: .anthropic, half: .api), manual: true)

        #expect(Set(failureAlerts.map(\.key)) == ["anthropic.subscription.failure", "anthropic.api.failure"])
        #expect(failureAlerts.count == 2)

        fetchers[.anthropic]?.result = .success(makeReport(2))
        await model.refresh(RefreshTarget(provider: .anthropic, half: .subscription), manual: true)
        fetchers[.anthropic]?.result = .failure(.unauthorized)
        await model.refresh(RefreshTarget(provider: .anthropic, half: .subscription), manual: true)
        await model.refresh(RefreshTarget(provider: .anthropic, half: .api), manual: true)

        #expect(failureAlerts.count == 3, "only the plan usage half started a new streak")
    }
}

/// The claude.ai sign-in wiring: what the Anthropic subscription half does
/// when the web session learns or changes its sign-in state. `signedIn`
/// plays the store's answer: the remembered state until the first cookie
/// read, the session's after.
@Suite @MainActor final class WebSignInWiringTests {
    private final class StubUsage: AnthropicUsageFetching {
        var forgetCount = 0
        var fetchCount = 0
        var error: FetchError = .unauthorized

        func organizations() -> [AnthropicOrganizationsResponse.Organization] { [] }
        func forgetOrganizations() { forgetCount += 1 }
        func fetchSubscription(organizationID: String?) async throws -> AnthropicSubscriptionSnapshot {
            fetchCount += 1
            throw error
        }
        func startSession(organizationID: String?, model: String) async throws { throw error }
    }

    let now = Date(timeIntervalSince1970: 1_000_000)
    let inner = MemoryCredentialStore()
    let cache = MemoryReportCache()
    let history = MemoryUsageHistoryStore()
    let selections = MemoryOrganizationSelectionStore()
    private let usage = StubUsage()
    let api = StubReportFetcher(result: .success(makeReport(7)))
    var signedIn = false

    private func makeProvider() -> ProviderViewModel {
        let store = WebSessionCredentialStore(inner: inner, isSignedIn: { [unowned self] _ in signedIn }, signOut: { _ in })
        let now = now
        return ProviderViewModel(
            descriptor: ProviderRegistry.descriptor(for: .anthropic),
            subscriptionFetcher: AnthropicSubscriptionReportService(
                service: usage, selectionStore: selections, models: StubSessionModelStore()
            ),
            apiFetcher: api,
            credentialStore: store, cache: cache, history: history, now: { now }
        )
    }

    private func seedCache() {
        cache.store(CachedReport(report: makeReport(42), fetchedAt: now), provider: .anthropic, half: .subscription)
        selections.selections[.anthropic] = "org-a"
    }

    private func makeModel(session: WebSession) -> AppModel {
        AppModel(
            providers: [makeProvider()],
            credentialStore: inner,
            providerSettingsStore: MemoryProviderSettingsStore(),
            appearanceStore: MemoryMenuBarAppearanceStore(),
            budgetStore: MemoryAPIBudgetStore(),
            loginItem: .stub(),
            sleepObserver: ControllableSleepObserver(),
            networkObserver: ControllableNetworkObserver(),
            webSessions: [.anthropic: session],
            claudeUsage: usage
        )
    }

    private func makeSession() -> WebSession {
        WebSession(
            site: .claude, dataStore: .nonPersistent(), loadFinished: AsyncStream { _ in }, evaluate: { _, _ in nil }, isOnline: { true }
        )
    }

    @Test func theModelPublishesTheSessionsSignIn() {
        defer { UserDefaults.standard.removeObject(forKey: AppModel.webSignedInKey(for: .anthropic)) }
        let session = makeSession()
        let model = makeModel(session: session)
        #expect(model.webSignInState(for: .anthropic) == nil)

        signedIn = true
        session.updateSignIn(true)
        #expect(model.webSignInState(for: .anthropic) == true)
        #expect(UserDefaults.standard.object(forKey: "webSignedIn.anthropic") as? Bool == true)

        session.updateSignIn(false)
        #expect(model.webSignInState(for: .anthropic) == false)
        #expect(model.webSignInState(for: .cursor) == nil)
    }

    @Test func claudeHintMigratesToPerProviderKey() {
        withIsolatedDefaults { defaults in
            defaults.set(true, forKey: "claudeSignedIn")

            AppModel.migrateSignInHint(defaults: defaults)
            #expect(defaults.object(forKey: "webSignedIn.anthropic") as? Bool == true)
            #expect(defaults.object(forKey: "claudeSignedIn") == nil)

            // Once: a later value under the new key is not overwritten.
            defaults.set(false, forKey: "webSignedIn.anthropic")
            AppModel.migrateSignInHint(defaults: defaults)
            #expect(defaults.object(forKey: "webSignedIn.anthropic") as? Bool == false)

            // An existing new key wins over a stray old one.
            defaults.set(true, forKey: "claudeSignedIn")
            AppModel.migrateSignInHint(defaults: defaults)
            #expect(defaults.object(forKey: "webSignedIn.anthropic") as? Bool == false)
        }
    }

    @Test func cachedReportSurvivesLaunchWhileTheSignInIsRememberedButNotYetRead() {
        seedCache()
        signedIn = true
        let provider = makeProvider()

        #expect(provider.subscription?.report == makeReport(42))
        #expect(provider.subscription?.status == .loading)
        #expect(cache.cached(provider: .anthropic, half: .subscription) != nil)
        #expect(selections.selections[.anthropic] == "org-a")
        #expect(history.clearCount == 0)
    }

    @Test func aMacThatNeverSignedInIsNotSetUpAtLaunch() {
        let provider = makeProvider()

        #expect(provider.subscription?.status == .needsSignIn)
        #expect(!provider.isConfigured)
    }

    @Test func signedOutAtLaunchDropsWhatLaunchKept() async {
        seedCache()
        signedIn = true
        let provider = makeProvider()

        signedIn = false
        await AppModel.webSignInKnown(false, provider: provider) { await AppModel.claudeSignInChanged(usage: usage, provider: provider) }

        #expect(provider.subscription?.status == .needsSignIn)
        #expect(!provider.isConfigured)
        #expect(cache.cached(provider: .anthropic, half: .subscription) == nil)
        #expect(selections.selections[.anthropic] == nil)
        #expect(history.clearCount > 0)
    }

    @Test func signedInAtLaunchAsRememberedKeepsTheChoiceAndCache() async {
        seedCache()
        signedIn = true
        let provider = makeProvider()

        await AppModel.webSignInKnown(true, provider: provider) { await AppModel.claudeSignInChanged(usage: usage, provider: provider) }

        #expect(usage.forgetCount == 0)
        #expect(usage.fetchCount == 0)
        #expect(selections.selections[.anthropic] == "org-a")
        #expect(provider.subscription?.report == makeReport(42))
    }

    @Test func signedInAtLaunchThoughNotRememberedFetches() async {
        let provider = makeProvider()

        signedIn = true
        await AppModel.webSignInKnown(true, provider: provider) { await AppModel.claudeSignInChanged(usage: usage, provider: provider) }

        #expect(usage.fetchCount == 1)
        #expect(provider.subscription?.isConfigured == true)
        #expect(provider.isConfigured)
    }

    @Test func signOutClearsOrganizationAndReport() async {
        seedCache()
        signedIn = true
        let provider = makeProvider()
        #expect(provider.subscription?.report != nil)

        signedIn = false
        await AppModel.claudeSignInChanged(usage: usage, provider: provider)

        #expect(provider.subscription?.status == .needsSignIn)
        #expect(provider.subscription?.report == nil)
        #expect(provider.subscription?.selectedOrganizationID == nil)
        #expect(selections.selections[.anthropic] == nil)
        #expect(usage.forgetCount == 1)
        #expect(cache.cached(provider: .anthropic, half: .subscription) == nil)
        #expect(history.clearCount > 0)
    }

    @Test func anAccountChangeForgetsTheOldAccountAndFetchesTheNewOne() async {
        seedCache()
        signedIn = true
        let provider = makeProvider()

        signedIn = false
        await AppModel.claudeSignInChanged(usage: usage, provider: provider)
        selections.selections[.anthropic] = "org-stale"
        signedIn = true
        await AppModel.claudeSignInChanged(usage: usage, provider: provider)

        #expect(usage.forgetCount == 2)
        #expect(usage.fetchCount == 1)
        #expect(selections.selections[.anthropic] == nil)
        #expect(cache.cached(provider: .anthropic, half: .subscription) == nil)
        #expect(provider.subscription?.report == nil)
        #expect(provider.subscription?.status == .expired)
    }

    @Test func webSessionUnauthorizedKeepsLastReport() async {
        seedCache()
        signedIn = true
        inner.values[CredentialKey(provider: .anthropic, fieldID: "admin-key")] = "sk-admin"
        let provider = makeProvider()
        await provider.refresh(.api, manual: true)
        let apiStatus = provider.api?.status

        await provider.refresh(.subscription, manual: true)

        #expect(provider.subscription?.status == .expired)
        #expect(provider.subscription?.report == makeReport(42))
        #expect(cache.cached(provider: .anthropic, half: .subscription) != nil)
        #expect(provider.api?.status == apiStatus)
        #expect(provider.api?.status == .ready)
    }
}
