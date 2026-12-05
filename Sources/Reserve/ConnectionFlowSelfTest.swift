#if RESERVE_DEV_AUTOMATION
import AppKit
import ReserveCore

@MainActor
enum ConnectionFlowSelfTest {
  static func run() async -> [String] {
    var failures: [String] = []
    func expect(_ value: Bool, _ message: String) {
      if !value { failures.append(message) }
    }
    let evidence = FileManager.default.temporaryDirectory.appendingPathComponent(
      "reserve-connection-review", isDirectory: true)
    try? FileManager.default.createDirectory(at: evidence, withIntermediateDirectories: true)
    let browserURL = URL(string: "https://auth.x.ai/test?state=one&value=two")!
    let browserArguments = LoginBrowser.chromeArguments(
      for: browserURL, home: URL(fileURLWithPath: "/Users/Example User"))
    expect(browserArguments == [
      "--user-data-dir=/Users/Example User/Library/Application Support/Google/Chrome",
      browserURL.absoluteString,
    ], "login browser did not target the normal Chrome instance with an intact URL")
    expect(UsageStore.authorizationURL(
      in: "Continue: https://accounts.x.ai/oauth2/device?user_code=test-code", for: .grok)?
      .query == "user_code=test-code", "Grok browser handoff lost the prefilled device code")
    expect(UsageStore.authorizationURL(
      in: "https://accounts.x.ai.example.org/oauth2/device?user_code=test-code", for: .grok) == nil,
      "Grok browser handoff accepted an unrelated host")
    do {
      var handedOffURL = ""
      let pipe = try ClaudeLoginBrowserPipe { data in
        handedOffURL += String(decoding: data, as: UTF8.self)
      }
      let callbackURL = "https://claude.com/cai/oauth/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A12345%2Fcallback&state=test"
      let writer = Process()
      writer.executableURL = URL(fileURLWithPath: pipe.browserExecutable)
      writer.arguments = [callbackURL]
      writer.environment = ["RESERVE_LOGIN_PIPE": pipe.path]
      writer.standardOutput = FileHandle.nullDevice
      writer.standardError = FileHandle.nullDevice
      try writer.run()
      await settle { handedOffURL.contains("\n") && !writer.isRunning }
      expect(handedOffURL.trimmingCharacters(in: .whitespacesAndNewlines) == callbackURL,
        "Claude browser pipe did not preserve the automatic callback URL")
      expect(UsageStore.authorizationURL(in: handedOffURL, for: .anthropic)?.query?
        .contains("localhost") == true, "Claude callback URL was not accepted")
      // The shim is written at runtime into the private directory, so a
      // running Reserve whose app bundle was deleted can still sign in.
      expect(Bundle.reserveResources?.url(forResource: "ClaudeLoginBrowser", withExtension: "sh") == nil,
        "the Claude browser shim is still shipped as a bundle resource")
      expect(URL(fileURLWithPath: pipe.browserExecutable).deletingLastPathComponent().standardizedFileURL
        == pipe.directory.standardizedFileURL,
        "the Claude browser shim was not written into the private sign-in directory")
      expect(ClaudeLoginBrowserPipe.isPrivate(pipe.directory.path, type: S_IFDIR)
        && ClaudeLoginBrowserPipe.isPrivate(pipe.browserExecutable, type: S_IFREG),
        "the Claude browser shim or its directory is not owned by this user with mode 0700")
      expect((try? String(contentsOfFile: pipe.browserExecutable, encoding: .utf8))
        == ClaudeLoginBrowserPipe.browserScript, "the Claude browser shim was not written intact")
      let pipeDirectory = pipe.directory
      pipe.close()
      expect(!FileManager.default.fileExists(atPath: pipeDirectory.path),
        "Claude browser pipe was not removed after login cleanup")
    } catch {
      failures.append("Claude browser pipe could not complete its handoff: \(error.localizedDescription)")
    }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "reserve-connection-check-\(UUID().uuidString)", isDirectory: true)
    let suite = ScratchDefaults.makeSuiteName("ConnectionSelfTest")
    guard let defaults = UserDefaults(suiteName: suite) else { return ["isolated preferences unavailable"] }
    defer {
      ScratchDefaults.remove(suite)
      try? FileManager.default.removeItem(at: directory)
    }
    do { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
    catch { return ["isolated test directory unavailable"] }
    let cache = SnapshotCache(fileURL: directory.appendingPathComponent("snapshots.json"))
    let responses = ConnectionTestResponses()
    var openedBrowserCount = 0
    var lastOpenedBrowserURL: URL?
    var browserOpens = true
    var loginCommands: [ProviderID] = []
    // The helper Reserve launches for sign-in. A path that does not exist
    // stands in for a deleted or broken installation.
    var loginExecutable = "/bin/sh"
    // Plan keys live in memory here, so no real Keychain item is written.
    var savedPlanKeys: [ProviderID: String] = [:]
    let memoryKeys = PlanKeyStorage(
      hasKey: { savedPlanKeys[$0] != nil },
      save: { key, provider in
        guard key.count >= 16 else {
          throw UsageProviderError.credentialsNotFound("\(provider.displayName) needs a single-line API key.")
        }
        savedPlanKeys[provider] = key
      },
      delete: { savedPlanKeys[$0] = nil })
    let store = UsageStore(
      defaults: defaults, startAutomatically: false, cache: cache,
      fetchOverride: { provider, allowAccess in
        try await responses.fetch(provider, allowAccess: allowAccess)
      },
      loginCommandOverride: { provider in
        loginCommands.append(provider)
        return (loginExecutable, [directory.appendingPathComponent("login.sh").path])
      },
      openLoginURL: { url in openedBrowserCount += 1; lastOpenedBrowserURL = url; return browserOpens },
      planKeys: memoryKeys)
    let coordinator = ProviderSetupCoordinator(store: store)
    defer { coordinator.close() }

    // Key-connected plans: off by default, connected by pasting a key, never
    // through a helper, CLI sign-in, browser or Keychain-consent prompt.
    for provider in [ProviderID.zai, .kimi] {
      expect(!store.isEnabled(provider), "\(provider.displayName) did not start disabled")
      expect(AllowanceBuilder.setupAction(for: ProviderViewState(provider: provider)) == .addKey,
        "\(provider.displayName) offered a sign-in or install instead of a key")
      var rejected = ProviderViewState(provider: provider)
      rejected.requiresConnection = true
      rejected.error = "rejected fixture"
      expect(ProviderSetupCoordinator.phase(after: rejected) == .needsKey,
        "a rejected \(provider.displayName) key did not ask for a new key")

      await responses.set(.success)
      coordinator.start(provider)
      expect(coordinator.phase == .needsKey && coordinator.panel?.isVisible == true,
        "\(provider.displayName) did not ask for an API key")
      let keyField = coordinator.panel?.contentView.flatMap { root in
        LifecycleSelfTest.descendants(of: root).compactMap { $0 as? NSSecureTextField }
          .first { $0.identifier?.rawValue == "connection-key" }
      }
      expect(keyField != nil && keyField?.isHiddenOrHasHiddenAncestor == false,
        "\(provider.displayName) key field is not a visible secure field")
      keyField?.stringValue = "short"
      click("connection-primary", in: coordinator.panel)
      await settle { coordinator.phase == .needsKey && savedPlanKeys[provider] == nil }
      expect(coordinator.phase == .needsKey && savedPlanKeys[provider] == nil,
        "an invalid \(provider.displayName) key was accepted")
      keyField?.stringValue = "test-\(provider.rawValue)-key-0123456789"
      click("connection-primary", in: coordinator.panel)
      await settle { coordinator.activeProvider == nil }
      expect(coordinator.activeProvider == nil && store.isEnabled(provider)
        && store.states[provider]?.snapshot != nil && savedPlanKeys[provider] != nil,
        "saving a \(provider.displayName) key did not connect it")
      expect(keyField?.stringValue.isEmpty == true, "the pasted key stayed in the field")

      // A rejected key reopens the key prompt rather than a browser sign-in.
      await responses.set(.signedOut)
      coordinator.start(provider)
      await settle { coordinator.phase == .needsKey }
      expect(coordinator.phase == .needsKey && coordinator.panel?.isVisible == true,
        "a rejected \(provider.displayName) key did not ask for a replacement")
      // A replacement that is rejected too, then abandoned, must not stay in
      // Keychain.
      keyField?.stringValue = "test-\(provider.rawValue)-rejected-0123456789"
      click("connection-primary", in: coordinator.panel)
      await settle { coordinator.phase == .needsKey }
      expect(savedPlanKeys[provider] != nil, "a rejected \(provider.displayName) key was not checked")
      click("connection-close", in: coordinator.panel)
      await settle {
        coordinator.activeProvider == nil && savedPlanKeys[provider] == nil
          && !store.hasPlanKey(provider)
      }
      expect(coordinator.activeProvider == nil && savedPlanKeys[provider] == nil
        && !store.hasPlanKey(provider),
        "a rejected \(provider.displayName) key stayed in Keychain after Cancel")

      store.removePlanKey(provider)
      expect(!store.isEnabled(provider) && store.states[provider]?.snapshot == nil
        && savedPlanKeys[provider] == nil && !store.hasPlanKey(provider),
        "removing the \(provider.displayName) key did not disconnect it")
      // Disconnect rewrites the cache in the background.
      var cached = await cache.load()
      for _ in 0..<50 where cached[provider] != nil {
        try? await Task.sleep(for: .milliseconds(20))
        cached = await cache.load()
      }
      expect(cached[provider] == nil, "a removed \(provider.displayName) key left a cached snapshot")
    }
    expect(loginCommands.isEmpty && openedBrowserCount == 0,
      "a key-connected plan started a CLI sign-in or opened a browser")
    expect(!store.keychainReadAllowed(for: .zai) && !store.keychainReadAllowed(for: .kimi),
      "a key-connected plan was granted Claude/Cursor Keychain consent")

    // A manually installed helper starts disabled, and a failed refresh must
    // keep the last good snapshot while disconnect clears it.
    expect(!store.isEnabled(.copilot), "Copilot did not start disabled")
    await responses.set(.success)
    store.setEnabled(.copilot, enabled: true, refreshImmediately: false)
    store.refresh(.copilot)
    await settle { store.states[.copilot]?.isRefreshing == false }
    let copilotSnapshot = store.states[.copilot]?.snapshot
    expect(copilotSnapshot != nil, "an enabled provider did not load usage from its fixture")
    await responses.set(.offline)
    store.refresh(.copilot)
    await settle { store.states[.copilot]?.isRefreshing == false }
    expect(store.states[.copilot]?.snapshot == copilotSnapshot && store.states[.copilot]?.error != nil,
      "a failed refresh discarded the last good snapshot")
    store.disconnect(.copilot)
    expect(!store.isEnabled(.copilot) && store.states[.copilot]?.snapshot == nil,
      "disconnect did not clear the cached snapshot")

    await responses.set(.missingHelper)
    coordinator.start(.openAI)
    await settle { coordinator.phase == .needsInstall }
    expect(coordinator.phase == .needsInstall, "missing helper did not offer installation")
    expect(coordinator.panel?.isVisible == true, "connection window is not visible")
    let window = coordinator.panel
    coordinator.start(.cursor)
    expect(coordinator.panel === window && coordinator.activeProvider == .openAI,
      "overlapping connections created a second flow")
    expect(coordinator.panel?.isVisible == true
      && visibleText("connection-detail", in: coordinator.panel)?.contains("Finish or cancel it, then connect Cursor") == true,
      "Connect for another provider was silently dropped while a connection was active")

    // (6) An installer failure keeps its own reason instead of a generic hint.
    do {
      let failingInstaller = ProviderHelperInstaller(session: FailingInstallerProtocol.session())
      let installCoordinator = ProviderSetupCoordinator(store: store, installer: failingInstaller)
      click("connection-close", in: coordinator.panel)
      installCoordinator.start(.openAI)
      await settle { installCoordinator.phase == .needsInstall }
      click("connection-primary", in: installCoordinator.panel)
      await settle { installCoordinator.phase == .failed }
      let reason = visibleText("connection-detail", in: installCoordinator.panel)
      expect(installCoordinator.phase == .failed && reason?.contains("could not be downloaded") == true,
        "an installer failure hid its reason behind a generic message")
      expect(text("connection-message", in: installCoordinator.panel)?.contains("Check your connection") == false,
        "an installer failure with a reason still blamed the connection")
      installCoordinator.close()
      coordinator.start(.openAI)
      await settle { coordinator.phase == .needsInstall }
    }
    click("connection-close", in: coordinator.panel)
    expect(coordinator.activeProvider == nil, "Cancel did not dismiss setup")

    await responses.set(.permission)
    coordinator.start(.anthropic)
    await settle { coordinator.phase == .needsAccess }
    let accessWindow = coordinator.panel
    expect(coordinator.phase == .needsAccess, "permission was presented as expired login")
    click("connection-primary", in: accessWindow)
    await settle { coordinator.phase == .connected }
    expect(coordinator.phase == .connected && coordinator.activeProvider == nil
      && accessWindow?.isVisible != true,
      "a verified connection kept a window open instead of finishing quietly")
    expect(openedBrowserCount == 0, "existing sign-in unnecessarily opened a browser")

    // Grant access while an older background check is still returning a
    // consent error. That older result must not revoke the new permission.
    await responses.set(.slowPermission)
    var queuedPermissionFinished = false
    store.refresh(.anthropic)
    try? await Task.sleep(for: .milliseconds(30))
    store.allowKeychainAccess(for: .anthropic) { queuedPermissionFinished = true }
    await settle { queuedPermissionFinished }
    expect(queuedPermissionFinished && store.states[.anthropic]?.error == nil
      && store.claudeKeychainReadAllowed, "a late consent error undid newly granted access")

    await responses.set(.deniedPermission)
    coordinator.start(.anthropic)
    await settle { coordinator.phase == .needsAccess }
    click("connection-primary", in: coordinator.panel)
    await settle { coordinator.phase == .accessNotGranted }
    expect(coordinator.phase == .accessNotGranted, "denied permission silently repeated the first permission screen")
    expect(store.claudeKeychainReadAllowed, "a temporary macOS denial erased saved consent")
    // A denial is answered by asking again, never by a fresh sign-in, which
    // would replace the Claude Code sign-in on this Mac.
    let launchesBeforeDenial = store.loginLaunchCount(for: .anthropic)
    expect(coordinator.panel?.isVisible == true
      && buttonTitle("connection-primary", in: coordinator.panel) == "Allow usage access",
      "a macOS denial did not offer to allow usage access again")
    expect(visibleText("connection-detail", in: coordinator.panel) == nil,
      "the access window repeated the consent request as an error")
    coordinator.panel?.markAsSimulation()
    do { try coordinator.panel?.render(to: evidence.appendingPathComponent("claude-simulation-access-not-allowed.png")) }
    catch { failures.append("Claude simulation evidence could not be saved") }
    click("connection-primary", in: coordinator.panel)
    await settle { coordinator.phase == .accessNotGranted }
    expect(coordinator.phase == .accessNotGranted
      && store.loginLaunchCount(for: .anthropic) == launchesBeforeDenial,
      "Allow usage access after a denial started a sign-in instead of asking again")
    // Turning access off in Settings mid-check must not land on a sign-in.
    await responses.set(.slowDeniedPermission)
    click("connection-primary", in: coordinator.panel)
    await settle { coordinator.phase == .grantingAccess }
    store.claudeKeychainReadAllowed = false
    await settle { coordinator.phase == .accessNotGranted }
    expect(coordinator.phase == .accessNotGranted
      && buttonTitle("connection-primary", in: coordinator.panel) == "Allow usage access"
      && store.loginLaunchCount(for: .anthropic) == launchesBeforeDenial,
      "turning access off mid-check offered a sign-in")
    coordinator.close()

    // Only a saved sign-in that is readable but unusable leads to a fresh
    // sign-in, and Claude's window says it replaces the CLI's sign-in first.
    await responses.set(.unusableSavedSignIn)
    coordinator.start(.anthropic)
    await settle { coordinator.phase == .needsAccess }
    click("connection-primary", in: coordinator.panel)
    await settle { coordinator.phase == .needsSignIn }
    expect(coordinator.phase == .needsSignIn && coordinator.panel?.isVisible == true
      && store.loginLaunchCount(for: .anthropic) == launchesBeforeDenial,
      "an unusable Claude sign-in started a fresh login without asking first")
    expect(text("connection-privacy", in: coordinator.panel)?
      .contains("replaces the Claude Code sign-in on this Mac") == true,
      "Claude sign-in did not warn that it replaces the Claude Code sign-in")
    coordinator.panel?.markAsSimulation()
    do { try coordinator.panel?.render(to: evidence.appendingPathComponent("claude-simulation-sign-in-again.png")) }
    catch { failures.append("Claude simulation evidence could not be saved") }
    let recoveryScript = """
      #!/bin/sh
      echo 'https://claude.ai/oauth/authorize?redirect_uri=https%3A%2F%2Fplatform.claude.com%2Foauth%2Fcode%2Fcallback'
      "$BROWSER" 'https://claude.ai/oauth/authorize?redirect_uri=http%3A%2F%2Flocalhost%3A12345%2Fcallback&state=simulation'
      sleep 1
      exit 0
      """
    do { try recoveryScript.write(to: directory.appendingPathComponent("login.sh"), atomically: true, encoding: .utf8) }
    catch { failures.append("recovery login script could not be saved") }
    await responses.set(.success)
    click("connection-primary", in: coordinator.panel)
    await settle { store.canReopenLoginBrowser(.anthropic) }
    expect(store.canReopenLoginBrowser(.anthropic) && coordinator.phase == .signingIn,
      "an unusable saved sign-in did not open a fresh sign-in")
    expect(coordinator.panel?.isVisible != true,
      "the sign-in window stayed open while the browser sign-in was in progress")
    expect(lastOpenedBrowserURL?.query?.contains("localhost") == true,
      "Claude simulation opened the manual-code fallback instead of the browser callback")
    expect(openedBrowserCount == 1, "Claude simulation opened duplicate browser links")
    await settle { coordinator.phase == .connected }
    expect(coordinator.phase == .connected, "fresh sign-in did not verify usage after an unusable sign-in")
    expect(store.states[.anthropic]?.snapshot?.windows.first?.usedPercent == 20,
      "Claude simulation did not return its expected usage data")
    coordinator.close()
    openedBrowserCount = 0

    // (1) A sign-in that cannot even launch explains why, and its button
    // re-checks the installation instead of repeating the launch.
    loginExecutable = directory.appendingPathComponent("missing-helper").path
    await responses.set(.signedOut)
    coordinator.start(.anthropic)
    await settle { coordinator.phase == .needsSignIn }
    let launchesBeforeFailure = store.loginLaunchCount(for: .anthropic)
    click("connection-primary", in: coordinator.panel)
    await settle { coordinator.phase == .signInCouldNotStart }
    expect(store.loginLaunchCount(for: .anthropic) == launchesBeforeFailure + 1,
      "the failing sign-in launch fixture was not attempted exactly once")
    let launchesAfterFailure = store.loginLaunchCount(for: .anthropic)
    expect(coordinator.phase == .signInCouldNotStart && coordinator.panel?.isVisible == true,
      "a sign-in that could not start was presented as an unfinished sign-in")
    expect(visibleText("connection-detail", in: coordinator.panel)?
      .contains("Could not start Claude Code sign-in") == true,
      "the window hid why the sign-in could not start")
    expect(buttonTitle("connection-primary", in: coordinator.panel) == "Try again"
      && text("connection-privacy", in: coordinator.panel)?.contains("reinstall Reserve") == true,
      "a sign-in that could not start did not offer repair guidance")
    expect(store.states[.anthropic]?.signInCouldNotStart == true,
      "the dashboard cannot tell a failed launch from an unfinished sign-in")
    coordinator.panel?.markAsSimulation()
    do { try coordinator.panel?.render(to: evidence.appendingPathComponent("claude-simulation-could-not-start.png")) }
    catch { failures.append("Claude simulation evidence could not be saved") }
    click("connection-primary", in: coordinator.panel)
    await settle { coordinator.phase == .signInCouldNotStart }
    expect(coordinator.phase == .signInCouldNotStart
      && store.loginLaunchCount(for: .anthropic) == launchesAfterFailure
      && store.states[.anthropic]?.isConnecting == false,
      "Try again relaunched a sign-in that could not start")
    loginExecutable = "/bin/sh"
    click("connection-primary", in: coordinator.panel)
    await settle { coordinator.phase == .needsSignIn }
    expect(coordinator.phase == .needsSignIn
      && buttonTitle("connection-primary", in: coordinator.panel) == "Continue in browser"
      && store.loginLaunchCount(for: .anthropic) == launchesAfterFailure,
      "a repaired installation did not return to an explicit sign-in")
    coordinator.close()

    let resumeTime = Date()
    var staleConnection = ProviderViewState(provider: .grok)
    staleConnection.error = "Sign-in needed"
    expect(!UsageStore.resumeRefreshNeeded(states: [staleConnection], intervalMinutes: 30,
      isRefreshingAll: false, lastCompletedAt: resumeTime.addingTimeInterval(-10), now: resumeTime),
      "switching windows immediately repeated a failed background check")
    expect(UsageStore.resumeRefreshNeeded(states: [staleConnection], intervalMinutes: 30,
      isRefreshingAll: false, lastCompletedAt: resumeTime.addingTimeInterval(-61), now: resumeTime),
      "resume retry stayed blocked after the cooldown")
    expect(UsageStore.resumeRefreshNeeded(states: [staleConnection], intervalMinutes: 30,
      isRefreshingAll: false, lastCompletedAt: resumeTime.addingTimeInterval(10), now: resumeTime),
      "clock changes prevented resume checks")

    await responses.set(.accessDenied)
    coordinator.start(.openAI)
    await settle { coordinator.phase == .accessDenied }
    expect(coordinator.phase == .accessDenied, "account permissions were described as a temporary outage")
    coordinator.close()

    await responses.set(.offline)
    coordinator.start(.openAI)
    await settle { coordinator.phase == .unavailable }
    expect(coordinator.phase == .unavailable, "network failure asked for sign-in")
    await responses.set(.success)
    click("connection-primary", in: coordinator.panel)
    await settle { coordinator.phase == .connected }
    expect(coordinator.phase == .connected, "Try again did not recover usage")
    coordinator.close()

    var emptyUsage = ProviderViewState(provider: .openAI)
    emptyUsage.snapshot = UsageSnapshot(provider: .openAI, windows: [], source: "empty fixture")
    expect(ProviderSetupCoordinator.phase(after: emptyUsage) == .unavailable,
      "a fresh response without usable usage was shown as connected")
    emptyUsage.snapshot = UsageSnapshot(
      provider: .openAI, windows: [], source: "identity only",
      details: [UsageDetail("Account", "a@example.com", isPersonal: true)])
    expect(ProviderSetupCoordinator.phase(after: emptyUsage) == .unavailable,
      "a response naming only the signed-in account was shown as connected")
    var businessUsage = ProviderViewState(provider: .openAI)
    businessUsage.snapshot = UsageSnapshot(
      provider: .openAI, planName: "Business", windows: [], source: "business fixture",
      details: [UsageDetail("Credits", "120 left"), UsageDetail("Spend cap", "12 of 50 used · 76% left")])
    expect(ProviderSetupCoordinator.phase(after: businessUsage) == .connected,
      "a Business seat with credits and a spend cap but no windows was shown as unavailable")
    let businessSummary = AllowanceBuilder.summary(for: businessUsage)
    expect(businessSummary.primary == nil && businessSummary.leadingFactHeadline == "Credits: 120 left",
      "a Business seat without windows did not lead with its reported credits")
    let spoken = ProviderDashboardCard.spokenState(summary: businessSummary, now: Date())
    expect(spoken.hasPrefix("Credits 120 left") && !spoken.contains("last known"),
      "VoiceOver did not read a fresh Business seat's credits")
    var failedRefresh = businessUsage
    failedRefresh.error = "OpenAI did not respond."
    let failedSummary = AllowanceBuilder.summary(for: failedRefresh)
    expect(failedSummary.paceState == .stale
      && ProviderDashboardCard.spokenState(summary: failedSummary, now: Date()).contains("last known"),
      "a Business seat's kept credits after a failed refresh were read as current")
    var blocked = businessUsage
    blocked.snapshot = UsageSnapshot(
      provider: .openAI, planName: "Business", windows: [], source: "blocked fixture",
      details: [UsageDetail("Status", "Workspace usage limit reached")])
    expect(AllowanceBuilder.summary(for: blocked).leadingFactHeadline == "Workspace usage limit reached",
      "a blocked Business seat's tile repeated the Status label")
    // A tile that moves between a plan fact and a percentage changes its face in place.
    let digits = ReserveFont.digits(ReserveType.summaryValue, .semibold)
    let words = ReserveFont.sans(ReserveType.cardValue, .semibold)
    let tileValue = ReserveLabel("Plan unavailable", font: digits, color: ReserveColor.muted)
    tileValue.setDisplayedText("Credits: 120 left", color: ReserveColor.text, font: words)
    let wordsFont = tileValue.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
    tileValue.setDisplayedText("Plan unavailable", color: ReserveColor.muted, font: digits)
    let digitsFont = tileValue.attributedStringValue.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
    expect(wordsFont == words && digitsFont == digits,
      "a tile kept its old face after switching between a plan fact and other text")

    // Exercise the real login process, browser handoff, queued verification,
    // and cancellation with a local script and fake provider responses.
    let script = "#!/bin/sh\necho https://auth.openai.com/reserve-test\nsleep 1\nexit 0\n"
    do { try script.write(to: directory.appendingPathComponent("login.sh"), atomically: true, encoding: .utf8) }
    catch { failures.append("mock login script could not be saved") }
    await responses.set(.signedOut)
    coordinator.start(.openAI)
    await settle { store.canReopenLoginBrowser(.openAI) }
    expect(store.canReopenLoginBrowser(.openAI), "browser link was not retained during login")
    expect(coordinator.phase == .signingIn, "opening the browser falsely completed connection")
    expect(coordinator.panel?.isVisible != true,
      "an opened browser sign-in showed a window that only asked to wait")
    coordinator.start(.openAI)
    expect(openedBrowserCount == 2, "Connect during a pending sign-in did not reopen the login page")
    expect(coordinator.panel?.isVisible != true, "reopening the login page showed a window")
    await responses.set(.success)
    await settle { coordinator.phase == .connected }
    expect(coordinator.phase == .connected, "successful login did not wait for fresh usage")
    expect(coordinator.activeProvider == nil, "a finished sign-in kept its connection window")
    expect(!store.canReopenLoginBrowser(.openAI), "completed login retained its browser URL")
    coordinator.close()

    // A browser that cannot open is the one sign-in problem that needs a
    // window, and that window is where Cancel lives.
    browserOpens = false
    await responses.set(.signedOut)
    coordinator.start(.openAI)
    await settle { store.loginBrowserFailedToOpen(.openAI) }
    expect(coordinator.phase == .signingIn && coordinator.panel?.isVisible == true,
      "a browser that failed to open was not reported in a window")
    browserOpens = true
    let callsBeforeCancellation = await responses.calls
    click("connection-close", in: coordinator.panel)
    await responses.set(.success)
    try? await Task.sleep(for: .milliseconds(1200))
    let callsAfterCancellation = await responses.calls
    expect(coordinator.activeProvider == nil && store.states[.openAI]?.isConnecting == false,
      "cancelled login stayed active")
    expect(!store.canReopenLoginBrowser(.openAI), "cancelled login retained its browser URL")
    expect(callsBeforeCancellation == callsAfterCancellation, "cancelled login started a late usage check")

    await responses.set(.signedOut)
    coordinator.start(.openAI)
    await settle { store.canReopenLoginBrowser(.openAI) }
    await responses.set(.offline)
    await settle { coordinator.phase == .unavailable }
    expect(coordinator.phase == .unavailable, "login success masked unavailable usage")
    coordinator.close()

    do {
      try "#!/bin/sh\nexit 1\n".write(
        to: directory.appendingPathComponent("login.sh"), atomically: true, encoding: .utf8)
    } catch { failures.append("failed-login fixture could not be saved") }
    await responses.set(.signedOut)
    coordinator.start(.openAI)
    await settle { coordinator.phase == .needsSignIn }
    try? await Task.sleep(for: .milliseconds(120))
    expect(coordinator.phase == .needsSignIn && store.states[.openAI]?.isConnecting == false,
      "failed login retried automatically instead of offering an explicit retry")
    expect(visibleText("connection-detail", in: coordinator.panel)?.contains("sign-in was not completed") == true,
      "a failed sign-in did not show its reason")
    coordinator.close()

    // A helper can report an error after the account was already connected in
    // the browser. Usage decides whether the sign-in finished, not the exit
    // status, and the browser must not open a second time to prove it.
    do {
      try "#!/bin/sh\necho https://auth.openai.com/reserve-test\nsleep 1\nexit 1\n".write(
        to: directory.appendingPathComponent("login.sh"), atomically: true, encoding: .utf8)
    } catch { failures.append("verified-login fixture could not be saved") }
    await responses.set(.signedOut)
    openedBrowserCount = 0
    coordinator.start(.openAI)
    await settle { store.canReopenLoginBrowser(.openAI) }
    await responses.set(.success)
    await settle { coordinator.phase == .connected }
    expect(coordinator.phase == .connected && openedBrowserCount == 1,
      "a completed sign-in was discarded because its helper exited with an error")
    expect(store.states[.openAI]?.requiresConnection == false
      && store.states[.openAI]?.isConnecting == false
      && store.states[.openAI]?.error == nil,
      "verified sign-in left the account marked as unfinished")
    coordinator.close()
    openedBrowserCount = 0

    // Cursor prints a storage error but exits zero. Also cover a successful
    // exit whose subsequent status check still finds no saved session.
    for diagnostic in ["Failed to store authentication tokens. Please try again.", ""] {
      let cursorScript = "#!/bin/sh\necho 'https://cursor.com/loginDeepControl?challenge=abcdefghijklmnopqrstuvwxyz0123456789-_ABCDE&uuid=123e4567-e89b-12d3-a456-426614174000&mode=login&redirectTarget=cli'\nsleep 0.1\necho '\(diagnostic)'\nexit 0\n"
      do { try cursorScript.write(to: directory.appendingPathComponent("login.sh"), atomically: true, encoding: .utf8) }
      catch { failures.append("Cursor storage failure fixture could not be saved") }
      await responses.set(.signedOut)
      let beforeCursorLogin = openedBrowserCount
      coordinator.start(.cursor)
      await settle { coordinator.phase == .signInNotSaved }
      expect(coordinator.phase == .signInNotSaved && store.loginFailedToSave(.cursor),
        "Cursor storage failure returned to browser sign-in instead of explaining the Mac problem")
      expect(openedBrowserCount == beforeCursorLogin + 1 && store.states[.cursor]?.isConnecting == false,
        "Cursor storage failure retried login or stayed busy")
      coordinator.close()
      expect(coordinator.panel == nil, "Cursor failed-login window did not close")
    }

    // A pending response must not repopulate a disconnected account or cache.
    await responses.set(.slowSuccess)
    coordinator.start(.cursor)
    await settle { store.states[.cursor]?.isRefreshing == true }
    try? await Task.sleep(for: .milliseconds(50))
    store.disconnect(.cursor)
    try? await Task.sleep(for: .milliseconds(350))
    expect(!store.isEnabled(.cursor) && store.states[.cursor]?.snapshot == nil
      && store.states[.cursor]?.localUsage == nil && !store.cursorKeychainReadAllowed,
      "late response restored a disconnected account")
    let saved = await cache.load()
    expect(saved[.cursor] == nil, "disconnected account survived in the snapshot cache")
    expect(coordinator.activeProvider == nil, "disconnect left the connection window open")

    // A provider that ignores normal termination must not survive Cancel.
    let stubborn = Process()
    stubborn.executableURL = URL(fileURLWithPath: "/bin/sh")
    stubborn.arguments = ["-c", "trap '' TERM; exec /bin/sleep 30"]
    stubborn.standardInput = FileHandle.nullDevice
    stubborn.standardOutput = FileHandle.nullDevice
    stubborn.standardError = FileHandle.nullDevice
    do {
      try stubborn.run()
      try? await Task.sleep(for: .milliseconds(80))
      ProcessRunner.stop(stubborn)
      await settle { !stubborn.isRunning }
      expect(!stubborn.isRunning, "cancelled provider survived SIGTERM escalation")
      if stubborn.isRunning { ProcessRunner.stop(stubborn) }
    } catch { failures.append("could not launch the cancellation fixture") }

    failures += await self.checkRefreshScheduling(in: directory)
    failures += await self.checkManualRefreshScansLocalHistory(in: directory)
    failures += await self.checkCachedHistoryPublication(in: directory)
    failures += await self.checkHourlyHistoryBeforeBackfill(in: directory)
    failures += await self.checkLoginHandoff(in: directory)
    failures += await self.checkEarlyCompletions(in: directory)
    failures += await self.checkClaudeCodeSetup(in: directory)
    failures += self.checkPhaseTable()
    failures += self.checkDashboardHotKeyRegistration()
    failures += self.checkAdaptiveRefresh(in: directory)
    failures += await self.checkAddedAccounts(in: directory)
    failures += await self.checkClaudeTeamSeats(in: directory)
    failures += await self.checkClaudeFolderHistoryChange(in: directory)

    // Render actual native controls for each step, with no real credentials.
    let preview = ProviderConnectionPanel(provider: .anthropic)
    defer { preview.close() }
    for (name, phase) in [
      ("setup", ProviderSetupCoordinator.Phase.needsInstall),
      ("browser", .signingIn), ("permission", .needsAccess),
      ("unavailable", .unavailable), ("access-denied", .accessDenied),
      ("access-not-allowed", .accessNotGranted), ("could-not-start", .signInCouldNotStart),
      ("sign-in-first", .needsSignIn), ("failed", .failed),
    ] {
      preview.update(phase: phase, canReopenBrowser: true,
        detail: phase == .signingIn || phase == .needsAccess ? nil
          : "Could not start Claude Code sign-in: Reserve could not prepare its browser handoff.")
      preview.markAsSimulation()
      preview.show()
      try? await Task.sleep(for: .milliseconds(50))
      if let root = preview.contentView {
        for field in LifecycleSelfTest.descendants(of: root).compactMap({ $0 as? NSTextField })
        where !field.isHiddenOrHasHiddenAncestor {
          let cellHeight = field.cell?.cellSize(forBounds:
            NSRect(x: 0, y: 0, width: field.bounds.width, height: 1000)).height ?? 0
          expect(cellHeight <= field.bounds.height + 1, "\(name) text is clipped")
          expect(root.bounds.contains(field.convert(field.bounds, to: root)), "\(name) text exceeds window")
        }
      }
      do { try preview.render(to: evidence.appendingPathComponent("\(name).png")) }
      catch { failures.append("\(name) screenshot could not be saved") }
    }
    let keyPreview = ProviderConnectionPanel(provider: .kimi)
    defer { keyPreview.close() }
    for (name, phase) in [
      ("kimi-key", ProviderSetupCoordinator.Phase.needsKey), ("kimi-checking", .savingKey),
    ] {
      keyPreview.update(phase: phase)
      keyPreview.show()
      try? await Task.sleep(for: .milliseconds(50))
      if let root = keyPreview.contentView {
        for field in LifecycleSelfTest.descendants(of: root).compactMap({ $0 as? NSTextField })
        where !field.isHiddenOrHasHiddenAncestor {
          expect(root.bounds.contains(field.convert(field.bounds, to: root)), "\(name) text exceeds window")
        }
      }
      do { try keyPreview.render(to: evidence.appendingPathComponent("\(name).png")) }
      catch { failures.append("\(name) screenshot could not be saved") }
    }
    let manualPreview = ProviderConnectionPanel(provider: .copilot)
    defer { manualPreview.close() }
    for (name, phase) in [
      ("copilot-install", ProviderSetupCoordinator.Phase.needsInstall),
      ("copilot-manual-setup", .waitingForManualSetup), ("copilot-unavailable", .unavailable),
    ] {
      manualPreview.update(phase: phase)
      manualPreview.show()
      try? await Task.sleep(for: .milliseconds(50))
      if let root = manualPreview.contentView {
        for field in LifecycleSelfTest.descendants(of: root).compactMap({ $0 as? NSTextField }) {
          let cellHeight = field.cell?.cellSize(forBounds:
            NSRect(x: 0, y: 0, width: field.bounds.width, height: 1000)).height ?? 0
          expect(cellHeight <= field.bounds.height + 1, "\(name) text is clipped")
          expect(root.bounds.contains(field.convert(field.bounds, to: root)), "\(name) text exceeds window")
        }
      }
      do { try manualPreview.render(to: evidence.appendingPathComponent("\(name).png")) }
      catch { failures.append("\(name) screenshot could not be saved") }
    }
    return failures
  }

  /// Explicit Refresh scans enabled local history even when Insights is closed.
  /// A failed scan keeps the previous totals and does not start the quiet period.
  /// The scanner is a closure over synthetic totals, never this Mac's logs.
  private static func checkManualRefreshScansLocalHistory(in directory: URL) async -> [String] {
    var failures: [String] = []
    func expect(_ value: Bool, _ message: String) {
      if !value { failures.append(message) }
    }
    let previous = LocalUsageSummary(
      provider: .openAI, periodDays: 30, inputTokens: 40, cachedInputTokens: 25,
      cacheWriteInputTokens: 0, outputTokens: 10,
      apiEquivalentCostUSD: 1.25, cacheSavingsUSD: 0.11, todayTokens: 7, cycleTokens: 50,
      fetchedAt: Date(timeIntervalSince1970: 1_700_000_000),
      source: "synthetic previous scan")
    let replacement = LocalUsageSummary(
      provider: .openAI, periodDays: 30, inputTokens: 80, outputTokens: 20,
      apiEquivalentCostUSD: 2.5, todayTokens: 9, fetchedAt: Date(timeIntervalSince1970: 1_700_000_100),
      source: "synthetic fresh scan")
    let planKeys = PlanKeyStorage(hasKey: { _ in false }, save: { _, _ in }, delete: { _ in })

    let cachedGate = HistoryScanGate()
    let cached = Self.historyRefreshStore(
      directory: directory, name: "cached-startup", planKeys: planKeys,
      scan: { _, _ in
        await cachedGate.enter()
        return [.openAI: replacement]
      },
      cachedLocalUsageLoad: { providers, _ in
        guard providers == [.openAI] else { return [:] }
        return [.openAI: previous]
      })
    cached.refreshAll(manual: true)
    for _ in 0..<150 {
      if await cachedGate.started { break }
      try? await Task.sleep(for: .milliseconds(20))
    }
    let cachedState = cached.orderedStates.first { $0.provider == .openAI }!
    expect(
      cachedState.localUsage == previous && cachedState.localHistoryUpdating,
      "a slow first scan hid the published local totals")
    expect(
      cachedState.localHistoryCheckedAt == nil,
      "loading saved totals was treated as a successful new scan")
    let cachedCard = ProviderDashboardCard(
      summary: AllowanceBuilder.summary(for: cachedState), now: Date(),
      isSelectedForMenuBar: false, isExpanded: true,
      connectProvider: { _ in }, selectMenuBarProvider: { _ in })
    cachedCard.layoutSubtreeIfNeeded()
    let cachedText = LifecycleSelfTest.descendants(of: cachedCard).compactMap {
      ($0 as? NSTextField)?.stringValue
    }
    expect(
      cachedText.contains("Local tokens, last 30 days")
        && cachedText.contains("Updating activity · showing saved totals")
        && !cachedText.contains("Gathering activity from this Mac…"),
      "the running history update did not explain its retained totals")
    await cachedGate.release()
    await self.settle { !cached.isScanningLocalUsage }
    expect(
      cached.states[.openAI]?.localUsage == replacement
        && cached.orderedStates.first { $0.provider == .openAI }?.localHistoryUpdating == false,
      "a completed scan did not replace cached totals or clear the update note")
    cached.localHistoryEnabled = false
    await cached.loadCachedLocalUsage()
    expect(
      cached.states[.openAI]?.localUsage == nil,
      "loading cached totals restored disabled local history")

    let manual = Self.historyRefreshStore(
      directory: directory, name: "manual", planKeys: planKeys,
      scan: { providers, _ in
        guard providers == [.openAI] else {
          throw UsageProviderError.invalidResponse("scanned \(providers.map(\.rawValue).sorted())")
        }
        return [.openAI: replacement]
      })
    manual.insightsVisible = false
    manual.seedLocalUsageForSelfTest(previous)
    manual.refreshAll(manual: true)
    await self.settle {
      manual.states[.openAI]?.localUsage?.inputTokens == 80 && !manual.isRefreshingAll
    }
    let manualSummary = AllowanceBuilder.summary(for: manual.orderedStates.first { $0.provider == .openAI }!)
    expect(manual.states[.openAI]?.localUsage?.inputTokens == 80,
      "manual refresh did not scan local history while Insights was closed")
    expect(manualSummary.localHistoryCheckedAt != nil && manualSummary.localHistoryError == nil,
      "a successful manual scan did not record its own freshness")
    let quotaChecked = manual.states[.openAI]?.snapshot?.fetchedAt
    expect(quotaChecked != nil && quotaChecked != manualSummary.localHistoryCheckedAt,
      "local history freshness collapsed into the quota timestamp")
    let shown = manualSummary
    // The scan clock is only meaningful beside retained token totals.
    let retained = ProviderSummary(
      provider: shown.provider, planName: shown.planName, allowances: shown.allowances,
      paceState: shown.paceState, serviceStatus: shown.serviceStatus,
      isConnecting: shown.isConnecting, isRefreshing: shown.isRefreshing,
      needsConnection: shown.needsConnection, connectionToolAvailable: shown.connectionToolAvailable,
      requiresKeychainAccess: shown.requiresKeychainAccess, setupAction: shown.setupAction,
      error: shown.error, lastUpdated: shown.lastUpdated, localUsage: previous,
      subscriptionCostUSD: shown.subscriptionCostUSD, quotaSource: shown.quotaSource,
      includedSpend: shown.includedSpend, detailedUsageUnavailable: shown.detailedUsageUnavailable,
      checkedAt: shown.checkedAt, localHistoryEnabled: shown.localHistoryEnabled,
      historyPossible: shown.historyPossible, localHistorySupported: shown.localHistorySupported,
      localHistoryCheckedAt: shown.localHistoryCheckedAt, localHistoryError: shown.localHistoryError)
    let manualCard = ProviderDashboardCard(
      summary: retained, now: Date(), isSelectedForMenuBar: false, isExpanded: true,
      connectProvider: { _ in }, selectMenuBarProvider: { _ in })
    manualCard.layoutSubtreeIfNeeded()
    let manualText = LifecycleSelfTest.descendants(of: manualCard).compactMap { ($0 as? NSTextField)?.stringValue }
    let manualIDs = Set(LifecycleSelfTest.descendants(of: manualCard).compactMap { $0.identifier?.rawValue })
    expect(!manualIDs.contains("usage-local-history-openAI") && manualIDs.contains("usage-checked-openAI"),
      "expanded detail showed a redundant local-history timestamp or hid quota freshness")
    expect(manualText.contains("Last checked") && !manualText.contains("Local history"),
      "expanded detail did not keep only the useful freshness label")
    expect(manualText.contains("Uncached input, 30 days")
      && manualText.contains("Cached input, 30 days")
      && manualText.contains("Output, 30 days")
      && manualText.contains("API cache savings, 30 days")
      && !manualText.contains("Cache writes, 30 days")
      && !manualText.contains("Cache read / write, 30 days")
      && !manualText.contains("Input / output, 30 days")
      && !manualText.contains("This billing cycle"),
      "expanded detail did not show the cache mix and its savings")
    expect(!manualText.contains { $0.contains("synthetic") || $0.contains("/Users") || $0.contains(".jsonl") },
      "local history detail exposed a scanner source or path")

    for (name, savings, unknown, expected) in [
      ("partial", Optional(123.45), Int64(10), "≈ $123 · partial"),
      ("unpriced", nil, Int64(25), "Price unavailable"),
      ("complete", Optional(123.45), Int64(0), "≈ $123"),
    ] {
      var state = ProviderViewState(provider: .openAI, snapshot: manual.states[.openAI]?.snapshot)
      state.localUsage = LocalUsageSummary(
        provider: .openAI, periodDays: 30, inputTokens: 40, cachedInputTokens: 25,
        outputTokens: 10, apiEquivalentCostUSD: 1.25, cacheSavingsUSD: savings,
        unpricedCachedInputTokens: unknown)
      let card = ProviderDashboardCard(
        summary: AllowanceBuilder.summary(for: state), now: Date(),
        isSelectedForMenuBar: false, isExpanded: true,
        connectProvider: { _ in }, selectMenuBarProvider: { _ in })
      card.frame.size = card.fittingSize
      card.layoutSubtreeIfNeeded()
      let text = LifecycleSelfTest.descendants(of: card).compactMap { ($0 as? NSTextField)?.stringValue }
      expect(text.contains("API cache savings, 30 days") && text.contains(expected),
        "\(name) cache savings did not explain their pricing state")
      expect(text.contains("Cache pricing coverage") == (name == "partial"),
        "cache pricing coverage appeared for a complete or unpriced estimate")
      if name == "partial" {
        expect(text.contains("60% of cached input"), "partial savings hid their token coverage")
      }
      let evidence = FileManager.default.temporaryDirectory.appendingPathComponent("reserve-connection-review")
      if let bitmap = card.bitmapImageRepForCachingDisplay(in: card.bounds) {
        card.cacheDisplay(in: card.bounds, to: bitmap)
        do {
          try bitmap.representation(using: .png, properties: [:])?.write(
            to: evidence.appendingPathComponent("cache-savings-\(name).png"))
        } catch { failures.append("cache savings review image could not be saved") }
      } else { failures.append("cache savings review view did not render") }
    }

    let automatic = Self.historyRefreshStore(
      directory: directory, name: "automatic", planKeys: planKeys,
      scan: { _, _ in throw UsageProviderError.unavailable("automatic scan should not run") })
    automatic.insightsVisible = false
    automatic.seedLocalUsageForSelfTest(previous)
    automatic.refreshAll(manual: false)
    await self.settle { !automatic.isRefreshingAll }
    try? await Task.sleep(for: .milliseconds(40))
    expect(automatic.states[.openAI]?.localUsage?.inputTokens == 40,
      "an automatic refresh scanned local history while Insights was closed")
    expect(automatic.orderedStates.first { $0.provider == .openAI }?.localHistoryCheckedAt == nil,
      "an automatic refresh recorded a local history scan that did not run")

    let disabled = Self.historyRefreshStore(
      directory: directory, name: "disabled", planKeys: planKeys,
      scan: { _, _ in throw UsageProviderError.unavailable("disabled scan should not run") })
    disabled.localHistoryEnabled = false
    disabled.insightsVisible = false
    disabled.refreshAll(manual: true)
    await self.settle { !disabled.isRefreshingAll }
    try? await Task.sleep(for: .milliseconds(40))
    expect(disabled.states[.openAI]?.localUsage == nil
      && disabled.orderedStates.first { $0.provider == .openAI }?.localHistoryCheckedAt == nil,
      "manual refresh scanned local history after it was turned off")

    let gate = HistoryScanGate()
    let deduped = Self.historyRefreshStore(
      directory: directory, name: "deduped", planKeys: planKeys,
      scan: { providers, _ in
        await gate.enter()
        return [.openAI: replacement]
      })
    deduped.insightsVisible = false
    deduped.refreshAll(manual: true)
    for _ in 0..<150 {
      if await gate.started { break }
      try? await Task.sleep(for: .milliseconds(20))
    }
    deduped.refreshAll(manual: true)
    await gate.release()
    await self.settle { !deduped.isRefreshingAll && !deduped.isScanningLocalUsage }
    try? await Task.sleep(for: .milliseconds(40))
    expect(await gate.entries == 1, "an in-flight local scan was started twice")

    let failed = Self.historyRefreshStore(
      directory: directory, name: "failed", planKeys: planKeys,
      scan: { _, _ in
        throw UsageProviderError.timedOut("/Users/example/.codex/sessions/private.jsonl")
      })
    failed.insightsVisible = false
    failed.seedLocalUsageForSelfTest(previous)
    failed.refreshAll(manual: true)
    await self.settle { !failed.isRefreshingAll && !failed.isScanningLocalUsage }
    let failedState = failed.orderedStates.first { $0.provider == .openAI }
    expect(failedState?.localUsage?.inputTokens == 40,
      "a failed scan replaced the last successful local totals")
    expect(failedState?.localHistoryCheckedAt == nil,
      "a failed scan advanced the successful local history time")
    let safeError = failedState?.localHistoryError ?? ""
    expect(safeError.contains("timed out") && !safeError.contains("/") && !safeError.contains("private"),
      "scan failure was missing or included a path: \(safeError)")
    let failedSummary = AllowanceBuilder.summary(for: failedState!)
    let failedCard = ProviderDashboardCard(
      summary: failedSummary, now: Date(), isSelectedForMenuBar: false, isExpanded: true,
      connectProvider: { _ in }, selectMenuBarProvider: { _ in })
    failedCard.layoutSubtreeIfNeeded()
    let failedText = LifecycleSelfTest.descendants(of: failedCard).compactMap { ($0 as? NSTextField)?.stringValue }
    expect(failedText.contains(safeError), "expanded detail hid the local history scan failure")
    expect(!failedText.contains { $0.contains("/Users") || $0.contains(".jsonl") || $0.contains("private") },
      "expanded detail showed a path from the failed scan")

    let capacityFailure = HistoryScanFailure()
    let oversized = Self.historyRefreshStore(
      directory: directory, name: "capacity", planKeys: planKeys,
      scan: { _, _ in
        if await capacityFailure.consume() { throw LocalHistoryStorageError.capacityExceeded }
        return [.openAI: replacement]
      })
    oversized.insightsVisible = false
    oversized.refreshAll(manual: true)
    await self.settle { !oversized.isRefreshingAll && !oversized.isScanningLocalUsage }
    let capacityState = oversized.orderedStates.first { $0.provider == .openAI }!
    let capacityMessage = UsageStore.localHistoryFailureMessage(
      LocalHistoryStorageError.capacityExceeded)
    expect(capacityState.localHistoryError == capacityMessage
      && capacityMessage.contains("too large to save"),
      "a history storage failure lost its specific explanation")
    let capacityCard = ProviderDashboardCard(
      summary: AllowanceBuilder.summary(for: capacityState), now: Date(),
      isSelectedForMenuBar: false, isExpanded: true,
      connectProvider: { _ in }, selectMenuBarProvider: { _ in })
    capacityCard.layoutSubtreeIfNeeded()
    let capacityText = LifecycleSelfTest.descendants(of: capacityCard).compactMap {
      ($0 as? NSTextField)?.stringValue
    }
    expect(capacityText.contains(capacityMessage)
      && !capacityText.contains("Gathering activity from this Mac…"),
      "a stopped history scan still claimed it was gathering activity")
    oversized.refreshAll(manual: true)
    await self.settle { !oversized.isRefreshingAll && !oversized.isScanningLocalUsage }
    let recovered = oversized.orderedStates.first { $0.provider == .openAI }
    expect(recovered?.localUsage?.inputTokens == 80 && recovered?.localHistoryError == nil,
      "a successful retry did not replace the storage error with fresh history")

    let retryFlag = HistoryScanFailure()
    let retry = Self.historyRefreshStore(
      directory: directory, name: "retry", planKeys: planKeys,
      scan: { _, _ in
        if await retryFlag.consume() {
          throw UsageProviderError.timedOut("local usage scan")
        }
        return [.openAI: replacement]
      })
    retry.insightsVisible = false
    retry.seedLocalUsageForSelfTest(previous)
    retry.refreshAll(manual: true)
    await self.settle { !retry.isRefreshingAll }
    expect(retry.orderedStates.first { $0.provider == .openAI }?.localHistoryCheckedAt == nil,
      "the failing scan was treated as successful")
    // The follow-up is an automatic sweep. Manual refresh always forces a scan,
    // so only this path can show that the failure did not start the quiet period.
    retry.insightsVisible = true
    retry.refreshAll(manual: false)
    await self.settle {
      retry.states[.openAI]?.localUsage?.inputTokens == 80 && !retry.isRefreshingAll
    }
    expect(retry.states[.openAI]?.localUsage?.inputTokens == 80
      && retry.orderedStates.first { $0.provider == .openAI }?.localHistoryError == nil,
      "a failed scan suppressed the next manual scan for 30 minutes")

    // Success, then failure, then a non-forced retry. The successful time stays,
    // but the failure must still be eligible without clearing that freshness.
    let sequence = HistoryScanSequence()
    let sequenced = Self.historyRefreshStore(
      directory: directory, name: "sequence", planKeys: planKeys,
      scan: { _, _ in
        let step = await sequence.next()
        if step == 1 { return [.openAI: replacement] }
        throw UsageProviderError.timedOut("local usage scan")
      })
    sequenced.insightsVisible = false
    sequenced.refreshAll(manual: true)
    await self.settle { sequenced.states[.openAI]?.localUsage?.inputTokens == 80 && !sequenced.isRefreshingAll }
    let successAt = sequenced.orderedStates.first { $0.provider == .openAI }?.localHistoryCheckedAt
    sequenced.refreshAll(manual: true)
    await self.settle { !sequenced.isRefreshingAll && !sequenced.isScanningLocalUsage }
    expect(sequenced.orderedStates.first { $0.provider == .openAI }?.localHistoryCheckedAt == successAt
      && sequenced.orderedStates.first { $0.provider == .openAI }?.localHistoryError != nil,
      "a failure after success cleared freshness or hid the error")
    sequenced.insightsVisible = true
    sequenced.refreshAll(manual: false)
    await self.settle { !sequenced.isRefreshingAll && !sequenced.isScanningLocalUsage }
    expect(await sequence.count >= 3,
      "a recent success blocked retry after the following scan failed")
    return failures
  }

  private static func historyRefreshStore(
    directory: URL,
    name: String,
    planKeys: PlanKeyStorage,
    scan: @escaping @Sendable (Set<ProviderID>, Date) async throws -> [ProviderID: LocalUsageSummary]
    ,
    cachedLocalUsageLoad: (@Sendable (Set<ProviderID>, Date) async -> [ProviderID: LocalUsageSummary])? = nil,
    dailyHistoryLoad: (@Sendable (Set<ProviderID>, Date) async -> [ProviderID: CachedUsageHistory])? = nil,
    hourlyScanner: LocalHourlyUsageScanner? = nil
  ) -> UsageStore {
    // Stored inside the check's folder, which the caller deletes: a named suite
    // would leave an empty plist in ~/Library/Preferences on every run.
    let suite = directory.appendingPathComponent("defaults-\(name)-\(UUID().uuidString)").path
    let defaults = UserDefaults(suiteName: suite)!
    for provider in ProviderID.defaults {
      defaults.set(provider == .openAI, forKey: "provider.\(provider.rawValue).enabled")
    }
    for provider in APIConsumptionProvider.allCases {
      defaults.set(false, forKey: "apiConsumption.\(provider.rawValue).enabled")
    }
    let store = UsageStore(
      defaults: defaults,
      startAutomatically: false,
      notificationsActive: false,
      cache: SnapshotCache(fileURL: directory.appendingPathComponent("history-\(name)-\(UUID().uuidString).json")),
      fetchOverride: { provider, _ in
        UsageSnapshot(
          provider: provider, planName: "Synthetic plan",
          windows: [
            UsageWindow(
              id: "weekly", label: "Weekly", usedPercent: 20, windowMinutes: 10080,
              resetsAt: Date().addingTimeInterval(86400))
          ],
          fetchedAt: Date().addingTimeInterval(-120),
          source: "isolated history refresh")
      },
      localUsageScan: scan,
      cachedLocalUsageLoad: cachedLocalUsageLoad,
      hourlyUsageScanner: hourlyScanner,
      dailyHistoryLoad: dailyHistoryLoad,
      planKeys: planKeys)
    return store
  }

  private static func checkHourlyHistoryBeforeBackfill(in directory: URL) async -> [String] {
    var failures: [String] = []
    func expect(_ value: Bool, _ message: String) { if !value { failures.append(message) } }
    do {
      let root = directory.appendingPathComponent("hourly-first")
      let codex = root.appendingPathComponent("codex")
      let claude = root.appendingPathComponent("claude")
      for folder in [codex, claude] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
      }
      let now = Date()
      let stamp = ISO8601DateFormatter().string(from: now)
      let context = #"{"type":"turn_context","payload":{"model":"gpt-5.4"}}"#
      let usage = #"{"timestamp":"\#(stamp)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"cached_input_tokens":50,"output_tokens":10}}}}"#
      try Data((context + "\n" + usage + "\n").utf8).write(to: codex.appendingPathComponent("session.jsonl"))
      let scanner = LocalHourlyUsageScanner(roots: .init(codex: codex, claude: claude, grok: root),
        cacheURL: root.appendingPathComponent("hourly.json"))
      let gate = HistoryScanGate()
      let keys = PlanKeyStorage(hasKey: { _ in false }, save: { _, _ in }, delete: { _ in })
      let store = self.historyRefreshStore(directory: root, name: "hourly-first", planKeys: keys,
        scan: { _, _ in await gate.enter(); return [:] }, hourlyScanner: scanner)
      store.insightHistoryDays = 1
      store.localHistoryEnabled = true
      store.refreshAll(manual: true)
      await self.settle { store.publishedHourlyHistory[.openAI] != nil && store.isScanningLocalUsage }
      let series = store.insightSeries(for: .openAI)
      expect(store.isScanningLocalUsage && series.days.last?.tokens == 110,
        "Today waited for the blocked historical backfill")
      expect(series.days.last?.detail?.cached == 50
        && series.days.last?.detail?.models["gpt-5.4"]?.tokens == 110,
        "hourly publication did not supply Today's cache and model detail")
      await gate.release()
      await self.settle { !store.isScanningLocalUsage }
      expect(store.insightSeries(for: .openAI).days.last?.tokens == 110,
        "historical publication replaced Today's timestamped totals")
      store.localHistoryEnabled = false
    } catch { failures.append("hourly-first fixture failed: \(type(of: error))") }
    return failures
  }

  /// Production publication goes through the injected cache loader, not the
  /// test-only publish helper. Selecting 7/30/90 must not scan or reload.
  private static func checkCachedHistoryPublication(in directory: URL) async -> [String] {
    var failures: [String] = []
    func expect(_ value: Bool, _ message: String) {
      if !value { failures.append(message) }
    }
    let scans = HistoryScanSequence()
    let loadCounter = HistoryLoadCounter()
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
    let formatter = DateFormatter()
    formatter.calendar = calendar
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = calendar.timeZone
    formatter.dateFormat = "yyyy-MM-dd"
    let today = formatter.string(from: calendar.startOfDay(for: now))
    let yesterday = formatter.string(
      from: calendar.date(byAdding: .day, value: -1, to: calendar.startOfDay(for: now)) ?? now)
    let day = CachedUsageDay(day: today, tokens: 40, costUSD: 1.5, fetchedAt: now)
    let older = CachedUsageDay(day: yesterday, tokens: 10, costUSD: nil, fetchedAt: now)
    let history = CachedUsageHistory(provider: .openAI, days: [day, older])
    let planKeys = PlanKeyStorage(hasKey: { _ in false }, save: { _, _ in }, delete: { _ in })
    let store = self.historyRefreshStore(
      directory: directory,
      name: "cache-publication",
      planKeys: planKeys,
      scan: { _, _ in
        _ = await scans.next()
        return [
          .openAI: LocalUsageSummary(
            provider: .openAI, periodDays: 30, inputTokens: 40, outputTokens: 0,
            apiEquivalentCostUSD: 1.5, todayTokens: 40, fetchedAt: now,
            source: "synthetic cache publication", origin: .localDevice)
        ]
      },
      dailyHistoryLoad: { providers, _ in
        loadCounter.increment()
        return providers.contains(.openAI) ? [.openAI: history] : [:]
      })
    let loadsBefore = store.dailyHistoryLoadCountForTesting
    let scansBefore = await scans.count
    store.insightHistoryDays = 7
    store.insightHistoryDays = 90
    store.insightHistoryDays = 30
    _ = store.insightSeries(for: .openAI, now: now)
    expect(store.dailyHistoryLoadCountForTesting == loadsBefore,
      "selecting a history range reloaded the cache")
    expect(await scans.count == scansBefore, "selecting a history range started a scan")
    store.localHistoryEnabled = true
    store.refreshAll(manual: true)
    await self.settle { !store.isRefreshingAll && !store.isScanningLocalUsage }
    expect(await scans.count == scansBefore + 1, "a successful scan did not run once")
    expect(loadCounter.count >= 1, "a successful scan did not publish through the loader")
    let series = store.insightSeries(for: .openAI, now: now)
    expect(series.coveredDays >= 1, "published cache days did not reach Insights")
    expect(series.days.contains { $0.day == today && $0.tokens == 40 && $0.costUSD == 1.5 },
      "today's published cost was dropped")
    // Provider account days share the heatmap path; never add them to local totals.
    let account = InsightHistoryRange.series(provider: .cursor, days: 7, now: now,
      published: [:], accountDays: [DailyUsage(day: today, tokens: 99)])
    expect(account.available && account.origin == .providerAccount && account.coveredDays == 1,
      "Cursor account history did not produce heatmap days")
    let local = InsightHistoryRange.series(provider: .openAI, days: 7, now: now,
      published: [.openAI: [InsightHistoryDay(day: today, tokens: 40, costUSD: 1.5)]],
      accountDays: [DailyUsage(day: today, tokens: 999), DailyUsage(day: yesterday, tokens: 888)])
    expect(local.origin == .localDevice && local.coveredDays == 1 && local.days.last?.tokens == 40,
      "account days were mixed into the local range")
    store.setEnabled(.openAI, enabled: false, refreshImmediately: false)
    store.publishCachedHistory([.openAI: history])
    expect(store.insightSeries(for: .openAI, now: now).coveredDays == 2,
      "disabling live monitoring hid a provider's recorded history")
    store.setEnabled(.openAI, enabled: true, refreshImmediately: false)
    let loadsAfterScan = loadCounter.count
    store.insightHistoryDays = 90
    expect(loadCounter.count == loadsAfterScan, "range change after publication reloaded the cache")
    expect(await scans.count == scansBefore + 1, "range change after publication scanned again")
    let hourlyNow = Date()
    let hourlyStart = Calendar.current.startOfDay(for: hourlyNow)
    let hourly = HourlyUsageHistory(provider: .openAI, dayStart: hourlyStart, observedAt: hourlyNow,
      hours: [HourlyUsagePoint(start: hourlyStart, tokens: 40, costUSD: 1.5)])
    store.publishHourlyHistoryForTesting([.openAI: hourly])
    expect(store.insightHourlyHistory(now: hourlyNow)[.openAI] == hourly,
      "published hourly history did not reach Insights")
    expect(store.insightHourlyHistory(now: hourlyNow.addingTimeInterval(86400)).isEmpty,
      "yesterday's hourly timeline survived a day change")
    store.insightHistoryDays = 1
    expect(store.insightHourlyHistory(now: hourlyNow)[.openAI] == hourly
      && loadCounter.count == loadsAfterScan,
      "selecting Today discarded hourly history or read session files")
    store.localHistoryEnabled = false
    expect(store.publishedHourlyHistory.isEmpty && store.insightHourlyHistory(now: hourlyNow).isEmpty,
      "disabling history left hourly detail visible")
    expect(store.publishedDailyHistory.isEmpty, "disabling history left published days visible")
    expect(store.orderedStates.first { $0.provider == .openAI }?.localHistoryError == nil,
      "disabling history left a scan error visible")
    return failures
  }

  /// These stores have isolated preferences/cache and a synthetic fetcher.
  /// No login helper, provider request, or real session history is involved.
  private static func checkRefreshScheduling(in directory: URL) async -> [String] {
    var failures: [String] = []
    for scenario in ["interactive-sweep", "bounded-sweep", "history-cleared"] {
      let suite = ScratchDefaults.makeSuiteName("SchedulingSelfTest")
      guard let defaults = UserDefaults(suiteName: suite) else {
        failures.append("\(scenario): isolated preferences unavailable")
        continue
      }
      defer { ScratchDefaults.remove(suite) }
      let cache = SnapshotCache(fileURL: directory.appendingPathComponent("\(scenario).json"))
      let probe = ConnectionSchedulingProbe(historyThenNone: scenario == "history-cleared")
      let store = UsageStore(
        defaults: defaults, startAutomatically: false, notificationsActive: false, cache: cache,
        fetchOverride: { provider, allowAccess in
          try await probe.fetch(provider, allowAccess: allowAccess)
        },
        openLoginURL: { _ in failures.append("\(scenario): unexpectedly opened sign-in"); return false },
        planKeys: PlanKeyStorage(
          hasKey: { _ in true }, save: { _, _ in }, delete: { _ in },
          availability: { _ in .present }))
      for provider in store.accounts {
        store.setEnabled(provider, enabled: false, refreshImmediately: false)
      }
      if scenario == "interactive-sweep" {
        store.setEnabled(.cursor, enabled: true, refreshImmediately: false)
        var completions = 0
        store.allowKeychainAccess(for: .cursor) { completions += 1 }
        for _ in 0..<100 {
          if await probe.stats().total > 0 { break }
          try? await Task.sleep(for: .milliseconds(10))
        }
        store.refreshAll()
        await settle { !store.isRefreshingAll && store.states[.cursor]?.isRefreshing == false }
        let stats = await probe.stats()
        if stats.total != 1 || stats.interactive != 1 || stats.cancelled != 0 {
          failures.append("scheduled sweep interrupted or duplicated an explicit access check")
        }
        if completions != 1 || store.states[.cursor]?.isConnecting != false
          || store.states[.cursor]?.snapshot == nil {
          failures.append("explicit access did not finish cleanly while a sweep waited")
        }
      } else if scenario == "bounded-sweep" {
        let enabled: Set<ProviderID> = [.openAI, .grok, .cursor, .copilot, .zai, .kimi]
        for provider in enabled {
          store.setEnabled(provider, enabled: true, refreshImmediately: false)
        }
        store.refreshAll()
        await settle { !store.isRefreshingAll }
        let stats = await probe.stats()
        if stats.maximumActive != 2 || stats.total != enabled.count
          || Set(stats.providers) != enabled || stats.cancelled != 0 {
          failures.append("idle sweep did not check exactly the enabled providers with two concurrent fetches")
        }
        if enabled.contains(where: { store.states[$0]?.snapshot == nil
          || store.states[$0]?.isRefreshing != false }) {
          failures.append("bounded sweep left an enabled provider unfinished")
        }
      } else {
        store.setEnabled(.cursor, enabled: true, refreshImmediately: false)
        store.refresh(.cursor)
        await settle { store.states[.cursor]?.isRefreshing == false }
        if store.states[.cursor]?.localUsage?.origin != .providerAccount {
          failures.append("account-history fixture did not populate Insights")
        }
        store.refresh(.cursor)
        await settle { store.states[.cursor]?.isRefreshing == false }
        let saved = await cache.load()
        if store.states[.cursor]?.snapshot?.accountUsage != nil
          || store.states[.cursor]?.localUsage != nil || saved[.cursor]?.accountUsage != nil {
          failures.append("account history survived a newer snapshot without account history")
        }
      }
      for provider in store.accounts { store.cancelConnection(provider) }
    }
    return failures
  }

  /// A helper that prints nothing must not leave the person waiting without
  /// a window, and Claude falls back to a trusted stdout URL only after its
  /// `$BROWSER` handoff has missed the deadline. Short deadline, local scripts,
  /// synthetic usage: no real helper, browser or account is involved.
  private static func checkLoginHandoff(in directory: URL) async -> [String] {
    var failures: [String] = []
    func expect(_ value: Bool, _ message: String) {
      if !value { failures.append(message) }
    }
    let suite = ScratchDefaults.makeSuiteName("HandoffSelfTest")
    guard let defaults = UserDefaults(suiteName: suite) else { return ["handoff: isolated preferences unavailable"] }
    defer { ScratchDefaults.remove(suite) }
    let script = directory.appendingPathComponent("handoff-login.sh")
    let responses = ConnectionTestResponses()
    var opened: [URL] = []
    let store = UsageStore(
      defaults: defaults, startAutomatically: false, notificationsActive: false,
      cache: SnapshotCache(fileURL: directory.appendingPathComponent("handoff.json")),
      fetchOverride: { provider, allowAccess in try await responses.fetch(provider, allowAccess: allowAccess) },
      loginCommandOverride: { _ in ("/bin/sh", [script.path]) },
      openLoginURL: { opened.append($0); return true },
      planKeys: PlanKeyStorage(hasKey: { _ in false }, save: { _, _ in }, delete: { _ in }),
      loginHandoffDeadline: .milliseconds(300))
    let coordinator = ProviderSetupCoordinator(store: store)
    defer { coordinator.close() }

    // Nothing from the helper at first: the window comes back and says so,
    // then offers the browser again once the page does arrive.
    do {
      try "#!/bin/sh\nsleep 1\necho https://auth.openai.com/reserve-late\nsleep 2\n".write(
        to: script, atomically: true, encoding: .utf8)
    } catch { return ["handoff: login fixture could not be saved"] }
    await responses.set(.signedOut)
    coordinator.start(.openAI)
    await settle { store.states[.openAI]?.isConnecting == true }
    expect(coordinator.phase == .signingIn && coordinator.panel?.isVisible != true,
      "handoff: the sign-in window appeared before the deadline")
    await settle { coordinator.panel?.isVisible == true }
    expect(coordinator.phase == .signingIn && coordinator.panel?.isVisible == true
      && text("connection-message", in: coordinator.panel) == "Waiting for Codex to open the sign-in page…",
      "handoff: a helper that opened nothing left the person waiting without a window")
    expect(buttonVisible("connection-close", in: coordinator.panel),
      "handoff: the waiting window offered no way to cancel")
    coordinator.panel?.markAsSimulation()
    let evidence = FileManager.default.temporaryDirectory.appendingPathComponent(
      "reserve-connection-review", isDirectory: true)
    try? coordinator.panel?.render(to: evidence.appendingPathComponent("waiting-for-helper.png"))
    await settle { store.canReopenLoginBrowser(.openAI) }
    expect(opened.last?.absoluteString == "https://auth.openai.com/reserve-late"
      && coordinator.panel?.isVisible == true
      && buttonTitle("connection-primary", in: coordinator.panel) == "Open browser again",
      "handoff: a late sign-in page did not offer Open browser again")
    coordinator.close()

    // Claude's pipe never receives a URL; a trusted stdout URL is used, but
    // only after the deadline.
    opened.removeAll()
    do {
      try "#!/bin/sh\necho 'https://claude.ai/oauth/authorize?state=stdout-only'\nsleep 3\n".write(
        to: script, atomically: true, encoding: .utf8)
    } catch { return failures + ["handoff: Claude fixture could not be saved"] }
    coordinator.start(.anthropic)
    await settle { coordinator.phase == .needsSignIn }
    click("connection-primary", in: coordinator.panel)
    try? await Task.sleep(for: .milliseconds(120))
    expect(opened.isEmpty, "handoff: Claude used stdout before its browser handoff deadline")
    await settle { !opened.isEmpty }
    expect(opened.first?.absoluteString == "https://claude.ai/oauth/authorize?state=stdout-only"
      && opened.count == 1 && store.canReopenLoginBrowser(.anthropic),
      "handoff: Claude ignored a trusted stdout URL after its browser handoff missed the deadline")
    coordinator.close()

    // An untrusted stdout URL is still never opened.
    opened.removeAll()
    do {
      try "#!/bin/sh\necho 'https://claude.ai.example.org/oauth/authorize'\nsleep 2\n".write(
        to: script, atomically: true, encoding: .utf8)
    } catch { return failures + ["handoff: untrusted fixture could not be saved"] }
    coordinator.start(.anthropic)
    await settle { coordinator.phase == .needsSignIn }
    click("connection-primary", in: coordinator.panel)
    await settle { coordinator.panel?.isVisible == true && store.loginHandoffIsOverdue(.anthropic) }
    try? await Task.sleep(for: .milliseconds(100))
    expect(opened.isEmpty && store.loginHandoffIsOverdue(.anthropic),
      "handoff: an untrusted stdout URL was opened")
    coordinator.close()
    return failures
  }

  /// Every early return hands back to its caller exactly once, so a window
  /// waiting on it can never stay in a busy step.
  /// Claude is signed in through Claude Code. Without it, or with a copy too
  /// old for `auth login --claudeai`, the window asks to install or update
  /// first and names the reason, instead of a sign-in that cannot start.
  private static func checkClaudeCodeSetup(in directory: URL) async -> [String] {
    var failures: [String] = []
    let suite = ScratchDefaults.makeSuiteName("ClaudeCodeSetupSelfTest")
    guard let defaults = UserDefaults(suiteName: suite) else { return ["claude code: isolated preferences unavailable"] }
    defer { ScratchDefaults.remove(suite) }
    let responses = ConnectionTestResponses()
    await responses.set(.signedOut)
    let selection = ClaudeCodeSelectionFixture()
    let store = UsageStore(
      defaults: defaults, startAutomatically: false, notificationsActive: false,
      cache: SnapshotCache(fileURL: directory.appendingPathComponent("claude-code.json")),
      fetchOverride: { provider, allowAccess in try await responses.fetch(provider, allowAccess: allowAccess) },
      openLoginURL: { _ in failures.append("claude code: unexpectedly opened sign-in"); return false },
      planKeys: PlanKeyStorage(hasKey: { _ in false }, save: { _, _ in }, delete: { _ in }),
      claudeCodeSelection: { await selection.current })
    for provider in store.accounts { store.setEnabled(provider, enabled: false, refreshImmediately: false) }

    let cases: [(ClaudeCodeHelper.Selection, ProviderSetupCoordinator.Phase, String, String)] = [
      (.missing, .needsInstall, "Claude Code is not installed", "Install Claude Code to show plan limits"),
      (.tooOld(path: "/usr/local/bin/claude", version: "2.1.70"), .needsUpdate,
        "Claude Code 2.1.70 is too old", "Update Claude Code to show plan limits"),
    ]
    for (fixture, phase, detail, cardMessage) in cases {
      await selection.set(fixture)
      let coordinator = ProviderSetupCoordinator(store: store)
      coordinator.start(.anthropic)
      await settle { coordinator.phase == phase }
      if coordinator.phase != phase {
        failures.append("claude code: \(fixture) opened \(coordinator.phase) instead of \(phase)")
      }
      if visibleText("connection-detail", in: coordinator.panel)?.contains(detail) != true {
        failures.append("claude code: the window did not say \"\(detail)\"")
      }
      if let state = store.states[.anthropic] {
        let action = AllowanceBuilder.summary(for: state).setupAction
        if action?.message(for: .anthropic) != cardMessage {
          failures.append("claude code: the card said \(action?.message(for: .anthropic) ?? "nothing") instead of \(cardMessage)")
        }
      }
      coordinator.close()
    }
    // Waiting only for Keychain permission needs no Claude Code: allowing
    // access reads the limits, so the permission screen keeps its own words.
    await selection.set(.missing)
    await responses.set(.deniedPermission)
    let access = ProviderSetupCoordinator(store: store)
    access.start(.anthropic)
    await settle { access.phase == .needsAccess }
    if access.phase != .needsAccess || store.states[.anthropic]?.requiresInstallation == true {
      failures.append("claude code: a permission request turned into \(access.phase) asking to install")
    }
    access.close()
    await responses.set(.signedOut)

    // With a current Claude Code the same signed-out state asks to sign in.
    await selection.set(.ready("/Users/test/.local/bin/claude"))
    let coordinator = ProviderSetupCoordinator(store: store)
    coordinator.start(.anthropic)
    await settle { coordinator.phase == .needsSignIn }
    if coordinator.phase != .needsSignIn {
      failures.append("claude code: a current Claude Code opened \(coordinator.phase) instead of sign-in")
    }
    coordinator.close()
    for provider in store.accounts { store.cancelConnection(provider) }

    // Once Reserve has installed Claude Code on a Mac with no stored sign-in,
    // there is nothing to replace, so the browser opens without the
    // "replaces the sign-in" stop. A sign-in that exists but is rejected
    // (another organization, expired) keeps the stop even after an install.
    let script = directory.appendingPathComponent("claude-code-login.sh")
    do { try "#!/bin/sh\nsleep 5\n".write(to: script, atomically: true, encoding: .utf8) }
    catch { return failures + ["claude code: login fixture could not be saved"] }
    for (mode, expected) in [
      (ConnectionTestResponses.Mode.noStoredSignIn, ProviderSetupCoordinator.Phase.signingIn),
      (.signedOut, .needsSignIn),
    ] {
      await selection.set(.missing)
      await responses.set(mode)
      let installStore = UsageStore(
        defaults: defaults, startAutomatically: false, notificationsActive: false,
        cache: SnapshotCache(fileURL: directory.appendingPathComponent("claude-code-install-\(mode).json")),
        fetchOverride: { provider, allowAccess in try await responses.fetch(provider, allowAccess: allowAccess) },
        loginCommandOverride: { _ in ("/bin/sh", [script.path]) },
        openLoginURL: { _ in false },
        planKeys: PlanKeyStorage(hasKey: { _ in false }, save: { _, _ in }, delete: { _ in }),
        claudeCodeSelection: { await selection.current })
      for provider in installStore.accounts {
        installStore.setEnabled(provider, enabled: false, refreshImmediately: false)
      }
      let installer = InstallingFixture(selection: selection)
      let installing = ProviderSetupCoordinator(store: installStore, installer: installer)
      installing.start(.anthropic)
      await settle { installing.phase == .needsInstall }
      click("connection-primary", in: installing.panel)
      await settle { installing.phase == expected && (expected != .signingIn
        || installStore.loginLaunchCount(for: .anthropic) == 1) }
      if await installer.installs != 1 {
        failures.append("claude code (\(mode)): Install and continue did not run the installer once")
      }
      if installing.phase != expected {
        failures.append("claude code (\(mode)): after installing, sign-in reached \(installing.phase) instead of \(expected)")
      }
      let launches = installStore.loginLaunchCount(for: .anthropic)
      if launches != (expected == .signingIn ? 1 : 0) {
        failures.append("claude code (\(mode)): after installing, sign-in launched \(launches) times")
      }
      installing.close()
      for provider in installStore.accounts { installStore.cancelConnection(provider) }
    }
    await responses.set(.signedOut)
    return failures
  }

  private static func checkEarlyCompletions(in directory: URL) async -> [String] {
    var failures: [String] = []
    let suite = ScratchDefaults.makeSuiteName("CompletionSelfTest")
    guard let defaults = UserDefaults(suiteName: suite) else { return ["completions: isolated preferences unavailable"] }
    defer { ScratchDefaults.remove(suite) }
    let script = directory.appendingPathComponent("completion-login.sh")
    do { try "#!/bin/sh\nsleep 0.4\nexit 1\n".write(to: script, atomically: true, encoding: .utf8) }
    catch { return ["completions: login fixture could not be saved"] }
    let responses = ConnectionTestResponses()
    await responses.set(.signedOut)
    let store = UsageStore(
      defaults: defaults, startAutomatically: false, notificationsActive: false,
      cache: SnapshotCache(fileURL: directory.appendingPathComponent("completions.json")),
      fetchOverride: { provider, allowAccess in try await responses.fetch(provider, allowAccess: allowAccess) },
      loginCommandOverride: { _ in ("/bin/sh", [script.path]) },
      openLoginURL: { _ in failures.append("completions: unexpectedly opened sign-in"); return false },
      planKeys: PlanKeyStorage(hasKey: { _ in false }, save: { _, _ in }, delete: { _ in }))
    for provider in store.accounts { store.setEnabled(provider, enabled: false, refreshImmediately: false) }

    var counts: [String: Int] = [:]
    store.refresh(.openAI) { counts["refresh-disabled", default: 0] += 1 }
    store.allowKeychainAccess(for: .openAI) { counts["access-unsupported", default: 0] += 1 }
    store.connect(.zai) { counts["key-disabled", default: 0] += 1 }
    store.connect(.gemini) { counts["terminal-disabled", default: 0] += 1 }
    store.setEnabled(.grok, enabled: true, refreshImmediately: false)
    store.connect(.grok) { counts["login-first", default: 0] += 1 }
    store.connect(.grok) { counts["login-while-running", default: 0] += 1 }
    await settle { counts["login-first"] != nil && counts["login-while-running"] != nil }
    try? await Task.sleep(for: .milliseconds(150))
    for name in ["refresh-disabled", "access-unsupported", "key-disabled", "terminal-disabled",
      "login-first", "login-while-running"] where counts[name] != 1 {
      failures.append("completions: \(name) finished \(counts[name] ?? 0) times instead of once")
    }
    if store.loginLaunchCount(for: .grok) != 1 {
      failures.append("completions: a second Connect launched a second sign-in helper")
    }
    for provider in store.accounts { store.cancelConnection(provider) }
    return failures
  }

  /// Which window each failed check opens. Built through the same state
  /// update a real refresh applies, one row per `UsageProviderError`.
  /// Adding accounts follows each kind's descriptor: a folder of its own for
  /// a helper that keeps one sign-in per folder, a key of its own for a key
  /// plan, and a refusal for a helper with one sign-in per Mac. Folders are
  /// made under a temporary home, never the real one.
  private static func checkAddedAccounts(in directory: URL) async -> [String] {
    var failures: [String] = []
    func expect(_ value: Bool, _ message: String) {
      if !value { failures.append("added accounts: \(message)") }
    }
    let suite = ScratchDefaults.makeSuiteName("AddedAccountsSelfTest")
    guard let defaults = UserDefaults(suiteName: suite) else { return ["added accounts: preferences unavailable"] }
    defer { ScratchDefaults.remove(suite) }
    let home = directory.appendingPathComponent("added-accounts-home-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    var savedPlanKeys: [ProviderID: String] = [:]
    let keys = PlanKeyStorage(
      hasKey: { savedPlanKeys[$0] != nil },
      save: { key, provider in savedPlanKeys[provider] = key },
      delete: { savedPlanKeys[$0] = nil })
    // Every adapter names its kind; the store credits the account it asked.
    let store = UsageStore(
      defaults: defaults, startAutomatically: false,
      cache: SnapshotCache(fileURL: home.appendingPathComponent("snapshots.json")),
      fetchOverride: { provider, _ in
        UsageSnapshot(
          provider: ProviderID(kind: provider.kind), windows: [
            UsageWindow(id: "test", label: "Test", usedPercent: 10, resetsAt: nil)
          ], source: "Test")
      },
      planKeys: keys)
    store.accountsHome = home

    expect((try? store.addAccount(kind: .cursor)) == nil, "Cursor added a second account it cannot keep apart")
    expect(AccountAddition.action(for: .cursor, defaultConnected: true) != .addAccount,
      "Cursor offered a second account")
    expect(AccountAddition.action(for: .openAI, defaultConnected: false) == .connectDefault,
      "an unconnected OpenAI default was skipped in favour of a second account")

    guard let codex = try? store.addAccount(kind: .openAI), let codexTwo = try? store.addAccount(kind: .openAI),
      let grok = try? store.addAccount(kind: .grok), let zai = try? store.addAccount(kind: .zai)
    else { return failures + ["added accounts: an account could not be added"] }

    let codexFolder = home.appendingPathComponent(".codex-accounts/\(codex.instance ?? "")").path
    expect(store.accountFolder(for: codex)?.path == codexFolder, "Codex account folder is not under ~/.codex-accounts")
    let permissions = (try? FileManager.default.attributesOfItem(atPath: codexFolder))?[.posixPermissions] as? Int
    expect(permissions == 0o700, "Codex account folder is not private")
    expect(store.helperEnvironment(for: codex, base: [:])["CODEX_HOME"] == codexFolder,
      "Codex launches for the added account do not carry CODEX_HOME")
    expect(store.helperEnvironment(for: .openAI, base: [:])["CODEX_HOME"] == nil,
      "the default OpenAI account was pointed at a folder")
    expect(store.helperEnvironment(for: grok, base: [:])["GROK_HOME"] == store.accountFolder(for: grok)?.path
      && store.accountFolder(for: grok)?.path.contains("/.grok-accounts/") == true,
      "Grok launches for the added account do not carry GROK_HOME")
    expect(store.accountFolder(for: zai) == nil && savedPlanKeys.isEmpty,
      "a key plan account got a folder or a key it was not given")
    expect(ProviderAccountLabels.neutralLabel(for: codex) == "Account 2"
      && ProviderAccountLabels.neutralLabel(for: codexTwo) == "Account 3"
      && ProviderAccountLabels.neutralLabel(for: grok) == "Account 2",
      "added accounts were not numbered per provider")

    expect((try? store.setAccountFolder(home.appendingPathComponent(".codex").path, for: codex)) == nil,
      "an added Codex account accepted Codex's default home")
    expect((try? store.setAccountFolder(codexFolder, for: codexTwo)) == nil,
      "two Codex accounts were allowed to share one folder")

    if let state = store.states[zai] {
      expect(ProviderSetupCoordinator.phase(after: state) == .needsKey, "an added Z.ai account did not ask for its key")
    }
    try? await store.savePlanKey("test-zai-added-key-0123456789", for: zai)
    await settle { store.states[zai]?.snapshot != nil }
    expect(savedPlanKeys[zai] != nil && savedPlanKeys[.zai] == nil,
      "the added Z.ai key was not saved under its own account")
    expect(store.states[zai]?.snapshot?.provider == zai,
      "the added account's reading was credited to the default account")

    let reloaded = UsageStore(defaults: defaults, startAutomatically: false, planKeys: keys)
    expect(Set([codex, codexTwo, grok, zai]).isSubset(of: Set(reloaded.accounts)),
      "added accounts did not survive a relaunch")

    // A folder accepted earlier and later replaced by a link to the default
    // home must not be launched with.
    if let twoFolder = try? store.setAccountFolder(home.appendingPathComponent("codex-two").path, for: codexTwo) {
      let codexHome = home.appendingPathComponent(".codex", isDirectory: true)
      try? FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
      try? FileManager.default.removeItem(at: twoFolder.url)
      try? FileManager.default.createSymbolicLink(at: twoFolder.url, withDestinationURL: codexHome)
      store.setEnabled(codexTwo, enabled: true)
      store.connect(codexTwo)
      expect(store.states[codexTwo]?.requiresConfigDirectory == true
        && store.states[codexTwo]?.error?.contains("first OpenAI account") == true,
        "an added Codex account whose folder became a link to ~/.codex was still used")
    } else {
      failures.append("added accounts: a fresh Codex folder was refused")
    }

    try? await store.removeAccountAndKey(zai)
    expect(savedPlanKeys[zai] == nil && !store.accounts.contains(zai), "removing a Z.ai account kept its key")
    try? store.removeAccount(codex)
    expect(!store.accounts.contains(codex) && FileManager.default.fileExists(atPath: codexFolder)
      && defaults.string(forKey: "\(codex.rawValue).configDirectory") == nil,
      "removing a Codex account did not forget it, or deleted its folder")
    // Personal Max is exhausted tonight while a Team seat has capacity.
    // A shared email and a retained dashboard must not join either reading.
    if let team = try? store.addClaudeAccount() {
      let now = Date()
      let personal = UsageSnapshot(provider: .anthropic, planName: "Max", windows: [
        UsageWindow(id: "weekly", label: "Weekly", usedPercent: 100,
          windowMinutes: 10080, resetsAt: now.addingTimeInterval(3600)),
      ], source: "Fixture personal")
      let nimbus = UsageSnapshot(provider: team, planName: "Team", windows: [
        UsageWindow(id: "five-hour", label: "5 hours", usedPercent: 16,
          windowMinutes: 300, resetsAt: now.addingTimeInterval(7200)),
      ], source: "Fixture Team")
      _ = store.replaceSnapshotForSelfTest(.anthropic, snapshot: personal)
      _ = store.replaceSnapshotForSelfTest(team, snapshot: nimbus)
      let deviceUsage = LocalUsageSummary(provider: .anthropic, periodDays: 30,
        inputTokens: 123, outputTokens: 456, apiEquivalentCostUSD: 1)
      store.seedLocalUsageForSelfTest(deviceUsage, provider: .anthropic)
      let states = store.orderedStates.filter { $0.provider.isAnthropic }
      let summaries = states.map { AllowanceBuilder.summary(for: $0, now: now) }
      expect(summaries.first { $0.provider == .anthropic }?.primary?.remainingPercent == 0,
        "personal exhaustion was replaced by the Team allowance")
      expect(summaries.first { $0.provider == team }?.primary?.remainingPercent == 84,
        "the Team allowance was replaced by personal exhaustion")
      expect(summaries.first { $0.provider == .anthropic }
        .map { $0.localUsage == nil && $0.hasUnattributedClaudeHistory } == true,
        "unproven device token history was credited to a Claude subscription")
      expect(summaries.first { $0.provider == team }?.hasUnattributedClaudeHistory == false,
        "the Team card was denied the history of its own folders")
      expect(store.states[.anthropic]?.localUsage == deviceUsage && store.states[team]?.localUsage == nil,
        "device history was discarded or duplicated across Claude accounts")
      expect(store.insightHistoryName(for: .anthropic) == "Claude on this Mac",
        "Insights named device-wide history after the personal subscription")
      let personalEnvironment = store.helperEnvironment(for: .anthropic, base: ["CLAUDE_CONFIG_DIR": "/tmp/team"])
      expect(personalEnvironment["CLAUDE_CONFIG_DIR"] == nil, "the personal helper followed an inherited Team directory")
      let actions = DashboardActions(refreshAll: {}, connectProvider: { _ in },
        selectMenuBarProvider: { _ in }, openSettings: {}, openInsights: {}, dismiss: {},
        toggleProviderDetail: { _ in }, quit: {}, apiConsumptionReadings: { [] })
      let dashboard = UsageDashboardView(states: states, selectedMenuBarProvider: team,
        expandedProvider: .anthropic, isRefreshing: false, now: now, maximumHeight: 2000, actions: actions)
      expect(Self.text(in: dashboard).contains("0% left")
        && Self.text(in: dashboard).contains("84% left"), "the two Claude overview tiles share a reading")
      expect(!Self.text(in: dashboard).contains("Local tokens today"),
        "the personal detail card presented unsplittable device tokens as account usage")
      expect(dashboard.apply(states: states, selectedMenuBarProvider: team, expandedProvider: team,
        isRefreshing: false, refreshStartedAt: nil, now: now, maximumHeight: 2000, actions: actions),
        "switching the retained card to Team failed")
      expect(Self.text(in: dashboard).contains(team.displayName + " · Team"),
        "the Team detail card retained personal content")
      failures += await Self.checkClaudeFolderAttribution(
        store: store, defaults: defaults, home: home, team: team)
      try? store.removeAccount(team)
      expect(store.hasUnattributedClaudeHistory(for: .anthropic),
        "removing Team reassigned old device history to the personal account")
    } else { failures.append("added accounts: a second Claude account could not be created") }
    try? FileManager.default.removeItem(at: home)
    failures += await self.checkAddedAPIAccounts()
    return failures
  }

  /// Exercise the verification after browser sign-in with five isolated
  /// profiles. Only the login helper and the quota response are substituted.
  private static func checkClaudeTeamSeats(in directory: URL) async -> [String] {
    let suite = ScratchDefaults.makeSuiteName("TeamSeats")
    guard let defaults = UserDefaults(suiteName: suite) else { return ["team seats: preferences unavailable"] }
    defer { ScratchDefaults.remove(suite) }
    let home = directory.appendingPathComponent("team-seats")
    let cache = SnapshotCache(fileURL: home.appendingPathComponent("snapshots.json"))
    let setup = UsageStore(defaults: defaults, startAutomatically: false, cache: cache)
    setup.accountsHome = home
    var failures: [String] = []
    do {
      let accounts: [ProviderID] = [.anthropic] + (try (2...5).map { _ in try setup.addClaudeAccount() })
      let usage = Dictionary(uniqueKeysWithValues: accounts.enumerated().map { ($0.element, Double(($0.offset + 1) * 10)) })
      let store = UsageStore(defaults: defaults, startAutomatically: false, cache: cache,
        fetchOverride: { account, _ in
          UsageSnapshot(provider: account, windows: [
            UsageWindow(id: "five-hour", label: "5 hours", usedPercent: usage[account]!)
          ], source: "Team seat fixture", details: [UsageDetail("Organization", "Example Team · Member", isPersonal: true)])
        }, loginCommandOverride: { _ in ("/usr/bin/true", []) }, serviceStatusFetch: { _ in nil })
      store.accountsHome = home
      store.hidesPersonalInfo = false
      store.setEnabled(.anthropic, enabled: true, refreshImmediately: false)
      func signIn(_ index: Int, member: String?, organization: String = "shared-team") async throws {
        let account = accounts[index]
        let url = store.claudeConfigDirectory(for: account)?.accountProfileURL ?? home.appendingPathComponent(".claude.json")
        var fields = ["organizationUuid": organization]
        fields["accountUuid"] = member
        try JSONSerialization.data(withJSONObject: ["oauthAccount": fields]).write(to: url, options: .atomic)
        await withCheckedContinuation { done in store.connect(account) { done.resume() } }
      }
      func refresh(_ index: Int) async {
        await withCheckedContinuation { done in store.refresh(accounts[index]) { done.resume() } }
      }
      func hasOwnLimits(_ index: Int) -> Bool {
        let account = accounts[index]
        guard let state = store.states[account], state.error == nil, !state.requiresConnection,
          let snapshot = state.snapshot else { return false }
        return snapshot.provider == account && snapshot.windows.first?.usedPercent == usage[account]
      }
      try await signIn(0, member: "seat-1")
      try await signIn(1, member: "seat-2")
      try await signIn(2, member: "seat-2")
      let duplicate = store.states[accounts[2]]
      if duplicate?.requiresConnection != true || duplicate?.snapshot != nil
        || duplicate?.error?.contains(accounts[1].displayName) != true || !hasOwnLimits(1) {
        failures.append("team seats: reusing the second card's sign-in did not keep only its reading")
      }
      for index in 2..<accounts.count { try await signIn(index, member: "seat-\(index + 1)") }
      if !accounts.indices.allSatisfy(hasOwnLimits) {
        failures.append("team seats: the five distinct team members did not keep their individual limits")
      }
      let addedNames = accounts.dropFirst().map(\.displayName)
      if Set(addedNames).count != addedNames.count || !addedNames.contains(where: { $0.contains("Example Team") }) {
        failures.append("team seats: cards for different people were all named after the same organization")
      }
      // Older installations can already have two identical automatic names.
      for account in accounts[1...2] {
        defaults.set("Example Team", forKey: "\(account.rawValue).label")
        ProviderAccountLabels.set("Example Team", for: account)
      }
      await refresh(1)
      await refresh(2)
      if store.accountShownLabel(for: accounts[1]) != "Example Team"
        || store.accountShownLabel(for: accounts[2]) == "Example Team" {
        failures.append("team seats: refreshing the earlier card first took its existing team name away")
      }
      store.hidesPersonalInfo = true
      if accounts.contains(where: { $0.displayName != $0.neutralDisplayName }) {
        failures.append("team seats: hiding personal info left a team name visible")
      }
      store.hidesPersonalInfo = false
      let firstNumber = ProviderAccountLabels.neutralLabel(for: accounts[1])
      store.setAccountLabel("Example Team", for: accounts[3])
      await refresh(1)
      if store.accountShownLabel(for: accounts[1]) != firstNumber || store.accountShownLabel(for: accounts[3]) != "Example Team" {
        failures.append("team seats: an automatic team name displaced a user-chosen name")
      }
      store.setAccountLabel("Support", for: accounts[3])
      await refresh(3)
      if store.accountShownLabel(for: accounts[3]) != "Support" {
        failures.append("team seats: refreshing replaced a name chosen by the user")
      }
      await refresh(2)
      await refresh(1)
      if store.accountShownLabel(for: accounts[2]) != "Example Team" || store.accountShownLabel(for: accounts[1]) != firstNumber {
        failures.append("team seats: an earlier card took a unique team name already used by a later card")
      }
      // Reconnecting an older card must not take a seat already verified by a later one.
      try await signIn(1, member: "seat-3")
      await refresh(2)
      if store.states[accounts[1]]?.error?.contains(accounts[2].displayName) != true
        || store.states[accounts[1]]?.snapshot != nil || !hasOwnLimits(2) {
        failures.append("team seats: reconnecting an older card displaced the verified owner of the seat")
      }
      try await signIn(1, member: "seat-2")
      // Upgrade an existing organization-only card on a regular usage check.
      let legacy = accounts[4]
      defaults.removeObject(forKey: "\(legacy.rawValue).memberIdentifier")
      await refresh(4)
      let saved = ClaudeAccountAttribution.bindings(defaults: defaults)
      if Set(saved.compactMap { $0.verifiedIdentity?.member }).count != accounts.count {
        failures.append("team seats: the five verified members were not saved separately for relaunch")
      }
      try await signIn(1, member: nil)
      await refresh(2)
      let unknown = store.states[accounts[1]]
      if unknown?.requiresConnection != true || unknown?.snapshot != nil
        || unknown?.error?.contains("identify") != true || !hasOwnLimits(2) {
        failures.append("team seats: an unidentified team member displaced a verified seat or was called a duplicate")
      }
      try await signIn(1, member: "seat-2")
      try await signIn(0, member: "seat-2")
      if store.states[.anthropic]?.error?.contains(accounts[1].displayName) != true || !hasOwnLimits(1) {
        failures.append("team seats: the default CLI sign-in displaced the explicit card for the same seat")
      }
      try await signIn(0, member: "seat-2", organization: "personal")
      if !hasOwnLimits(0) { failures.append("team seats: one person using two organizations was blocked") }
      store.setEnabled(accounts[1], enabled: false)
      try await signIn(2, member: "seat-2")
      if !hasOwnLimits(2) { failures.append("team seats: a disabled card reserved a seat") }
      guard let active = store.claudeConfigDirectory(for: accounts[2]),
        let previous = store.states[accounts[2]]?.snapshot else {
        return failures + ["team seats: the active seat has no folder or limits"]
      }
      let extra = home.appendingPathComponent(".claude-extra")
      try FileManager.default.createDirectory(at: extra, withIntermediateDirectories: true)
      try FileManager.default.copyItem(at: active.accountProfileURL, to: extra.appendingPathComponent(".claude.json"))
      for folder in [active.url, extra] {
        let cacheURL = ClaudeStatuslineBridge.routedCacheURL(requested: home.appendingPathComponent("quota.json"),
          environment: ["CLAUDE_CONFIG_DIR": folder.path], accounts: store.claudeAccountBindings(), homeDirectory: home)
        if cacheURL?.lastPathComponent != ClaudeStatuslineBridge.cacheURL(provider: accounts[2]).lastPathComponent {
          failures.append("team seats: a disabled card received the active seat's live reading")
        }
      }
      let changing = UsageStore(defaults: defaults, startAutomatically: false, cache: cache,
        fetchOverride: { _, _ in
          try Data("{}".utf8).write(to: active.accountProfileURL, options: .atomic)
          return previous
        }, serviceStatusFetch: { _ in nil })
      changing.accountsHome = home
      await withCheckedContinuation { done in changing.refresh(accounts[2]) { done.resume() } }
      let interrupted = changing.states[accounts[2]]
      if interrupted?.error == nil || interrupted?.requiresConnection != false || interrupted?.snapshot != nil {
        failures.append("team seats: a profile changing during refresh accepted stale limits or requested a new sign-in")
      }
    } catch { failures.append("team seats: could not exercise the account sign-in workflow: \(error)") }
    return failures
  }

  /// Each Claude folder counts toward the account it is signed in as: the
  /// first card's home only once its verified organization matches, a T3 Code
  /// folder of the Team seat toward Team, another member's seat toward no one,
  /// and a link to a folder already counted not a second time. Leaves the
  /// first card's verified organization mismatched, so its history is again
  /// a device total.
  private static func checkClaudeFolderAttribution(
    store: UsageStore, defaults: UserDefaults, home: URL, team: ProviderID
  ) async -> [String] {
    var failures: [String] = []
    func expect(_ condition: Bool, _ message: String) {
      if !condition { failures.append("Claude folder attribution: \(message)") }
    }
    let manager = FileManager.default
    func profile(_ url: URL, organization: String, member: String) {
      let json = #"{"oauthAccount":{"organizationUuid":"\#(organization)","accountUuid":"\#(member)"}}"#
      try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try? Data(json.utf8).write(to: url)
    }
    func folder(_ name: String, organization: String, member: String) -> URL {
      let url = home.appendingPathComponent(name, isDirectory: true)
      try? manager.createDirectory(at: url.appendingPathComponent("projects"), withIntermediateDirectories: true)
      profile(url.appendingPathComponent(".claude.json"), organization: organization, member: member)
      return url
    }
    let defaultHome = home.appendingPathComponent(".claude", isDirectory: true)
    try? manager.createDirectory(at: defaultHome.appendingPathComponent("projects"), withIntermediateDirectories: true)
    profile(home.appendingPathComponent(".claude.json"), organization: "org-personal", member: "member-po")
    guard let teamFolder = store.claudeConfigDirectory(for: team) else {
      return ["Claude folder attribution: the Team account has no folder"]
    }
    profile(teamFolder.accountProfileURL, organization: "org-team", member: "member-po")
    let t3 = folder(".claude_team_t3", organization: "org-team", member: "member-po")
    let otherSeat = folder(".claude_colleague", organization: "org-team", member: "member-colleague")
    try? manager.createSymbolicLink(
      at: home.appendingPathComponent(".claude_team_link"), withDestinationURL: t3)
    defaults.set(
      StableIdentifier.notificationComponent("org-personal"), forKey: "anthropic.organizationIdentifier")
    defaults.set(
      StableIdentifier.notificationComponent("org-team"), forKey: "\(team.rawValue).organizationIdentifier")

    var plan = await store.syncClaudeHistorySources()
    func resolved(_ url: URL) -> String { url.resolvingSymlinksInPath().standardizedFileURL.path }
    func owners(of folder: URL) -> [ProviderID] {
      let projects = resolved(folder.appendingPathComponent("projects"))
      return plan.sources.filter { resolved($0.projects) == projects }.map(\.account)
    }
    expect(owners(of: defaultHome) == [.anthropic] && !plan.defaultHistoryUnattributed,
      "the verified personal home did not count toward the personal card")
    expect(owners(of: t3) == [team], "the Team seat's T3 Code folder did not count toward Team")
    expect(owners(of: teamFolder.url) == [team], "the Team card's own folder did not count toward Team")
    expect(owners(of: otherSeat).isEmpty, "another member's seat in the Team organization was counted")
    expect(plan.sources.count == Set(plan.sources.map { resolved($0.projects) }).count,
      "a linked folder was counted twice")
    expect(!store.hasUnattributedClaudeHistory(for: .anthropic)
      && store.insightHistoryName(for: .anthropic) != "Claude on this Mac",
      "proven personal history was still shown as a device total")
    // The Team card's folders reach Insights, not only the scanner.
    let wasEnabled = store.localHistoryEnabled
    store.localHistoryEnabled = true
    store.publishCachedHistory([team: CachedUsageHistory(provider: team, days: [
      CachedUsageDay(day: "2026-10-19", tokens: 12,
        costUSD: nil, fetchedAt: Date()),
    ])])
    expect(store.publishedDailyHistory[team]?.map(\.tokens) == [12],
      "the Team card's own history was dropped before Insights")
    store.localHistoryEnabled = wasEnabled

    defaults.set(
      StableIdentifier.notificationComponent("org-other"), forKey: "anthropic.organizationIdentifier")
    plan = await store.syncClaudeHistorySources()
    expect(plan.defaultHistoryUnattributed && owners(of: defaultHome) == [.anthropic]
      && store.hasUnattributedClaudeHistory(for: .anthropic),
      "a home signed in to another organization was credited to the personal card")
    expect(plan.sources.filter { $0.account == .anthropic }.count == 1,
      "the unproven home was dropped or counted twice")
    return failures
  }

  private static func checkClaudeFolderHistoryChange(in directory: URL) async -> [String] {
    let suite = ScratchDefaults.makeSuiteName("FolderHistory")
    guard let defaults = UserDefaults(suiteName: suite) else { return ["Claude folder history: preferences unavailable"] }
    defer { ScratchDefaults.remove(suite) }
    let home = directory.appendingPathComponent("folder-history")
    let roots = LocalUsageScanner.Roots(codex: home.appendingPathComponent(".codex/sessions"),
      claude: home.appendingPathComponent(".claude/projects"), grok: home.appendingPathComponent(".grok"))
    let daily = LocalUsageScanner(roots: roots, cacheURL: home.appendingPathComponent("daily.json"))
    let hourly = LocalHourlyUsageScanner(roots: roots, cacheURL: home.appendingPathComponent("hourly.json"))
    let now = Date()
    let store = UsageStore(defaults: defaults, startAutomatically: false, notificationsActive: false,
      cache: SnapshotCache(fileURL: home.appendingPathComponent("snapshots.json")),
      localUsageScanner: daily, hourlyUsageScanner: hourly,
      now: { now })
    store.accountsHome = home
    defaults.set(true, forKey: "history.localEnabled")
    do {
      try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
      let team = try store.addAccount(kind: .anthropic)
      guard let owned = store.claudeConfigDirectory(for: team) else { return ["Claude folder history: no managed folder"] }
      let extra = home.appendingPathComponent(".claude_team_t3")
      let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: now)!
      let older = InsightHistoryRange.dayKeys(count: 2, now: now)[0]
      let formatter = ISO8601DateFormatter()
      let profile = #"{"oauthAccount":{"organizationUuid":"org-team","accountUuid":"member-a"}}"#
      func seed(_ folder: URL, tokens: Int) throws {
        let projects = folder.appendingPathComponent("projects")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        let rows = [yesterday, now].map { date in
          #"{"type":"assistant","timestamp":"\#(formatter.string(from: date))","message":{"usage":{"input_tokens":\#(tokens)}}}"#
        }
        try Data((rows.joined(separator: "\n") + "\n").utf8).write(to: projects.appendingPathComponent("session.jsonl"))
        try Data(profile.utf8).write(to: folder.appendingPathComponent(".claude.json"))
      }
      try seed(owned.url, tokens: 5)
      try seed(extra, tokens: 70)
      defaults.set(StableIdentifier.notificationComponent("org-team"), forKey: "\(team.rawValue).organizationIdentifier")
      await store.syncClaudeHistorySources()
      let summaries = try await daily.scan(now: now, providers: [team])
      _ = try await hourly.scan(now: now, providers: [team])
      await store.loadPublishedDailyHistory(now: now)
      store.seedLocalUsageForSelfTest(summaries[team], provider: team)
      func olderTokens() -> Int64? { store.publishedDailyHistory[team]?.first { $0.day == older }?.tokens }
      guard olderTokens() == 75, store.publishedHourlyHistory[team]?.dailyUsage().tokens == 75,
        store.states[team]?.localUsage?.todayTokens == 75 else { return ["Claude folder history: fixture did not publish both folders"] }

      let changed = profile.replacingOccurrences(of: "member-a", with: "member-b")
      try Data(changed.utf8).write(to: extra.appendingPathComponent(".claude.json"))
      let parsed = await daily.scanMetrics.filesParsed
      await store.syncClaudeHistorySources()
      var failures: [String] = []
      if olderTokens() != 5 { failures.append("Claude folder history: yesterday did not show the remaining 5 tokens before a rescan") }
      if store.publishedHourlyHistory[team] != nil || store.states[team]?.localUsage != nil {
        failures.append("Claude folder history: the old 75-token hourly or local total remained visible")
      }
      if await daily.scanMetrics.filesParsed != parsed { failures.append("Claude folder history: regrouping reopened session files") }
      return failures
    } catch { return ["Claude folder history: fixture failed (\(type(of: error)))"] }
  }

  /// Two Claude API keys: each an account with its own key and reading, and
  /// the first account untouched by the second.
  private static func checkAddedAPIAccounts() async -> [String] {
    var failures: [String] = []
    func expect(_ value: Bool, _ message: String) {
      if !value { failures.append("added API accounts: \(message)") }
    }
    let suite = ScratchDefaults.makeSuiteName("AddedAPIAccountsSelfTest")
    guard let defaults = UserDefaults(suiteName: suite) else { return ["added API accounts: preferences unavailable"] }
    defer { ScratchDefaults.remove(suite) }
    var keys: [APIAccountID: String] = [:]
    let access = APIConsumptionKeyAccess(
      availability: { keys[$0] == nil ? .missing : .present },
      load: { account in
        guard let key = keys[account] else { throw UsageProviderError.credentialsNotFound("no key") }
        return key
      },
      save: { key, account in keys[account] = key },
      delete: { keys[$0] = nil })
    // The reading names the key it was made with, so a mix-up shows.
    let store = UsageStore(
      defaults: defaults, startAutomatically: false, apiKeys: access,
      apiConsumptionFetch: { provider, key in
        APIConsumptionSnapshot(provider: provider, windows: [], note: APIConsumptionNote(headline: key), source: key)
      })

    try? await store.saveAPIConsumptionKey("sk-ant-admin-first-0123456789", for: .anthropic)
    let second = store.addAPIAccount(.anthropic)
    expect(store.apiAccounts.filter { $0.provider == .anthropic } == [.anthropic, second],
      "the second Claude API account was not listed after the first")
    expect(second.displayName == "Anthropic · Account 2", "the second Claude API account was not numbered")
    try? await store.saveAPIConsumptionKey("sk-ant-admin-second-0123456789", for: second)
    expect(keys[.anthropic] == "sk-ant-admin-first-0123456789" && keys[second] == "sk-ant-admin-second-0123456789",
      "the second key replaced the first instead of being saved beside it")
    store.refreshAPIConsumption(.anthropic)
    store.refreshAPIConsumption(second)
    await settle { store.apiConsumption[.anthropic] != nil && store.apiConsumption[second] != nil }
    expect(store.apiConsumption[.anthropic]?.source == "sk-ant-admin-first-0123456789"
      && store.apiConsumption[second]?.source == "sk-ant-admin-second-0123456789",
      "a Claude API reading was made with the other account's key")

    store.setAPIAccountLabel("Nimbus", for: second)
    let reloaded = UsageStore(defaults: defaults, startAutomatically: false, apiKeys: access)
    expect(reloaded.apiAccounts.contains(second) && second.displayName == "Anthropic · Nimbus",
      "the second Claude API account or its name did not survive a relaunch")

    try? await store.removeAPIAccount(second)
    expect(keys[second] == nil && keys[.anthropic] != nil && !store.apiAccounts.contains(second),
      "removing the second Claude API account did not delete only its key")
    try? await store.removeAPIAccount(.anthropic)
    expect(keys[.anthropic] != nil && store.apiAccounts.contains(.anthropic),
      "the first Claude API account could be removed as an added one")
    return failures
  }

  private static func checkPhaseTable() -> [String] {
    var failures: [String] = []
    typealias Phase = ProviderSetupCoordinator.Phase
    let table: [(ProviderID, UsageProviderError, Phase)] = [
      (.openAI, .executableNotFound("Codex CLI"), .needsInstall),
      (.openAI, .credentialsNotFound("signed out"), .needsSignIn),
      (.cursor, .keychainConsentRequired(.cursor), .needsAccess),
      (.openAI, .keychainConsentRequired(.anthropic), .needsSignIn),
      (.openAI, .unauthorized("expired"), .needsSignIn),
      (.openAI, .accessDenied("denied"), .accessDenied),
      (.openAI, .updateRequired("old"), .needsUpdate),
      (.openAI, .rateLimited(retryAt: nil), .unavailable),
      (.openAI, .timedOut("usage"), .unavailable),
      (.openAI, .invalidResponse("bad"), .unavailable),
      (.openAI, .unavailable("offline"), .unavailable),
      (.openAI, .processFailed("crashed"), .unavailable),
      (.copilot, .unavailable(CopilotProvider.newerThanSupportedMessage), .unavailable),
      (.zai, .credentialsNotFound("rejected key"), .needsKey),
      (.zai, .unauthorized("rejected key"), .needsKey),
      (.zai, .unavailable("offline"), .unavailable),
    ]
    for (provider, error, expected) in table {
      var state = ProviderViewState(provider: provider)
      UsageStore.applyFailure(error, to: &state)
      let phase = ProviderSetupCoordinator.phase(after: state)
      if phase != expected {
        failures.append("phase table: \(provider.rawValue) \(error) opened \(phase), expected \(expected)")
      }
    }
    var couldNotStart = ProviderViewState(provider: .anthropic)
    couldNotStart.requiresConnection = true
    couldNotStart.signInCouldNotStart = true
    couldNotStart.error = "Could not start Claude Code sign-in"
    if ProviderSetupCoordinator.phase(after: couldNotStart) != .signInCouldNotStart {
      failures.append("phase table: a failed launch was shown as an unfinished sign-in")
    }
    // The dashboard and the window agree that a missing helper comes first.
    var both = ProviderViewState(provider: .grok)
    both.requiresInstallation = true
    both.requiresUpdate = true
    if ProviderSetupCoordinator.phase(after: both) != .needsInstall
      || AllowanceBuilder.setupAction(for: both, connectionToolAvailable: true) != .install
    {
      failures.append("phase table: the dashboard and Connect window disagree on install before update")
    }
    // A newer Copilot protocol is fixed by updating Reserve, not Copilot.
    var newer = ProviderViewState(provider: .copilot)
    UsageStore.applyFailure(
      UsageProviderError.unavailable(CopilotProvider.newerThanSupportedMessage), to: &newer)
    if AllowanceBuilder.setupAction(for: newer, connectionToolAvailable: true) == .update {
      failures.append("phase table: a Copilot protocol newer than Reserve asked for a Copilot update")
    }
    // A sign-in URL in an error never reaches the window.
    if ProviderSetupCoordinator.displayableError(
      "Open https://claude.ai/oauth/authorize?code=secret to continue", provider: .anthropic)?.contains("claude.ai") != false
    {
      failures.append("phase table: an error line could show a sign-in URL")
    }
    return failures
  }

  /// Registers one Carbon shortcut, then releases it. Press uses the open hook, not a keystroke.
  private static func checkDashboardHotKeyRegistration() -> [String] {
    var failures: [String] = []
    func expect(_ value: Bool, _ message: String) {
      if !value { failures.append(message) }
    }
    var opened = false
    let owner = DashboardHotKeyController { opened = true }
    let other = DashboardHotKeyController { }
    defer {
      owner.unregister()
      other.unregister()
    }
    let choice = DashboardHotKeyChoice.allCases.first { candidate in
      guard candidate != .off else { return false }
      owner.apply(candidate)
      return owner.registration == .registered
    }
    guard let choice else { return ["hotkey: no supported shortcut could be registered"] }
    let attempts = owner.registrationAttempts
    owner.apply(choice)
    expect(owner.registration == .registered && owner.registrationAttempts == attempts,
      "hotkey: repeating the same choice registered again")
    owner.simulatePressForTesting()
    expect(opened, "hotkey: handler did not open the dashboard path")
    other.apply(choice)
    expect(other.registration == .conflict,
      "hotkey: a second controller on the same shortcut did not report a conflict")
    other.unregister()
    expect(other.registration == .inactive, "hotkey: unregister did not become inactive")
    owner.apply(.off)
    expect(owner.registration == .inactive && owner.registrationAttempts == attempts,
      "hotkey: Off did not clear the shortcut without registering again")
    let probe = DashboardHotKeyController { }
    defer { probe.unregister() }
    probe.apply(choice)
    expect(probe.registration == .registered, "hotkey: bindings were still held after Off")
    probe.unregister()
    expect(probe.registration == .inactive, "hotkey: the last binding was not released")
    return failures
  }

  /// Isolated preferences only. Fixed 30 stays fixed; adaptive follows open age unless constrained.
  private static func checkAdaptiveRefresh(in directory: URL) -> [String] {
    var failures: [String] = []
    func expect(_ value: Bool, _ message: String) {
      if !value { failures.append(message) }
    }
    let suite = ScratchDefaults.makeSuiteName("AdaptiveRefreshSelfTest")
    guard let defaults = UserDefaults(suiteName: suite) else {
      return ["adaptive: isolated preferences unavailable"]
    }
    defer { ScratchDefaults.remove(suite) }
    let keys = PlanKeyStorage(hasKey: { _ in false }, save: { _, _ in }, delete: { _ in })
    func makeStore(_ name: String) -> UsageStore {
      UsageStore(
        defaults: defaults, startAutomatically: false, notificationsActive: false,
        cache: SnapshotCache(fileURL: directory.appendingPathComponent("adaptive-\(name).json")),
        fetchOverride: { _, _ in throw UsageProviderError.unavailable("unused") },
        openLoginURL: { _ in false },
        planKeys: keys)
    }
    let store = makeStore("fixed")
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    expect(store.refreshIntervalMinutes == 30, "adaptive: existing fixed 30 was not retained")
    store.refreshIntervalMinutes = UsageStore.adaptiveRefreshSentinel
    store.noteDashboardOpened(at: now)
    expect(store.refreshIntervalMinutes == 0
      && store.effectiveRefreshIntervalMinutes(now: now, constrained: false) == 2,
      "adaptive: opening the dashboard did not compute 2 minutes")
    expect(store.effectiveRefreshIntervalMinutes(now: now.addingTimeInterval(6 * 60), constrained: false) == 5,
      "adaptive: an open past five minutes did not compute 5")
    expect(store.effectiveRefreshIntervalMinutes(now: now.addingTimeInterval(2 * 60 * 60), constrained: false) == 15,
      "adaptive: an open past one hour did not compute 15")
    expect(store.effectiveRefreshIntervalMinutes(now: now.addingTimeInterval(4 * 60 * 60), constrained: false) == 30,
      "adaptive: a dormant dashboard did not compute 30")
    expect(store.effectiveRefreshIntervalMinutes(now: now, constrained: true) == 30,
      "adaptive: a constrained machine did not stay at 30")
    let reloaded = makeStore("reloaded")
    expect(reloaded.refreshIntervalMinutes == 0 && defaults.bool(forKey: "refresh.adaptive"),
      "adaptive: the adaptive preference did not persist")
    reloaded.refreshIntervalMinutes = 30
    reloaded.noteDashboardOpened(at: now)
    expect(reloaded.refreshIntervalMinutes == 30
      && !defaults.bool(forKey: "refresh.adaptive")
      && reloaded.effectiveRefreshIntervalMinutes(now: now, constrained: false) == 30
      && reloaded.effectiveRefreshIntervalMinutes(now: now, constrained: true) == 30,
      "adaptive: a fixed choice followed the dashboard or power state")
    return failures
  }

  private static func text(in view: NSView) -> [String] {
    LifecycleSelfTest.descendants(of: view).compactMap { ($0 as? NSTextField)?.stringValue }
  }

  private static func field(_ identifier: String, in panel: ProviderConnectionPanel?) -> NSTextField? {
    guard let root = panel?.contentView else { return nil }
    return LifecycleSelfTest.descendants(of: root).compactMap { $0 as? NSTextField }
      .first { $0.identifier?.rawValue == identifier }
  }

  private static func text(_ identifier: String, in panel: ProviderConnectionPanel?) -> String? {
    self.field(identifier, in: panel)?.stringValue
  }

  /// The label's text only when it is actually on screen.
  private static func visibleText(_ identifier: String, in panel: ProviderConnectionPanel?) -> String? {
    guard let field = self.field(identifier, in: panel), !field.isHiddenOrHasHiddenAncestor else { return nil }
    return field.stringValue
  }

  private static func button(_ identifier: String, in panel: ProviderConnectionPanel?) -> NSButton? {
    guard let root = panel?.contentView else { return nil }
    return LifecycleSelfTest.descendants(of: root).compactMap { $0 as? NSButton }
      .first { $0.identifier?.rawValue == identifier }
  }

  private static func buttonTitle(_ identifier: String, in panel: ProviderConnectionPanel?) -> String? {
    guard let button = self.button(identifier, in: panel), !button.isHidden else { return nil }
    return button.title
  }

  private static func buttonVisible(_ identifier: String, in panel: ProviderConnectionPanel?) -> Bool {
    self.button(identifier, in: panel).map { !$0.isHiddenOrHasHiddenAncestor } ?? false
  }

  private static func click(_ identifier: String, in panel: ProviderConnectionPanel?) {
    guard let root = panel?.contentView else { return }
    let button = LifecycleSelfTest.descendants(of: root).compactMap { $0 as? NSButton }
      .first { $0.identifier?.rawValue == identifier }
    button?.performClick(nil)
  }

  private static func settle(until condition: () -> Bool) async {
    for _ in 0..<150 {
      if condition() { return }
      try? await Task.sleep(for: .milliseconds(20))
    }
  }
}

/// Stands in for the real installer: "installing" makes a current Claude
/// Code appear, as the official installer does.
private actor InstallingFixture: HelperInstalling {
  let selection: ClaudeCodeSelectionFixture
  private(set) var installs = 0
  init(selection: ClaudeCodeSelectionFixture) { self.selection = selection }
  func install(_ provider: ProviderID) async throws {
    self.installs += 1
    await self.selection.set(.ready("/Users/test/.local/bin/claude"))
  }
  func update(_ provider: ProviderID) async throws {}
}

private actor ClaudeCodeSelectionFixture {
  private(set) var current: ClaudeCodeHelper.Selection = .missing
  func set(_ selection: ClaudeCodeHelper.Selection) { self.current = selection }
}

private actor ConnectionTestResponses {
  enum Mode {
    case success, missingHelper, permission, deniedPermission, offline, signedOut, slowSuccess
    /// No Claude sign-in is stored anywhere (a Mac that never had Claude Code).
    case noStoredSignIn
    case slowPermission, accessDenied
    /// The protected item can be read once allowed, but holds no usable sign-in.
    case unusableSavedSignIn
    /// The macOS prompt stays up for a while and is then denied.
    case slowDeniedPermission
  }
  private var mode: Mode = .success
  private(set) var calls = 0

  func set(_ mode: Mode) { self.mode = mode }

  func fetch(_ provider: ProviderID, allowAccess: Bool) async throws -> UsageSnapshot {
    self.calls += 1
    switch self.mode {
    case .missingHelper: throw UsageProviderError.executableNotFound("test helper")
    case .slowPermission:
      if !allowAccess {
        try? await Task.sleep(for: .milliseconds(200))
        throw UsageProviderError.keychainConsentRequired(provider)
      }
    case .permission:
      if !allowAccess { throw UsageProviderError.keychainConsentRequired(provider) }
    case .deniedPermission: throw UsageProviderError.keychainConsentRequired(provider)
    case .slowDeniedPermission:
      try? await Task.sleep(for: .milliseconds(300))
      throw UsageProviderError.keychainConsentRequired(provider)
    case .unusableSavedSignIn:
      if !allowAccess { throw UsageProviderError.keychainConsentRequired(provider) }
      throw UsageProviderError.credentialsNotFound("The Claude Keychain item does not contain a usable subscription sign-in.")
    case .offline: throw UsageProviderError.unavailable("offline fixture")
    case .accessDenied: throw UsageProviderError.accessDenied("denied fixture")
    case .signedOut: throw UsageProviderError.unauthorized("expired fixture")
    case .noStoredSignIn: throw AnthropicProvider.noStoredSignIn
    case .slowSuccess: try? await Task.sleep(for: .milliseconds(250))
    case .success: break
    }
    return UsageSnapshot(provider: provider, planName: "Pro", windows: [
      UsageWindow(id: "weekly", label: "Weekly", usedPercent: 20,
        windowMinutes: 10080, resetsAt: Date().addingTimeInterval(86400)),
    ], source: "isolated connection test")
  }
}
/// Answers every installer download with a server error, so installation
/// fails the way a real outage would without any network request.
private final class FailingInstallerProtocol: URLProtocol, @unchecked Sendable {
  static func session() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [FailingInstallerProtocol.self]
    return URLSession(configuration: configuration)
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = self.request.url,
      let response = HTTPURLResponse(url: url, statusCode: 503, httpVersion: "HTTP/1.1", headerFields: [:])
    else { return }
    self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    self.client?.urlProtocol(self, didLoad: Data())
    self.client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

/// Holds one in-flight synthetic scan until the test asks for a second refresh.
private actor HistoryScanGate {
  private var waiting: CheckedContinuation<Void, Never>?
  private(set) var started = false
  private(set) var entries = 0

  func enter() async {
    self.entries += 1
    self.started = true
    await withCheckedContinuation { continuation in
      self.waiting = continuation
    }
  }

  func release() {
    self.waiting?.resume()
    self.waiting = nil
  }
}

/// The first scan fails. Later scans succeed, so a quiet period would be visible.
private actor HistoryScanFailure {
  private var pending = true

  func consume() -> Bool {
    let failed = self.pending
    self.pending = false
    return failed
  }
}

/// Counts synthetic scans so a success, a failure, and a retry are distinguishable.
private actor HistoryScanSequence {
  private var value = 0
  func next() -> Int {
    self.value += 1
    return self.value
  }
  var count: Int { self.value }
}

/// Synchronous so the cache loader can count without becoming async.
private final class HistoryLoadCounter: @unchecked Sendable {
  private let lock = NSLock()
  private var value = 0
  func increment() {
    self.lock.lock()
    self.value += 1
    self.lock.unlock()
  }
  var count: Int {
    self.lock.lock()
    defer { self.lock.unlock() }
    return self.value
  }
}

private actor ConnectionSchedulingProbe {
  private let historyThenNone: Bool
  private var total = 0
  private var active = 0
  private var maximumActive = 0
  private var interactive = 0
  private var cancelled = 0
  private var providers: [ProviderID] = []

  init(historyThenNone: Bool) { self.historyThenNone = historyThenNone }

  func stats() -> (total: Int, maximumActive: Int, interactive: Int, cancelled: Int, providers: [ProviderID]) {
    (self.total, self.maximumActive, self.interactive, self.cancelled, self.providers)
  }

  func fetch(_ provider: ProviderID, allowAccess: Bool) async throws -> UsageSnapshot {
    self.total += 1
    let call = self.total
    self.active += 1
    self.maximumActive = max(self.maximumActive, self.active)
    if allowAccess { self.interactive += 1 }
    self.providers.append(provider)
    defer { self.active -= 1 }
    if !self.historyThenNone {
      do { try await Task.sleep(for: .milliseconds(300)) }
      catch { self.cancelled += 1; throw error }
    }
    let usage: LocalUsageSummary? = self.historyThenNone && call == 1
      ? LocalUsageSummary(provider: provider, periodDays: 30, inputTokens: 10,
          outputTokens: 5, apiEquivalentCostUSD: 0.01, origin: .providerAccount)
      : nil
    return UsageSnapshot(provider: provider, planName: "Synthetic plan", windows: [
      UsageWindow(id: "weekly", label: "Weekly", usedPercent: 20,
        windowMinutes: 10080, resetsAt: Date().addingTimeInterval(86400)),
    ], source: "isolated scheduling test", accountUsage: usage)
  }
}

#endif
