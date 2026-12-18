import Foundation
import CoreGraphics
import Testing
@testable import UsageTracker

@Suite @MainActor struct SettingsViewTests {
    @Test func theMenuBarTabIsTitledOptions() {
        #expect(ProviderSettingsTab.menuBar.title == "Options")
    }

    /// Show in menu bar sits under the half's Enabled switch; refresh and
    /// auto-start share one section.
    @Test func eachHalfTabHasOnlyAScheduleSection() {
        #expect(ProviderSettingsTab.subscription.sections == ["Schedule"])
        #expect(ProviderSettingsTab.api.sections == ["Schedule"])
        #expect(ProviderSettingsTab.menuBar.sections == ["Alerts", "Appearance", "iCloud Sync"])
    }

    @Test func theGeneralPageEndsWithUpdates() {
        #expect(GeneralSettingsView.sectionTitles == ["Menu bar appearance", "Alerts", "iCloud Sync", "Startup", "Updates"])
    }

    @Test func theAppearanceFooterMentionsCustomAppearancesOnlyWhenListed() {
        #expect(GeneralSettingsView.appearanceFooter(listsCustom: false)
            == "Defaults for every provider. A provider's tab can override them and sets its own refresh rates. Color tints the item by remaining capacity or pacing; Monochrome draws it in the menu bar's own color.")
        #expect(GeneralSettingsView.appearanceFooter(listsCustom: true)
            == "Defaults for every provider except those listed below. A provider's tab sets its own refresh rates. Color tints the item by remaining capacity or pacing; Monochrome draws it in the menu bar's own color.")
    }

    /// One button says what it does; no row label repeating it.
    @Test func updatesHasASingleCheckNowButton() {
        #expect(UpdatesSection.checkNowTitle == "Check Now")
    }

    @Test func requestedProviderPageWhenListed() {
        let request = SettingsRequest(provider: .anthropic)

        #expect(SettingsPage.resolve(request, listed: [.cursor, .anthropic]) == .provider(.anthropic))
    }

    @Test func fallsBackToGeneral() {
        #expect(SettingsPage.resolve(SettingsRequest(provider: .openai), listed: [.cursor]) == .general)
        #expect(SettingsPage.resolve(.general, listed: [.cursor]) == .general)
    }

    @Test func setUpOpensHelpOnTheRequestedProvidersFirstField() {
        let cursor = ProviderRegistry.descriptor(for: .cursor)
        let anthropic = ProviderRegistry.descriptor(for: .anthropic)

        #expect(SettingsHelp.fieldID(for: cursor, helpProvider: .cursor) == "cursor-sign-in")
        #expect(SettingsHelp.fieldID(for: anthropic, helpProvider: .anthropic) == "claude-sign-in")
        #expect(SettingsHelp.fieldID(for: cursor, helpProvider: nil) == nil)
        #expect(SettingsHelp.fieldID(for: anthropic, helpProvider: .cursor) == nil)
    }

    @Test func selectionAppliesRequestsAndDropsHelpWhenLeavingThePage() {
        let selection = SettingsSelection()

        selection.apply(SettingsRequest(provider: .cursor, opensHelp: true), listed: [.cursor])
        #expect(selection.page == .provider(.cursor))
        #expect(selection.helpProvider == .cursor)

        selection.apply(SettingsRequest(provider: .cursor, opensHelp: false), listed: [.cursor])
        #expect(selection.helpProvider == nil)

        selection.apply(SettingsRequest(provider: .openai, opensHelp: true), listed: [.cursor])
        #expect(selection.page == .general)
    }

    private func makeProvider(_ id: Provider, subscription: Bool, api: Bool) -> ProviderViewModel {
        ProviderViewModel(
            descriptor: ProviderRegistry.descriptor(for: id),
            subscriptionFetcher: subscription ? StubReportFetcher(result: .success(makeReport(1))) : nil,
            apiFetcher: api ? StubReportFetcher(result: .success(makeReport(2))) : nil,
            credentialStore: MemoryCredentialStore(), cache: MemoryReportCache()
        )
    }

    @Test func providerTabsFollowTheHalvesTheProviderHas() {
        #expect(ProviderSettingsTab.tabs(for: makeProvider(.cursor, subscription: true, api: false)) == [.subscription, .menuBar])
        #expect(ProviderSettingsTab.tabs(for: makeProvider(.anthropic, subscription: true, api: true)) == [.subscription, .api, .menuBar])
        #expect(ProviderSettingsTab.tabs(for: makeProvider(.anthropic, subscription: false, api: true)) == [.api, .menuBar])
    }

    @Test func aFieldIsOnItsHalfsTab() {
        let cursor = ProviderRegistry.descriptor(for: .cursor)
        let anthropic = ProviderRegistry.descriptor(for: .anthropic)

        #expect(ProviderSettingsTab.holding(fieldID: "cursor-sign-in", in: cursor) == .subscription)
        #expect(ProviderSettingsTab.holding(fieldID: "claude-sign-in", in: anthropic) == .subscription)
        #expect(ProviderSettingsTab.holding(fieldID: "admin-key", in: anthropic) == .api)
        #expect(ProviderSettingsTab.holding(fieldID: "api-budget", in: anthropic) == .api)
        #expect(ProviderSettingsTab.holding(fieldID: "admin-key", in: cursor) == nil)
    }

    @Test func aTabThePageLacksFallsBackToTheFirst() {
        let tabs: [ProviderSettingsTab] = [.subscription, .menuBar]

        #expect(ProviderSettingsTab.resolve(nil, in: tabs) == .subscription)
        #expect(ProviderSettingsTab.resolve(.api, in: tabs) == .subscription)
        #expect(ProviderSettingsTab.resolve(.menuBar, in: tabs) == .menuBar)
    }

    @Test func aHelpRequestSelectsTheTabHoldingTheField() {
        let selection = SettingsSelection()
        selection.selectTab(.menuBar, for: .anthropic)

        selection.apply(SettingsRequest(provider: .anthropic, opensHelp: true), listed: [.anthropic])
        #expect(selection.tabs[.anthropic] == .subscription)

        selection.selectTab(.api, for: .anthropic)
        selection.apply(SettingsRequest(provider: .anthropic, opensHelp: false), listed: [.anthropic])
        #expect(selection.tabs[.anthropic] == .api, "a plain request keeps the tab")

        selection.apply(SettingsRequest(provider: .anthropic, opensHelp: true), listed: [.cursor])
        #expect(selection.tabs[.anthropic] == .api, "an unlisted provider's tab is left alone")
    }

    @Test func aSignInRequestOpensThePlanTabAndAsksForTheSheetOnce() {
        let selection = SettingsSelection()
        selection.selectTab(.menuBar, for: .anthropic)

        selection.apply(SettingsRequest(provider: .anthropic, signsIn: true), listed: [.anthropic])
        #expect(selection.page == .provider(.anthropic))
        #expect(selection.tabs[.anthropic] == .subscription)
        #expect(selection.signInProvider == .anthropic)

        selection.apply(SettingsRequest(provider: .anthropic), listed: [.anthropic])
        #expect(selection.signInProvider == nil, "a plain request asks for no sheet")

        selection.apply(SettingsRequest(provider: .anthropic, signsIn: true), listed: [.anthropic])
        selection.selectTab(.api, for: .anthropic)
        #expect(selection.signInProvider == nil, "leaving the tab drops the request")
    }

    @Test func aSignInRequestOpensTheSheetUnlessSignedIn() {
        #expect(WebSignInRowState.opensSheetOnRequest(.signedOut))
        #expect(WebSignInRowState.opensSheetOnRequest(.signInAgain))
        #expect(!WebSignInRowState.opensSheetOnRequest(.signedIn))
    }

    @Test func pickingATabClosesThatProvidersHelp() {
        let selection = SettingsSelection()
        selection.apply(SettingsRequest(provider: .anthropic, opensHelp: true), listed: [.anthropic])

        selection.selectTab(.subscription, for: .cursor)
        #expect(selection.helpProvider == .anthropic)

        selection.selectTab(.menuBar, for: .anthropic)
        #expect(selection.helpProvider == nil)
        #expect(selection.tabs[.anthropic] == .menuBar)
    }

    /// General's custom-appearance link lands where the switch is: the
    /// Options tab with its Appearance section open.
    @Test func showingAProvidersAppearanceOpensItsSection() {
        let selection = SettingsSelection()
        selection.apply(SettingsRequest(provider: .anthropic, opensHelp: true), listed: [.anthropic])

        selection.showAppearance(of: .anthropic)
        #expect(selection.page == .provider(.anthropic))
        #expect(selection.tabs[.anthropic] == .menuBar)
        #expect(selection.openSections[.anthropic] == "Appearance")
        #expect(selection.helpProvider == nil)
    }

    @Test func pickingATabOpensItsFirstSectionAgain() {
        let selection = SettingsSelection()
        selection.showAppearance(of: .cursor)
        selection.showAppearance(of: .openai)

        selection.selectTab(.subscription, for: .cursor)
        #expect(selection.openSections[.cursor] == nil)
        #expect(selection.openSections[.openai] == "Appearance", "another provider's section is left alone")
    }

    private func makeModel(configured: [CredentialKey]) -> AppModel {
        let credentials = MemoryCredentialStore()
        for key in configured {
            credentials.values[key] = "secret"
        }
        let providers = ProviderRegistry.all.map { descriptor in
            ProviderViewModel(
                descriptor: descriptor,
                subscriptionFetcher: StubReportFetcher(result: .success(makeReport(1))),
                apiFetcher: StubReportFetcher(result: .success(makeReport(2))),
                credentialStore: credentials, cache: MemoryReportCache()
            )
        }

        return AppModel(
            providers: providers,
            credentialStore: credentials,
            providerSettingsStore: MemoryProviderSettingsStore(),
            appearanceStore: MemoryMenuBarAppearanceStore(),
            budgetStore: MemoryAPIBudgetStore(),
            loginItem: .stub(),
            sleepObserver: ControllableSleepObserver(),
            networkObserver: ControllableNetworkObserver()
        )
    }

    @Test func generalPreviewShowsEveryEnabledConfiguredProviderLeftToRightAsOnScreen() {
        let model = makeModel(configured: [
            CredentialKey(provider: .openai, fieldID: "admin-key"),
            CredentialKey(provider: .cursor, fieldID: "cursor-sign-in"),
        ])

        #expect(model.insertedProviders == [.cursor, .openai])
        #expect(GeneralSettingsView.previewProviders(in: model).map(\.id) == [.openai, .cursor], "later items sit further left")

        model.provider(.cursor).isEnabled = false
        #expect(GeneralSettingsView.previewProviders(in: model).map(\.id) == [.openai])

        model.providers.forEach { $0.isEnabled = false }
        #expect(GeneralSettingsView.previewProviders(in: model).isEmpty)
    }

    private func customize(_ provider: Provider, in model: AppModel) {
        var settings = model.settings(for: provider)
        settings.appearanceOverride = model.globalAppearance
        model.setSettings(settings, for: provider)
    }

    @Test func generalListsTheItemsWithACustomAppearanceInPreviewOrder() {
        let model = makeModel(configured: [
            CredentialKey(provider: .openai, fieldID: "admin-key"),
            CredentialKey(provider: .cursor, fieldID: "cursor-sign-in"),
        ])
        #expect(GeneralSettingsView.customAppearanceProviders(in: model).isEmpty)

        customize(.cursor, in: model)
        #expect(GeneralSettingsView.customAppearanceProviders(in: model).map(\.id) == [.cursor])

        customize(.openai, in: model)
        #expect(GeneralSettingsView.customAppearanceProviders(in: model).map(\.id) == [.openai, .cursor])

        model.provider(.cursor).isEnabled = false
        #expect(GeneralSettingsView.customAppearanceProviders(in: model).map(\.id) == [.openai], "an item that isn't shown isn't listed")
    }

    @Test func usingTheDefaultsSwitchesOnlyTheCustomAppearanceOff() {
        let model = makeModel(configured: [CredentialKey(provider: .cursor, fieldID: "cursor-sign-in")])
        var settings = model.settings(for: .cursor)
        settings.appearanceOverride = model.globalAppearance
        settings.setRefreshInterval(.tenMinutes, for: .subscription)
        model.setSettings(settings, for: .cursor)

        model.useDefaultAppearance(for: .cursor)
        #expect(model.settings(for: .cursor).appearanceOverride == nil)
        #expect(model.settings(for: .cursor).refreshInterval(for: .subscription) == .tenMinutes)
        #expect(GeneralSettingsView.customAppearanceProviders(in: model).isEmpty)
    }

    @Test func switchingTheCustomAppearanceBackOnRestoresIt() {
        let model = makeModel(configured: [CredentialKey(provider: .cursor, fieldID: "cursor-sign-in")])
        var custom = model.globalAppearance
        custom.colored.toggle()
        var settings = model.settings(for: .cursor)
        settings.appearanceOverride = custom
        model.setSettings(settings, for: .cursor)

        model.useDefaultAppearance(for: .cursor)
        #expect(model.appearance(for: .cursor) == model.globalAppearance)

        settings = model.settings(for: .cursor)
        settings.setUsesCustomAppearance(true, defaults: model.globalAppearance)
        #expect(settings.appearanceOverride == custom)
    }

    @Test func aFirstCustomAppearanceStartsFromTheDefaults() {
        var defaults = MenuBarAppearance()
        defaults.countdown = true
        var settings = ProviderSettings()

        settings.setUsesCustomAppearance(true, defaults: defaults)
        #expect(settings.appearanceOverride == defaults)
    }

    @Test func generalPreviewIsEmptyWhenNothingIsConfigured() {
        let model = makeModel(configured: [])

        #expect(model.insertedProviders == [.cursor], "the menu bar keeps a set-up item")
        #expect(GeneralSettingsView.previewProviders(in: model).isEmpty)
    }

    @Test func previewItemsScaleDownTogetherOnlyWhenTheyOverflow() {
        let fit = MenuBarPreviewStrip.fit

        #expect(fit([100, 80], 10, 400) == .init(scale: 1, hidden: 0))
        #expect(fit([100, 80], 10, 190) == .init(scale: 1, hidden: 0))
        #expect(fit([90, 90], 20, 160) == .init(scale: 0.8, hidden: 0))
        #expect(fit([], 10, 100) == .init(scale: 1, hidden: 0))
    }

    @Test func rowsThatFitAboveTheMinimumScaleHideNothingDespiteRounding() {
        // 71.5 + 12 + 101 + 12 + 103.5 = 300; times 254.5 / 300 it comes to 254.50000000000003.
        #expect(MenuBarPreviewStrip.fit(widths: [71.5, 101, 103.5], spacing: 12, available: 254.5).hidden == 0)

        // Half-point widths, as rendered items have, from a fixed generator so every run is the same.
        var seed: UInt64 = 42
        func next() -> Double {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(seed >> 11) / Double(1 << 53)
        }
        func halfPoints(_ value: Double) -> CGFloat {
            CGFloat((value * 2).rounded() / 2)
        }

        var spurious: [[CGFloat]] = []
        for _ in 0 ..< 1_000 {
            let widths = (0 ..< 3).map { _ in halfPoints(40 + next() * 160) }
            let natural = MenuBarPreviewStrip.naturalWidth(widths, spacing: 12)
            // Between the minimum scale and full size, so the row always fits shrunk.
            let available = halfPoints(Double(natural) * (0.72 + next() * 0.27))
            if MenuBarPreviewStrip.fit(widths: widths, spacing: 12, available: available).hidden != 0 {
                spurious.append(widths + [available])
            }
        }

        #expect(spurious.isEmpty, "\(spurious.count) rows: \(spurious.prefix(3))")
    }

    @Test func previewItemsBelowTheMinimumScaleDropFromTheLeft() {
        let fit = MenuBarPreviewStrip.fit

        // 100 + 10 + 100 + 10 + 100 = 320; at 0.7 that is 224, too wide for 200.
        #expect(fit([100, 100, 100], 10, 200) == .init(scale: 0.7, hidden: 1))
        // At 0.7 the last item alone is 140; nothing fits in 100.
        #expect(fit([100, 200], 10, 100) == .init(scale: 0.7, hidden: 2))
    }

    @Test func helpOnAnAPIOnlyProviderSelectsTheAPITab() {
        let anthropic = ProviderRegistry.descriptor(for: .anthropic)
        let apiOnly = ProviderDescriptor(
            id: .anthropic,
            displayName: "Anthropic",
            capabilities: ProviderCapabilities(
                hasSubscription: false, hasAPISpend: true, hasCycle: false, hasDailyChart: true, canStartSession: false
            ),
            fields: anthropic.apiFields,
            services: anthropic.services,
            shortWindowID: nil,
            longWindowID: "weekly",
            meterNames: MeterNames(short: "Session", long: "Weekly")
        )

        #expect(SettingsHelp.tab(for: apiOnly, helpProvider: .anthropic) == .api)
        #expect(SettingsHelp.tab(for: anthropic, helpProvider: .anthropic) == .subscription)
        #expect(SettingsHelp.tab(for: apiOnly, helpProvider: .cursor) == nil)
    }
}

@Suite @MainActor struct WebSignInSettingsTests {
    private var signInField: CredentialField {
        ProviderRegistry.descriptor(for: .anthropic).fields.first { $0.id == "claude-sign-in" }!
    }

    @Test func webSignInFieldShowsSignInRowNotTextField() {
        let admin = ProviderRegistry.descriptor(for: .anthropic).fields.first { $0.id == "admin-key" }!

        #expect(CredentialFieldPresentation.of(signInField) == .signIn)
        #expect(CredentialFieldPresentation.of(admin) == .textField)
    }

    @Test func webSignInStorageNoteIsLocal() {
        let anthropic = ProviderRegistry.descriptor(for: .anthropic)

        #expect(CredentialStorageNote.signsInOnTheWeb(anthropic.subscriptionFields))
        #expect(!CredentialStorageNote.signsInOnTheWeb(anthropic.apiFields))
        #expect(CredentialStorageNote.signsInOnTheWeb(ProviderRegistry.descriptor(for: .cursor).fields))
        #expect(CredentialStorageNote.webSignInText == "Signed in on this Mac only.")
    }

    @Test func signInRowFollowsTheSignInAndAnExpiredHalf() {
        #expect(WebSignInRowState.of(signedIn: false, status: .unconfigured) == .signedOut)
        #expect(WebSignInRowState.of(signedIn: true, status: .ready) == .signedIn)
        #expect(WebSignInRowState.of(signedIn: true, status: .expired) == .signInAgain)
        #expect(WebSignInRowState.signInTitle(for: .claude) == "Sign in to Claude…")
        #expect(WebSignInRowState.signInAgainTitle == "Sign in again…")
    }

    @Test func theExpiredStateOffersSignOutNextToSignInAgain() {
        #expect(WebSignInRowState.signInAgain.buttons == [.signOut, .signInAgain])
        #expect(WebSignInRowState.signedOut.buttons == [.signIn])
        #expect(WebSignInRowState.signedIn.buttons == [.signOut])
        #expect(WebSignInRowState.Action.signOut.title(for: .claude) == "Sign out")
    }

    @Test func signingInFromExpiredSignsOutFirstAndOpensOnceSignedOutIsSeen() async {
        var signOuts = 0
        // The grace period stands in for the cookie read that follows the sign-out.
        let duringGrace = GraceHook()
        let flow = WebSignInFlow(grace: { duringGrace.run() }) { signOuts += 1 }
        duringGrace.run = { [flow] in
            #expect(signOuts == 1)
            #expect(flow.isSigningOut)
            #expect(!flow.showsSheet)
            flow.observe(signedIn: true)
            #expect(!flow.showsSheet)
            flow.observe(signedIn: false)
        }

        flow.signIn(from: .signInAgain, signedIn: true)
        #expect(flow.isSigningOut)
        #expect(!flow.showsSheet)
        await flow.signOutTask?.value

        #expect(signOuts == 1)
        #expect(flow.showsSheet)
        #expect(!flow.isSigningOut)
        #expect(!flow.signOutFailed)
    }

    @Test func signingInWhileSignedOutOpensAtOnce() async {
        var signOuts = 0
        let flow = WebSignInFlow { signOuts += 1 }

        flow.signIn(from: .signedOut, signedIn: false)
        #expect(flow.showsSheet)
        flow.showsSheet = false
        flow.signIn(from: .signInAgain, signedIn: false)
        #expect(flow.showsSheet)
        #expect(signOuts == 0)
    }

    @Test func signOutStaysBusyUntilSignedOutIsSeen() async {
        let duringGrace = GraceHook()
        let flow = WebSignInFlow(grace: { duringGrace.run() }) {}
        duringGrace.run = { [flow] in
            #expect(flow.isSigningOut)
            flow.observe(signedIn: false)
        }

        flow.signOutTapped()
        #expect(flow.isSigningOut)
        await flow.signOutTask?.value

        #expect(!flow.isSigningOut)
        #expect(!flow.showsSheet)
        #expect(!flow.signOutFailed)
    }

    @Test func aSignOutThatLeavesTheCookieGivesTheButtonsBackWithAMessage() async {
        let flow = WebSignInFlow(grace: {}) {}

        flow.signIn(from: .signInAgain, signedIn: true)
        #expect(flow.isSigningOut)
        await flow.signOutTask?.value

        #expect(!flow.isSigningOut)
        #expect(flow.signOutFailed)
        #expect(!flow.showsSheet)
        // A late signed-out read no longer opens the sheet.
        flow.observe(signedIn: false)
        #expect(!flow.showsSheet)

        flow.signOutTapped()
        #expect(!flow.signOutFailed)
    }

    @Test func aLateSignedOutReadClearsTheFailureMessage() async {
        let flow = WebSignInFlow(grace: {}) {}

        flow.signOutTapped()
        await flow.signOutTask?.value
        #expect(flow.signOutFailed)

        flow.observe(signedIn: false)
        #expect(!flow.signOutFailed)
        #expect(!flow.showsSheet)
    }

    @Test func aBlankPopupIsNotLoaded() {
        #expect(!WebSignInWebView.Coordinator.loadsInPlace(nil))
        #expect(!WebSignInWebView.Coordinator.loadsInPlace(URL(string: "about:blank")))
        #expect(WebSignInWebView.Coordinator.loadsInPlace(URL(string: "https://accounts.google.com/o/oauth2/auth")))
    }

    @Test func signInCompletesOnceClaudeLeavesTheLoginScreenWithACookie() {
        func done(_ url: String?, _ signedIn: Bool = true) -> Bool {
            WebSignInSheet.isSignInComplete(url: url.flatMap { URL(string: $0) }, signedIn: signedIn, site: .claude)
        }

        #expect(done("https://claude.ai/new"))
        #expect(done("https://claude.ai/"))
        #expect(!done("https://claude.ai/new", false))
        #expect(!done("https://claude.ai/login"))
        #expect(!done("https://claude.ai/login?returnTo=%2F"))
        #expect(!done("https://claude.ai/magic-link#abc"))
        #expect(!done("https://accounts.google.com/o/oauth2/auth"))
        #expect(!done(nil))
    }

    @Test func signInHelpOffersEmailOnlyAsTheFallback() {
        #expect(signInField.helpSteps == ["If Google sign-in doesn't work here, sign in with your email instead."])
        #expect(WebSignInSheet.note == "If Google sign-in doesn't work, use your email instead.")
    }

    @Test func signInRowUsesSiteName() {
        #expect(WebSignInRowState.Action.signIn.title(for: .cursor) == "Sign in to Cursor…")
        #expect(WebSignInRowState.Action.signIn.title(for: .chatGPT) == "Sign in to ChatGPT…")
        #expect(WebSignInRowState.Action.signInAgain.title(for: .cursor) == "Sign in again…")
        #expect(WebSignInFlow.signOutFailedText == "Couldn't sign out. Try again.")
    }

    @Test func signInCompletesOnTheSitesOwnPagesOnly() {
        func done(_ url: String, _ site: WebSite) -> Bool {
            WebSignInSheet.isSignInComplete(url: URL(string: url), signedIn: true, site: site)
        }

        #expect(done("https://cursor.com/dashboard", .cursor))
        #expect(!done("https://cursor.com/sign-in", .cursor))
        #expect(!done("https://claude.ai/new", .cursor))
        #expect(done("https://chatgpt.com/", .chatGPT))
        #expect(!done("https://chatgpt.com/auth/login", .chatGPT))
    }

    @Test func cursorSignInDoneOnlyBackOnCursorDotCom() {
        func done(_ url: String?) -> Bool {
            WebSignInSheet.isSignInComplete(url: url.flatMap { URL(string: $0) }, signedIn: true, site: .cursor)
        }

        #expect(!done("https://authenticator.cursor.sh/?client_id=abc"))
        #expect(!done("https://authenticator.cursor.sh/sign-up"))
        #expect(!done("https://cursor.com/sign-in"))
        #expect(done("https://cursor.com/dashboard"))
        #expect(done("https://www.cursor.com/dashboard/usage"))
        #expect(!done(nil))
    }

    @Test(arguments: [Provider.anthropic, .openai])
    func syncCopyKeepsThePlanOnEachMac(provider: Provider) {
        let shared = ProviderSyncRows.footer(shares: true, reason: nil, provider: provider)
        let general = SyncSection.footer(choices: SyncChoices(sharedProviders: [provider]), status: .upToDate(.now), reason: nil)

        let name = ProviderRegistry.descriptor(for: provider).displayName
        #expect(shared == "API key and API usage sync across your Macs through iCloud.")
        #expect(ProviderSyncRows.footer(shares: false, reason: nil, provider: provider) == "API key and API usage stay on this Mac.")
        #expect(general.hasPrefix("Syncs \(name) API usage across your Macs through iCloud."))
    }

    @Test func cursorHasNoSyncSection() {
        let cursor = ProviderRegistry.descriptor(for: .cursor)

        #expect(cursor.shareableHalves.isEmpty)
        #expect(!ProviderSettingsTab.menuBar.sections(for: cursor).contains(ProviderSyncSection.title))
        #expect(ProviderSettingsTab.menuBar.sections(for: ProviderRegistry.descriptor(for: .openai)).contains(ProviderSyncSection.title))
        #expect(ProviderRegistry.descriptor(for: .openai).shareableHalves == [.api])
    }
}

/// What the injected grace period runs, set after the flow it belongs to exists.
@MainActor
private final class GraceHook {
    var run: () -> Void = {}
}
