//
//  AppDelegate.swift
//  JustNow
//

import AppKit
import CoreGraphics
import SwiftUI
import Sparkle
import os.log

private let captureLogger = Logger(subsystem: "sg.tk.JustNow", category: "Capture")
private let inputActivityForwardingInterval: TimeInterval = 1.0

nonisolated enum RecentTimelineWindow: Double, CaseIterable, Identifiable {
    case oneMinute = 60
    case twoMinutes = 120
    case fiveMinutes = 300
    case tenMinutes = 600
    case fifteenMinutes = 900
    case thirtyMinutes = 1800

    static let defaultValue: Self = .fifteenMinutes

    var id: Double { rawValue }

    var label: String {
        switch self {
        case .oneMinute:
            return "1 min"
        case .twoMinutes:
            return "2 min"
        case .fiveMinutes:
            return "5 min"
        case .tenMinutes:
            return "10 min"
        case .fifteenMinutes:
            return "15 min"
        case .thirtyMinutes:
            return "30 min"
        }
    }

    static func resolved(from rawValue: Double) -> Self {
        Self(rawValue: rawValue) ?? .defaultValue
    }
}

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, CaptureCoordinatorDelegate {
    private static let didRequestNativeScreenRecordingKey = WatchPermissions.didRequestScreenRecordingKey

    private var isRunningUnderXCTest: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    private var statusItemController: StatusItemController!
    private var watchController: WatchController?
    private var watchStartTask: Task<Void, Never>?
    /// What the running Watch was started with, to notice a change in Settings.
    private var appliedWatchSettings: WatchSettings?
    private var watchRestartTask: Task<Void, Never>?
    /// Watch on its own: finishes a history clear an earlier launch left pending.
    private var pendingHistoryCleanupTask: Task<Void, Never>?
    /// Nil until a new install has picked a mode; nothing runs before that.
    private var launchMode: AppMode?
    private let modeChooser = ModeChooserWindowController()
    private var captureCoordinator: CaptureCoordinator!
    private var frameBuffer: FrameBuffer?
    private var overlayController: OverlayWindowController?
    private lazy var updaterController = SPUStandardUpdaterController(
        startingUpdater: false,
        updaterDelegate: nil,
        userDriverDelegate: nil
    )
    private lazy var hotKeyController = HotKeyController(
        overlayHandler: { [weak self] in
            self?.toggleOverlay()
        },
        capturePauseHandler: { [weak self] in
            self?.toggleCapturePause()
        }
    )
    private var appNapPreventer = AppNapPreventer()
    private let launchAtLoginManager = LaunchAtLoginManager()
    private lazy var settingsContext = SettingsContext(
        launchAtLoginManager: launchAtLoginManager,
        updater: updaterController.updater,
        onCheckForUpdates: { [weak self] in
            self?.checkForUpdates(nil)
        },
        onShortcutChanged: { [weak self] in
            self?.keyboardShortcutsDidChange()
        },
        onShortcutRecordingChanged: { [weak self] isRecording in
            self?.hotKeyController.setSuspended(isRecording)
        },
        onRelaunch: { [weak self] in
            self?.relaunchApp()
        }
    )
    private lazy var settingsWindowCoordinator = SettingsWindowCoordinator(
        makeContentView: { [weak self] in
            guard let self else {
                return NSView()
            }

            return NSHostingView(rootView: self.makeSettingsView())
        }
    )

    @AppStorage(AppStorageKey.captureInterval) private var captureInterval: Double = AppStorageDefault.captureInterval
    @AppStorage(AppStorageKey.rewindHistorySeconds) private var rewindHistorySeconds: Double = AppStorageDefault.rewindHistorySeconds
    @AppStorage(AppStorageKey.recentTimelineWindowSeconds)
    private var recentTimelineWindowSeconds: Double = AppStorageDefault.recentTimelineWindowSeconds
    @AppStorage(AppStorageKey.reduceCaptureOnBattery) private var reduceCaptureOnBattery: Bool = AppStorageDefault.reduceCaptureOnBattery
    @AppStorage(AppStorageKey.shortcutKeyCode) private var shortcutKeyCode: Int = AppStorageDefault.shortcutKeyCode
    @AppStorage(AppStorageKey.shortcutModifiers) private var shortcutModifiers: Int = AppStorageDefault.shortcutModifiers
    @AppStorage(AppStorageKey.capturePauseShortcutKeyCode) private var capturePauseShortcutKeyCode: Int = AppStorageDefault.capturePauseShortcutKeyCode
    @AppStorage(AppStorageKey.capturePauseShortcutModifiers) private var capturePauseShortcutModifiers: Int = AppStorageDefault.capturePauseShortcutModifiers
    @AppStorage(AppStorageKey.overlayDismissKeyCode) private var overlayDismissKeyCode: Int = AppStorageDefault.overlayDismissKeyCode
    @AppStorage(AppStorageKey.overlayDismissModifiers) private var overlayDismissModifiers: Int = AppStorageDefault.overlayDismissModifiers
    @AppStorage(AppStorageKey.timelineScrollDirection)
    private var timelineScrollDirection: String = AppStorageDefault.timelineScrollDirection
    @AppStorage(AppStorageKey.showMenuBarIcon) private var showMenuBarIcon: Bool = AppStorageDefault.showMenuBarIcon
    private var capturePolicyTimer: Timer?
    private var userDefaultsObserver: NSObjectProtocol?
    private var thermalObserver: NSObjectProtocol?
    private var inputEventMonitor: Any?
    private var lastAppliedRetentionPolicy: RetentionPolicy?
    private var overlayPresentationTask: Task<Void, Never>?
    private var setupCaptureTask: Task<Void, Never>?
    private var memoryPressureMonitor: MemoryPressureMonitor?
    private var isTerminationFlushInProgress = false
    private let relaunchCoordinator = AppRelaunchCoordinator()
    private var idleTransitionTimer: Timer?
    private var screenRecordingPermission = ScreenRecordingPermissionState()
    private var captureRecoveryNeedsAttention = false
    private var hasPresentedPersistentCaptureRecoveryAlert = false
    /// Activation changes while a permission alert is modal can request
    /// another one; never stack a second copy on top.
    private var isPresentingPermissionAlert = false
    private var hasStartedUpdater = false
    /// Set while capture is retrying after a ScreenCaptureKit permission
    /// denial (a mid-run revoke or a false denial), not for display loss.
    private var isRecoveringFromPermissionDenial = false
    private var lastCaptureStatus: CaptureStatus = .starting
    private let capturePolicyController = CapturePolicyController()
    private let captureStartController = CaptureStartController()
    private lazy var captureStopController = CaptureStopController(
        updateStatus: { [weak self] in self?.updateCaptureStatus($0) },
        stopCapture: { [weak self] reason in
            await self?.captureCoordinator.stopCapture(reason: reason)
        },
        endForegroundActivity: { [weak self] in
            self?.appNapPreventer.stopActivity()
        }
    )
    private lazy var captureEventController = CaptureEventController(
        context: { [weak self] in
            guard let self else {
                return CaptureEventContext(
                    hasCaptureManager: false,
                    isCapturing: false,
                    isSetupCaptureInProgress: false,
                    hasPendingStart: false,
                    isOverlayVisible: false
                )
            }

            return CaptureEventContext(
                hasCaptureManager: self.captureCoordinator != nil,
                isCapturing: self.captureCoordinator?.isCapturing == true,
                isSetupCaptureInProgress: self.setupCaptureTask != nil,
                hasPendingStart: self.captureStartController.hasPendingStart,
                isOverlayVisible: self.isOverlayVisible
            )
        },
        scheduleStart: { [weak self] in self?.scheduleCaptureStart($0) },
        cancelPendingStart: { [weak self] in self?.captureStartController.cancelPendingStart() },
        scheduleStop: { [weak self] request in
            guard let self else { return }
            // Capture this synchronously, immediately after the lifecycle
            // controller cancelled its old start. A newer resume advances the
            // generation while the queued stop awaits and must survive.
            let startGeneration = self.captureStartController.generationSnapshot()
            self.captureStopController.scheduleStop(request) { [weak self] in
                self?.captureStartController.completeDeferredStartIfNoNewerRequest(
                    since: startGeneration
                )
            }
        },
        updateStatus: { [weak self] in self?.updateCaptureStatus($0) },
        enableBlackFrameFilter: { [weak self] in self?.frameBuffer?.enableBlackFrameFilter(for: $0) },
        endForegroundActivity: { [weak self] in self?.appNapPreventer.stopActivity() },
        updatePauseMenu: { [weak self] isPaused in
            guard let self else { return }
            self.statusItemController?.setPaused(isPaused)
            // Pausing flips the glyph now rather than waiting for the async stop
            // to publish "Paused (User)". Resume is left to the start task: the
            // last status text is still "Paused (User)" at this point and would
            // resolve to the system glyph for one hop.
            if isPaused {
                self.refreshStatusItemCaptureState()
            }
        }
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !isRunningUnderXCTest else { return }

        migrateLegacyDefaultSettingsIfNeeded()
        DiagnosticsLog.shared.logSessionStart()
        if let mode = AppMode.stored() {
            start(mode)
        } else {
            DiagnosticsLog.shared.log("App", "First launch: asking which mode to run in")
            modeChooser.show(
                onChoice: { [weak self] in self?.start($0) },
                onCancel: { [weak self] in self?.terminateFromRunLoop() }
            )
        }
    }

    /// Runs the parts of JustNow the mode calls for. Watch on its own never
    /// starts capture or runs rewind's permission flow, and opens the history
    /// store only to finish a clear an earlier launch left pending.
    private func start(_ mode: AppMode) {
        launchMode = mode
        settingsContext.launchMode = mode
        settingsContext.watchEndpointStatus = { [weak self] in self?.watchController?.endpointStatus }
        DiagnosticsLog.shared.log("App", "Mode: \(mode.rawValue)")
        setupStatusItem(mode: mode)
        setupObservers()
        if mode.keepsHistory {
            registerHotKeys()
            setupCapture()
            setupTimers()
            setupInputMonitor()
            setupSleepWakeObservers()
        } else {
            publishWatchOnlyAgentStatus()
            let usesPrefixIndex = UserDefaults.standard.object(forKey: AppStorageKey.fasterSearchEnabled) as? Bool
                ?? AppStorageDefault.fasterSearchEnabled
            pendingHistoryCleanupTask = Task.detached(priority: .utility) {
                await PendingHistoryCleanup.run(
                    in: PrivateStorageProtection.defaultStorageDirectory,
                    usesPrefixIndex: usesPrefixIndex
                )
            }
        }
        if mode.watchesPrompts {
            let store = WatchSettingsStore.shared
            DiagnosticsLog.shared.log("Watch", "Settings are kept in \(store.isProtected ? "the Keychain" : "preferences")")
            store.onChange = { [weak self] in self?.restartWatchIfSettingsChanged() }
            startWatch(rewindIsRunning: mode.keepsHistory)
        }
    }

    /// Watch's settings as this launch runs them: the mode decides whether
    /// Watch is on, and a change to it waits for a relaunch.
    private func currentWatchSettings() -> WatchSettings {
        var settings = WatchSettings.load(protected: WatchSettingsStore.shared.protected)
        settings.isEnabled = true
        return settings
    }

    /// Settings apply as they change. Restarting forgets which prompts were
    /// already reported, so a prompt on screen at that moment alerts again.
    private func restartWatchIfSettingsChanged() {
        guard let launchMode, launchMode.watchesPrompts,
              let appliedWatchSettings, currentWatchSettings() != appliedWatchSettings else { return }
        watchRestartTask?.cancel()
        // Wait out typing in a text field, so each keystroke is not a restart.
        watchRestartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, !Task.isCancelled,
                  self.currentWatchSettings() != self.appliedWatchSettings else { return }
            DiagnosticsLog.shared.log("Watch", "Settings changed; restarting")
            self.watchStartTask?.cancel()
            self.watchController?.stop()
            self.watchController = nil
            self.startWatch(rewindIsRunning: launchMode.keepsHistory)
        }
    }

    private func startWatch(rewindIsRunning: Bool) {
        WatchSettingsStore.shared.protected.ensureNtfyTopics()
        let settings = currentWatchSettings()
        appliedWatchSettings = settings
        statusItemController.setWatchStatus(.current)
        watchStartTask = Task { @MainActor [weak self] in
            await WatchPermissions.requestIfNeeded(
                rewindIsRunning: rewindIsRunning,
                wantsScreenshots: settings.includesScreenshot
            )
            guard let self, !Task.isCancelled else { return }
            if !rewindIsRunning {
                // Rewind starts updates once capture works. Watch on its own
                // starts them here, after macOS's prompts, so Sparkle's first
                // question does not land on top of them.
                self.startUpdaterIfNeeded()
                // Watch's prompts may have changed the Screen Recording grant.
                self.publishWatchOnlyAgentStatus()
            }
            self.watchController = WatchController.startIfEnabled(
                settings: settings,
                onStatusChange: { [weak self] in self?.statusItemController?.setWatchStatus($0) }
            )
        }
    }

    /// Capture never runs in Watch on its own, so the local MCP server hears
    /// that recording is off from here instead of from `updateCaptureStatus`.
    private func publishWatchOnlyAgentStatus() {
        AgentStatusFile.publish(
            .stopped,
            hasScreenRecordingPermission: ScreenCaptureManager.hasScreenRecordingPermission(),
            in: PrivateStorageProtection.defaultStorageDirectory
        )
    }

    func applicationWillTerminate(_ notification: Notification) {
        pendingHistoryCleanupTask?.cancel()
        watchRestartTask?.cancel()
        watchStartTask?.cancel()
        watchController?.stop()
        memoryPressureMonitor?.cancelWithoutWaiting()
        appNapPreventer.stopActivity()
        capturePolicyTimer?.invalidate()
        idleTransitionTimer?.invalidate()
        if let observer = userDefaultsObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = thermalObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let monitor = inputEventMonitor {
            NSEvent.removeMonitor(monitor)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminationFlushInProgress else { return .terminateLater }

        // A session that ends without this line means the OS killed the app.
        DiagnosticsLog.shared.log("App", "Termination requested; flushing capture and caches")
        memoryPressureMonitor?.cancelWithoutWaiting()
        isTerminationFlushInProgress = true
        overlayPresentationTask?.cancel()
        setupCaptureTask?.cancel()
        captureStartController.cancelPendingStart()

        Task { @MainActor [weak self] in
            guard let self else {
                sender.reply(toApplicationShouldTerminate: true)
                return
            }

            defer {
                self.isTerminationFlushInProgress = false
                sender.reply(toApplicationShouldTerminate: true)
            }

            await self.memoryPressureMonitor?.cancel()
            await self.setupCaptureTask?.value
            await self.captureCoordinator?.stopCapture(reason: .termination)
            await self.frameBuffer?.flushCaches()
        }

        return .terminateLater
    }

    /// Alerts shown from main-actor Tasks run inside a main-queue callout.
    /// Terminating there parks AppKit's terminateLater loop, which cannot drain
    /// the main queue again, so the flush Task never replies and the app hangs.
    /// A run-loop timer calls terminate: outside that callout.
    private func terminateFromRunLoop() {
        NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0)
    }

    private func relaunchApp() {
        do {
            guard try relaunchCoordinator.prepareRelaunch() else { return }
            terminateFromRunLoop()
        } catch {
            DiagnosticsLog.shared.log(
                "App",
                "Could not prepare relaunch: \(DiagnosticsLogFormat.describe(error))"
            )

            let alert = NSAlert()
            alert.messageText = "Could Not Relaunch JustNow"
            alert.informativeText = "Quit and reopen JustNow to apply this change."
            alert.alertStyle = .critical
            alert.runModal()
        }
    }

    func applicationDidResignActive(_ notification: Notification) {
        screenRecordingPermission.noteApplicationDidResignActive()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        handlePendingPermissionPromptResolutionIfNeeded()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        // While the overlay is open JustNow has a Dock icon; clicking it should
        // return to the overlay rather than open Settings over it.
        guard !isOverlayVisible else { return true }
        guard launchMode != nil else {
            modeChooser.bringToFront()
            return false
        }
        // Reopening JustNow is an explicit return from System Settings.
        ScreenRecordingSettingsGuide.shared.close(.reopen)
        // During Screen Recording setup, reopening JustNow means returning from
        // System Settings. Answer with the permission alert, which offers
        // Relaunch JustNow, rather than opening Settings (and Sparkle) behind it.
        if isPresentingPermissionAlert || screenRecordingPermission.isAwaitingPromptResolution {
            return false
        }
        if screenRecordingPermission.mayHaveGrantedThisLaunch,
           !ScreenCaptureManager.hasScreenRecordingPermission() {
            if showPermissionAlert(force: true) {
                showSettings()
            }
            return false
        }
        showSettings()
        return false
    }

    // MARK: - Setup

    private func migrateLegacyDefaultSettingsIfNeeded() {
        let defaults = UserDefaults.standard
        let persistentDomain = Bundle.main.bundleIdentifier.flatMap {
            defaults.persistentDomain(forName: $0)
        }
        let storageDirectoryExists = FileManager.default.fileExists(
            atPath: PrivateStorageProtection.defaultStorageDirectory.path(percentEncoded: false)
        )

        AppSettingsMigration.migrateIfNeeded(
            defaults: defaults,
            existingInstall: AppSettingsMigration.isExistingInstall(
                persistentDomain: persistentDomain,
                storageDirectoryExists: storageDirectoryExists
            )
        )
    }

    private func setupStatusItem(mode: AppMode) {
        statusItemController = StatusItemController(
            actions: StatusItemControllerActions(
                showTimeline: { [weak self] in self?.showOverlay() },
                toggleCapturePause: { [weak self] in self?.toggleCapturePause() },
                showSettings: { [weak self] in self?.showSettings() },
                checkForUpdates: { [weak self] in self?.checkForUpdates(nil) },
                quitApp: { [weak self] in self?.quitApp() },
                showScreenRecordingHelp: { [weak self] in self?.showScreenRecordingHelp() },
                relaunch: { [weak self] in self?.relaunchApp() },
                showAccessibilitySettings: { WatchPermissions.openAccessibilitySettings() },
                menuWillOpen: { [weak self] in self?.handleStatusMenuWillOpen() }
            ),
            mode: mode
        )
        statusItemController.setVisible(showMenuBarIcon)
    }

    private func keyboardShortcutsDidChange() {
        registerHotKeys()
        overlayController?.updateDismissShortcut(
            keyCode: overlayDismissKeyCode,
            modifiers: overlayDismissModifiers
        )
    }

    private func registerHotKeys() {
        hotKeyController.register(configuration: currentHotKeyConfiguration())
    }

    func makeSettingsView() -> SettingsView {
        SettingsView(context: settingsContext)
    }

    private func setupCapture() {
        captureCoordinator = CaptureCoordinator()

        setupCaptureTask?.cancel()
        setupCaptureTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runSetupCapture()
        }
    }

    private func runSetupCapture() async {
        defer { setupCaptureTask = nil }

        do {
            try await initializeFrameBufferForStartup()
        } catch {
            handleFrameBufferInitializationFailure(error)
            return
        }

        guard !Task.isCancelled else { return }

        configureCaptureStartupCoordinator()

        guard captureEventController.canStartCapture() else {
            replaceStartStatusWithBlockedStatus()
            return
        }

        await captureStartController.runLaunchStart { [self] in
            await startCaptureForLaunchState()
        }
    }

    private func initializeFrameBufferForStartup() async throws {
        let retentionPolicy = currentRetentionPolicy()
        let buffer = try await FrameBuffer(
            retentionPolicy: retentionPolicy,
            diagnosticsLog: DiagnosticsLog.shared,
            // Storage source is fixed for this launch. Settings changes are
            // surfaced as pending until the next app launch.
            historyStorageMode: HistoryStorageMode.launchDefault()
        )
        guard !Task.isCancelled else { return }

        frameBuffer = buffer
        lastAppliedRetentionPolicy = retentionPolicy
        settingsContext.frameBuffer = buffer
        startMemoryPressureMonitoringIfNeeded()
        logLoadedFrameCount(buffer.frameCount)
    }

    private func startMemoryPressureMonitoringIfNeeded() {
        guard memoryPressureMonitor == nil else { return }
        let monitor = MemoryPressureMonitor { [weak self] level in
            await self?.handleMemoryPressure(level)
        }
        memoryPressureMonitor = monitor
        monitor.start()
    }

    private func handleMemoryPressure(_ level: FrameMemoryPressureLevel) async {
        guard let frameBuffer else { return }

        switch level {
        case .warning:
            let result = await frameBuffer.respondToMemoryPressure(.warning)
            captureLogger.info(
                "Memory warning trim: \(result.bytesBefore, privacy: .public) -> \(result.bytesAfter, privacy: .public) bytes; target=\(result.targetBytes, privacy: .public), residual=\(result.residualBytes, privacy: .public)"
            )

        case .critical:
            let presentationTask = overlayPresentationTask
            presentationTask?.cancel()
            _ = await overlayController?.dismissForMemoryPressure()
            await presentationTask?.value

            // A cancelled presentation which was already inside snapshot
            // acquisition finishes its lease release before this task returns.
            _ = await overlayController?.dismissForMemoryPressure()
            let result = await frameBuffer.respondToMemoryPressure(.critical)
            overlayController?.completeMemoryPressureDismissal()
            captureLogger.info(
                "Critical memory purge: \(result.bytesBefore, privacy: .public) -> \(result.bytesAfter, privacy: .public) bytes; residual leased=\(result.residualBytes, privacy: .public)"
            )
        }
    }

    private func handleFrameBufferInitializationFailure(_ error: Error) {
        guard !(error is CancellationError), !Task.isCancelled else { return }
        captureLogger.error("Failed to initialize frame buffer: \(error.localizedDescription, privacy: .public)")
        if error is FrameDatabaseError {
            DiagnosticsLog.shared.log("Storage", "Startup failed: \(DiagnosticsLogFormat.describe(error))")
        }
        // Show error but don't quit
        showErrorAlert(error)
    }

    private func logLoadedFrameCount(_ loadedCount: Int) {
        guard loadedCount > 0 else { return }
        captureLogger.info("Loaded \(loadedCount, privacy: .public) frames from disk")
    }

    private func configureCaptureStartupCoordinator() {
        captureCoordinator.delegate = self
        applyCapturePolicy(currentCapturePolicy())
    }

    private func applyCapturePolicy(_ policy: CapturePolicy) {
        captureCoordinator.updateCaptureInterval(policy.interval)
        captureCoordinator.updateCaptureScale(policy.scale)
        frameBuffer?.updateSaveOptions(
            policy.saveOptions,
            duplicatePolicy: policy.duplicatePolicy
        )
        frameBuffer?.updateOCRIndexingPolicy(policy.ocrIndexingPolicy)
    }

    private func startCaptureForLaunchState() async {
        if captureCoordinator.isCaptureCircuitCoolingDown {
            DiagnosticsLog.shared.log(
                "Capture",
                "Launch capture deferred: restored ScreenCaptureKit circuit cooldown; \(CaptureSystemState.summary())"
            )
            await startCaptureForGrantedLaunchPermission()
            return
        }

        // A false ScreenCaptureKit denial can make preflight lie for a few
        // seconds. Wait it out before treating launch as a real revoke.
        let hasPermission = await CapturePermissionPreflight.waitForGrant(
            hasPermission: { ScreenCaptureManager.hasScreenRecordingPermission() },
            sleep: { duration in
                try? await Task.sleep(for: duration)
            }
        )
        guard !Task.isCancelled else { return }
        guard captureEventController.canStartCapture() else {
            replaceStartStatusWithBlockedStatus()
            return
        }
        // Ask macOS once, on the first launch without permission, so JustNow is
        // already in the Screen Recording list and the user only turns it on.
        // macOS stays silent after a Deny, so later launches use JustNow's alert.
        var didAskMacOS = false
        switch screenRecordingPermission.resolveLaunchState(
            hasPermission: hasPermission,
            requestPermission: {
                let defaults = UserDefaults.standard
                guard !defaults.bool(forKey: Self.didRequestNativeScreenRecordingKey) else { return false }
                defaults.set(true, forKey: Self.didRequestNativeScreenRecordingKey)
                didAskMacOS = true
                DiagnosticsLog.shared.log("Permission", "Requesting Screen Recording through the native prompt")
                return CGRequestScreenCaptureAccess()
            }
        ) {
        case .granted:
            // Launching into a locked screen (e.g. a remote reinstall) would fail
            // with noDisplay and raise a spurious error alert; wait for unlock.
            guard !CaptureSystemState.isScreenLocked() else {
                DiagnosticsLog.shared.log("Capture", "Launch capture deferred: screen is locked; resuming on unlock")
                updateCaptureStatus(.screenLocked)
                return
            }
            await startCaptureForGrantedLaunchPermission()
        case .requestedThisLaunch where didAskMacOS:
            // macOS shows nothing when it already holds a Deny, so fall back to
            // JustNow's alert unless its prompt actually appears.
            guard await NativePermissionPrompt.appeared() else {
                guard !Task.isCancelled else { return }
                DiagnosticsLog.shared.log("Permission", "Native Screen Recording prompt did not appear")
                presentPermissionAlert(status: .awaitingPermission)
                return
            }
            guard !Task.isCancelled else { return }
            // Leave macOS's prompt alone; returning to JustNow without a grant
            // resolves to JustNow's alert, and the menu offers Relaunch JustNow.
            screenRecordingPermission.noteShowedNativePrompt()
            updateCaptureStatus(.awaitingPermission)
            updatePermissionHelpMenuItem()
        case .requestedThisLaunch:
            // Intro alert first — clicking "Open System Settings" shows the
            // guide, so users who dismiss the alert aren't surprised by a floating
            // panel appearing next to System Settings out of nowhere.
            presentPermissionAlert(status: .awaitingPermission)
        case .deniedPreviously:
            presentPermissionAlert(status: .noPermission)
        }
    }

    private func startCaptureForGrantedLaunchPermission(allowPermissionRetry: Bool = true) async {
        guard !Task.isCancelled else { return }
        guard captureEventController.canStartCapture() else {
            replaceStartStatusWithBlockedStatus()
            return
        }
        do {
            try await captureCoordinator.startCapture()
            guard !Task.isCancelled else { return }
            guard captureEventController.canStartCapture() else {
                await captureCoordinator.stopCapture(
                    reason: captureEventController.blockedSessionEndReason()
                )
                replaceStartStatusWithBlockedStatus()
                return
            }
            handleSuccessfulCaptureStart()
        } catch is CancellationError {
            return
        } catch CaptureError.permissionDenied {
            let isStillDenied = await isScreenRecordingStillDeniedAfterSettle()
            guard !Task.isCancelled else { return }
            if isStillDenied {
                presentPermissionAlert(status: .noPermission)
            } else if allowPermissionRetry {
                DiagnosticsLog.shared.log(
                    "Capture",
                    "Launch capture preflight recovered after a transient denial; retrying once; \(CaptureSystemState.summary())"
                )
                await startCaptureForGrantedLaunchPermission(allowPermissionRetry: false)
            } else {
                captureStartController.beginDeferredStart()
                updateCaptureStatus(permissionRecoveryStatus())
            }
        } catch CaptureError.noDisplay {
            captureStartController.beginDeferredStart()
            DiagnosticsLog.shared.log(
                "Capture",
                "Launch capture found no usable display; deferred recovery remains scheduled"
            )
            updateCaptureStatus(.recovering)
        } catch is CaptureRequestBrokerError {
            // The shared ScreenCaptureKit circuit is cooling down after a
            // false permission denial; the coordinator retries when it ends.
            DiagnosticsLog.shared.log(
                "Capture",
                "Launch capture start deferred while the shared ScreenCaptureKit circuit cools down; \(CaptureSystemState.summary())"
            )
            captureStartController.beginDeferredStart()
            updateCaptureStatus(
                permissionRecoveryStatus()
            )
        } catch {
            DiagnosticsLog.shared.log(
                "Capture",
                "Launch capture start failed: \(DiagnosticsLogFormat.describe(error)); \(CaptureSystemState.summary())"
            )
            updateCaptureStatus(.error)
            showErrorAlert(error)
        }
    }

    private func setupTimers() {
        scheduleIdleTransitionCheck()

        // Re-evaluate capture policy periodically (battery, low power, thermal)
        capturePolicyTimer = Timer.scheduledTimer(withTimeInterval: 60.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [self] in
                self.updateCapturePolicy()
                self.scheduleIdleTransitionCheck()
            }
        }
        capturePolicyTimer?.tolerance = 10.0
    }

    private func setupObservers() {
        userDefaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [self] in
                self.updateCapturePolicy()
                await self.updateRetentionPolicyIfNeeded()
                self.statusItemController?.setVisible(self.showMenuBarIcon)
                self.restartWatchIfSettingsChanged()
            }
        }

        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [self] in
                self.updateCapturePolicy()
            }
        }
    }

    private func setupInputMonitor() {
        var lastMouseMoveForwardedAt = -Double.greatestFiniteMagnitude
        var lastScrollForwardedAt = -Double.greatestFiniteMagnitude

        // Mouse and scroll events let the adaptive capture policy exit idle
        // immediately. Keyboard input is deliberately not monitored: keyboard-
        // only activity is picked up from the system idle duration by the idle
        // check timer instead. Gate mouse movement and scrolling before hopping
        // to the main actor to avoid 60-120Hz Tasks.
        inputEventMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .mouseMoved]
        ) { [weak self] event in
            if event.type == .mouseMoved {
                guard event.timestamp - lastMouseMoveForwardedAt >= inputActivityForwardingInterval else {
                    return
                }
                lastMouseMoveForwardedAt = event.timestamp
            } else if event.type == .scrollWheel {
                guard event.timestamp - lastScrollForwardedAt >= inputActivityForwardingInterval else {
                    return
                }
                lastScrollForwardedAt = event.timestamp
            }

            guard let self else { return }
            Task { @MainActor [self] in
                self.handleUserActivity()
            }
        }
    }

    private func setupSleepWakeObservers() {
        let workspace = NSWorkspace.shared.notificationCenter

        // System sleep/wake
        workspace.addObserver(
            self,
            selector: #selector(handleWake),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )

        workspace.addObserver(
            self,
            selector: #selector(handleSleep),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )

        // Screen sleep/wake (display off while computer still running)
        workspace.addObserver(
            self,
            selector: #selector(handleScreenSleep),
            name: NSWorkspace.screensDidSleepNotification,
            object: nil
        )

        workspace.addObserver(
            self,
            selector: #selector(handleScreenWake),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )

        // Session active/inactive (screen lock, fast user switching)
        workspace.addObserver(
            self,
            selector: #selector(handleSessionResignActive),
            name: NSWorkspace.sessionDidResignActiveNotification,
            object: nil
        )

        workspace.addObserver(
            self,
            selector: #selector(handleSessionBecomeActive),
            name: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil
        )

        // Screen lock/unlock: SCScreenshotManager fails with a spurious "user
        // declined TCCs" error while the screen is locked, and none of the
        // notifications above fire for a plain lock — so capture must pause
        // here or the failure counter hard-stops it within seconds.
        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(
            self,
            selector: #selector(handleScreenLocked),
            name: Notification.Name("com.apple.screenIsLocked"),
            object: nil
        )
        distributed.addObserver(
            self,
            selector: #selector(handleScreenUnlocked),
            name: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil
        )
    }

    @objc private func handleSleep() {
        DiagnosticsLog.shared.log("Power", "System will sleep")
        captureEventController.handleSleep()
    }

    @objc private func handleWake() {
        DiagnosticsLog.shared.log("Power", "System woke; \(CaptureSystemState.summary())")
        captureEventController.handleWake()
    }

    @objc private func handleScreenSleep() {
        DiagnosticsLog.shared.log("Power", "Screens slept")
        captureEventController.handleScreenSleep()
    }

    @objc private func handleScreenWake() {
        DiagnosticsLog.shared.log("Power", "Screens woke; \(CaptureSystemState.summary())")
        captureEventController.handleScreenWake()
    }

    @objc private func handleSessionResignActive() {
        DiagnosticsLog.shared.log("Power", "Login session resigned active")
        captureEventController.handleSessionResignActive()
    }

    @objc private func handleSessionBecomeActive() {
        DiagnosticsLog.shared.log("Power", "Login session became active; \(CaptureSystemState.summary())")
        captureEventController.handleSessionBecomeActive()
    }

    @objc private func handleScreenLocked() {
        DiagnosticsLog.shared.log("Power", "Screen locked")
        captureEventController.handleScreenLock()
    }

    @objc private func handleScreenUnlocked() {
        DiagnosticsLog.shared.log("Power", "Screen unlocked; \(CaptureSystemState.summary())")
        captureEventController.handleScreenUnlock()
    }

    private func startCaptureIfAllowed(
        successMessage: String,
        failurePrefix: String,
        failureStatus: CaptureStatus
    ) async -> CaptureStartResult {
        guard !Task.isCancelled else { return .failed }
        if abortIfCaptureStartBlocked(failurePrefix: failurePrefix) {
            return .failed
        }

        do {
            // A resume requested during launch setup is real intent, but it
            // must not overtake frame-buffer/coordinator configuration or
            // start a second reconciliation against partially installed state.
            let startupTask = setupCaptureTask
            await startupTask?.value
            guard !Task.isCancelled else { return .failed }
            if abortIfCaptureStartBlocked(failurePrefix: failurePrefix) {
                return .failed
            }
            // Stop and start requests are scheduled by separate lifecycle
            // tasks. A later resume must wait for any already-queued stop so
            // the newest user/system intent wins deterministically.
            await captureStopController.waitForPendingStop()
            guard !Task.isCancelled else { return .failed }
            if abortIfCaptureStartBlocked(failurePrefix: failurePrefix) {
                return .failed
            }
            try await captureCoordinator.startCapture()
            guard !Task.isCancelled else { return .failed }
            if abortIfCaptureStartBlocked(failurePrefix: failurePrefix) {
                let reason = captureEventController.canStartCapture()
                    ? CaptureSessionEndReason.screenLock
                    : captureEventController.blockedSessionEndReason()
                await captureCoordinator.stopCapture(reason: reason)
                return .failed
            }
            handleSuccessfulCaptureStart(successMessage: successMessage)
            return .started
        } catch is CancellationError {
            DiagnosticsLog.shared.log(
                "Capture",
                "\(failurePrefix): cancelled; \(CaptureSystemState.summary())"
            )
            return .failed
        } catch CaptureError.permissionDenied {
            if await isScreenRecordingStillDeniedAfterSettle() {
                presentPermissionAlert(status: .noPermission)
            } else {
                DiagnosticsLog.shared.log(
                    "Capture",
                    "Screen recording preflight recovered after a transient denial; \(CaptureSystemState.summary())"
                )
            }
            return .failed
        } catch CaptureError.noDisplay {
            DiagnosticsLog.shared.log(
                "Capture",
                "\(failurePrefix): no usable display; deferred recovery remains scheduled"
            )
            updateCaptureStatus(.recovering)
            return .deferred
        } catch is CaptureRequestBrokerError {
            // Deferred, not failed: the coordinator reconciles again once the
            // shared circuit's cooldown expires, so don't burn retry budget or
            // report a hard stop.
            DiagnosticsLog.shared.log(
                "Capture",
                "\(failurePrefix): deferred while the shared ScreenCaptureKit circuit cools down"
            )
            updateCaptureStatus(
                permissionRecoveryStatus()
            )
            if captureRecoveryNeedsAttention {
                schedulePersistentCaptureRecoveryAlert()
            }
            return .deferred
        } catch {
            let detail = DiagnosticsLogFormat.describe(error)
            captureLogger.error("\(failurePrefix, privacy: .public): \(detail, privacy: .public)")
            DiagnosticsLog.shared.log("Capture", "\(failurePrefix): \(detail); \(CaptureSystemState.summary())")
            updateCaptureStatus(failureStatus)
            return .failed
        }
    }

    private func abortIfCaptureStartBlocked(failurePrefix: String) -> Bool {
        guard captureEventController.canStartCapture() else {
            replaceStartStatusWithBlockedStatus()
            return true
        }
        if CaptureSystemState.isScreenLocked() {
            DiagnosticsLog.shared.log(
                "Capture",
                "\(failurePrefix): screen is locked; waiting for unlock"
            )
            updateCaptureStatus(.screenLocked)
            captureEventController.retryResumeUntilUnlocked()
            return true
        }
        return false
    }

    private func replaceStartStatusWithBlockedStatus() {
        if let blockedStatus = captureEventController.blockedStatus() {
            updateCaptureStatus(blockedStatus)
        }
    }

    private func handleSuccessfulCaptureStart(successMessage: String? = nil) {
        isRecoveringFromPermissionDenial = false
        updateCaptureStatus(.active)
        startUpdaterIfNeeded()
        capturePolicyController.resetAppliedPolicy()
        updateCapturePolicy()
        scheduleIdleTransitionCheck()
        if let successMessage {
            captureLogger.info("\(successMessage, privacy: .public)")
        }
    }

    private func scheduleCaptureStart(_ request: CaptureStartRequest) {
        captureStartController.scheduleStart(
            request: request,
            canStartCapture: { [weak self] in
                guard let self else { return false }
                return self.captureEventController.canStartCapture()
            },
            blockedStatus: { [weak self] includeOverlay in
                guard let self else { return nil }
                return self.captureEventController.blockedStatus(includeOverlay: includeOverlay)
            },
            updateStatus: { [weak self] status in
                self?.updateCaptureStatus(status)
            },
            startCapture: { [weak self] attempt in
                guard let self else { return .failed }
                return await self.startCaptureIfAllowed(
                    successMessage: attempt.successMessage,
                    failurePrefix: attempt.failurePrefix,
                    failureStatus: attempt.failureStatus
                )
            }
        )
    }

    // MARK: - Capture Delegate

    func captureCoordinator(
        _ coordinator: CaptureCoordinator,
        didCaptureFrame image: CGImage,
        at timestamp: Date,
        from display: DisplayInfo
    ) {
        frameBuffer?.addFrame(image, timestamp: timestamp, display: display)
    }

    func captureCoordinatorDidBeginCaptureSession(_ coordinator: CaptureCoordinator) async throws {
        guard let frameBuffer else {
            throw CaptureCoordinatorSessionError.missingFrameBuffer
        }
        _ = try await frameBuffer.beginCaptureSession()
    }

    func captureCoordinator(
        _ coordinator: CaptureCoordinator,
        didEndCaptureSession reason: CaptureSessionEndReason
    ) async throws {
        try await frameBuffer?.endCaptureSession(reason: reason)
    }

    func captureCoordinatorDidStopUnexpectedly(_ coordinator: CaptureCoordinator) {
        captureEventController.handleUnexpectedStop()
    }

    func captureCoordinator(
        _ coordinator: CaptureCoordinator,
        didChangeRecoveryState state: CaptureRequestBrokerRecoveryState
    ) {
        switch state {
        case .normal:
            captureRecoveryNeedsAttention = false
            updatePermissionHelpMenuItem()
            if coordinator.isCapturing, captureEventController.blockedStatus() == nil {
                // The broker publishes .normal when its half-open discovery
                // probe succeeds, before a display manager necessarily starts.
                // Keep deferred lifecycle ownership until capture is truly live.
                captureStartController.completeDeferredStart()
                handleSuccessfulCaptureStart()
            }
        case .coolingDown:
            if captureEventController.blockedStatus() == nil {
                captureStartController.beginDeferredStart()
                updateCaptureStatus(
                    permissionRecoveryStatus()
                )
            }
        case .needsAttention:
            captureRecoveryNeedsAttention = true
            updatePermissionHelpMenuItem()
            if captureEventController.blockedStatus() == nil {
                captureStartController.beginDeferredStart()
                updateCaptureStatus(.captureHelpNeeded)
                schedulePersistentCaptureRecoveryAlert()
            }
        }
    }

    @objc private func toggleCapturePause() {
        captureEventController.toggleCapturePause()
    }

    // MARK: - Actions

    @objc private func toggleOverlay() {
        if let overlayPresentationTask {
            overlayPresentationTask.cancel()
            self.overlayPresentationTask = nil
        } else if let controller = overlayController, controller.isVisible {
            controller.hideOverlay()
        } else {
            showOverlay()
        }
    }

    @objc private func showOverlay() {
        guard let frameBuffer = frameBuffer else { return }
        guard overlayPresentationTask == nil else { return }
        // Opening the timeline is an explicit return to JustNow.
        ScreenRecordingSettingsGuide.shared.close(.timeline)

        overlayPresentationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.overlayPresentationTask = nil }

            // Pick the display the user is looking at — the overlay opens there
            // and its timeline is seeded with that display's frames.
            let targetDisplay = self.resolveOverlayTargetDisplay()

            // Capture a fresh frame for the targeted display so the overlay opens with the latest state.
            if let target = targetDisplay,
               let snapshot = await self.captureCoordinator.captureNow(displayID: target.id) {
                guard !Task.isCancelled else { return }
                await frameBuffer.addFrameSync(snapshot.image, timestamp: Date(), display: snapshot.display)
            }

            guard !Task.isCancelled else { return }

            if self.overlayController == nil {
                self.overlayController = OverlayWindowController(
                    frameBuffer: frameBuffer,
                    dismissShortcutKeyCode: self.overlayDismissKeyCode,
                    dismissShortcutModifiers: self.overlayDismissModifiers,
                    onVisibilityChanged: { [weak self] isVisible in
                        guard let self else { return }
                        self.captureEventController.handleOverlayVisibilityChanged(isVisible: isVisible)
                    },
                    onOpenSettings: { [weak self] in self?.showSettings() }
                )
            } else {
                self.overlayController?.updateDismissShortcut(
                    keyCode: self.overlayDismissKeyCode,
                    modifiers: self.overlayDismissModifiers
                )
            }
            let recentTimelineWindow = RecentTimelineWindow.resolved(from: self.recentTimelineWindowSeconds)
            let rewindHistoryOption = RewindHistoryOption.resolved(from: self.rewindHistorySeconds)
            let availableDisplays = self.mergedDisplays(frameBuffer: frameBuffer)
            await self.overlayController?.showOverlay(
                recentTimelineWindow: recentTimelineWindow.rawValue,
                rewindHistoryOption: rewindHistoryOption,
                timelineScrollDirection: TimelineScrollDirection.storedValue(
                    self.timelineScrollDirection
                ),
                activeDisplay: targetDisplay,
                availableDisplays: availableDisplays
            )
        }
    }

    /// Live displays first, then any historical displays present in the frame
    /// buffer that aren't currently connected. Disconnected entries have a nil
    /// `displayID` so callers can treat them as non-interactive.
    private func mergedDisplays(frameBuffer: FrameBuffer) -> [DisplayInfo] {
        var seen: Set<UUID> = []
        var result: [DisplayInfo] = []
        for display in captureCoordinator.activeDisplays where seen.insert(display.id).inserted {
            result.append(display)
        }
        for historical in frameBuffer.knownDisplays() where seen.insert(historical.id).inserted {
            result.append(DisplayInfo(id: historical.id, displayID: nil, name: historical.name))
        }
        return result
    }

    private func resolveOverlayTargetDisplay() -> DisplayInfo? {
        if let screen = DisplayIdentity.screenContainingMouse(),
           let cgID = DisplayIdentity.displayID(for: screen),
           let info = captureCoordinator.display(forDisplayID: cgID) {
            return info
        }
        return captureCoordinator.activeDisplays.first
    }

    @objc private func showSettings() {
        startUpdaterIfNeeded()
        settingsWindowCoordinator.show()
    }

    @objc private func checkForUpdates(_ sender: Any?) {
        startUpdaterIfNeeded()
        updaterController.checkForUpdates(sender)
    }

    /// Sparkle's first-run "check automatically?" prompt used to land in the
    /// middle of the Screen Recording flow, and duplicate copies showed it too.
    /// Start it once recording works, or when the user asks for an update.
    private func startUpdaterIfNeeded() {
        guard !hasStartedUpdater else { return }
        hasStartedUpdater = true
        updaterController.startUpdater()
    }

    @objc private func quitApp() {
        NSApp.terminate(nil)
    }

    @objc private func showScreenRecordingHelp() {
        showPermissionAlert(force: true)
    }

    private func handleStatusMenuWillOpen() {
        // Opening the menu bar menu is an explicit return to JustNow, though it
        // does not activate the app.
        ScreenRecordingSettingsGuide.shared.close(.statusMenu)
        if launchMode?.watchesPrompts == true {
            statusItemController?.setWatchStatus(.current)
        }
        guard launchMode?.keepsHistory == true else { return }
        updateFrameCountMenuItem()
        updatePauseMenuItem()
        updatePermissionHelpMenuItem()
        refreshStatusItemCaptureState()
    }

    // MARK: - Helpers

    private var isOverlayVisible: Bool {
        overlayController?.isVisible == true
    }

    private func updateCapturePolicy() {
        guard captureCoordinator != nil else { return }
        let wasIdle = capturePolicyController.isLastAppliedPolicyIdle
        defer {
            // Entering or leaving idle changes how often the idle check runs.
            if capturePolicyController.isLastAppliedPolicyIdle != wasIdle {
                scheduleIdleTransitionCheck()
            }
        }
        capturePolicyController.applyIfNeeded(
            settings: currentCapturePolicySettings(),
            environment: currentCapturePolicyEnvironment(),
            isCapturing: captureCoordinator.isCapturing,
            applier: CapturePolicyApplier(
                updateCaptureInterval: { [weak self] in self?.captureCoordinator.updateCaptureInterval($0) },
                updateCaptureScale: { [weak self] in self?.captureCoordinator.updateCaptureScale($0) },
                updateFramePersistence: { [weak self] saveOptions, duplicatePolicy in
                    self?.frameBuffer?.updateSaveOptions(saveOptions, duplicatePolicy: duplicatePolicy)
                },
                updateOCRIndexingPolicy: { [weak self] in self?.frameBuffer?.updateOCRIndexingPolicy($0) },
                beginForegroundActivity: { [weak self] in self?.appNapPreventer.startActivity() },
                endForegroundActivity: { [weak self] in self?.appNapPreventer.stopActivity() }
            )
        )
    }

    private func updateRetentionPolicyIfNeeded() async {
        guard let frameBuffer else { return }
        let retentionPolicy = currentRetentionPolicy()
        guard retentionPolicy != lastAppliedRetentionPolicy else { return }
        lastAppliedRetentionPolicy = retentionPolicy
        await frameBuffer.updateRetentionPolicy(retentionPolicy)
    }

    private func currentRetentionPolicy() -> RetentionPolicy {
        RetentionPolicy.rewindHistory(
            RewindHistoryOption.resolved(from: rewindHistorySeconds),
            captureInterval: captureInterval,
            fullDetailWindow: RecentTimelineWindow.resolved(from: recentTimelineWindowSeconds).rawValue
        )
    }

    private func currentCapturePolicy() -> CapturePolicy {
        capturePolicyController.resolvePolicy(
            settings: currentCapturePolicySettings(),
            environment: currentCapturePolicyEnvironment()
        )
    }

    private func secondsSinceLastUserEvent() -> TimeInterval {
        // `~0` is the sentinel "any event type" — wrapped in `?? .null` to
        // avoid a future-Swift force-unwrap crash if the bridging tightens.
        let anyEventType = CGEventType(rawValue: ~0) ?? .null
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyEventType)
    }

    private func handleUserActivity() {
        guard capturePolicyController.noteUserActivity() else {
            scheduleIdleTransitionCheck()
            return
        }
        scheduleIdleTransitionCheck()
        updateCapturePolicy()
    }

    private func scheduleIdleTransitionCheck() {
        idleTransitionTimer?.invalidate()

        guard let remaining = capturePolicyController.idleTransitionDelay(
            for: secondsSinceLastUserEvent(),
            isCapturing: captureCoordinator?.isCapturing ?? false
        ) else { return }

        idleTransitionTimer = Timer.scheduledTimer(withTimeInterval: remaining, repeats: false) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [self] in
                self.updateCapturePolicy()
                // Keyboard-only activity never reaches handleUserActivity, so
                // re-arm from the system idle duration after every check.
                self.scheduleIdleTransitionCheck()
            }
        }
        idleTransitionTimer?.tolerance = min(remaining * 0.2, 5.0)
    }

    private func permissionRecoveryStatus() -> CaptureStatus {
        isRecoveringFromPermissionDenial = true
        updatePermissionHelpMenuItem()
        return captureRecoveryNeedsAttention ? .captureHelpNeeded : .recovering
    }

    private func updateFrameCountMenuItem() {
        statusItemController?.setFrameCount(frameBuffer?.frameCount ?? 0)
    }

    private func updateCaptureStatus(_ status: CaptureStatus) {
        lastCaptureStatus = status
        if status.shouldStartUpdaterIfNeeded {
            // Capture is not starting soon; don't leave updates disabled.
            startUpdaterIfNeeded()
        }
        statusItemController?.setCaptureStatus(status)
        refreshStatusItemCaptureState()
        if !isRunningUnderXCTest {
            AgentStatusFile.publish(
                status,
                hasScreenRecordingPermission: ScreenCaptureManager.hasScreenRecordingPermission(),
                in: PrivateStorageProtection.defaultStorageDirectory
            )
        }
    }

    private func refreshStatusItemCaptureState() {
        statusItemController?.setCaptureState(
            StatusItemCaptureState.resolve(
                status: lastCaptureStatus,
                isUserPaused: captureEventController.isUserPaused,
                blockReason: captureEventController.blockReason()
            )
        )
    }

    private func updatePauseMenuItem() {
        statusItemController?.setPaused(captureEventController.isUserPaused)
    }

    private func currentHotKeyConfiguration() -> HotKeyConfiguration {
        HotKeyConfiguration(
            overlayKeyCode: shortcutKeyCode,
            overlayModifiers: shortcutModifiers,
            capturePauseKeyCode: capturePauseShortcutKeyCode,
            capturePauseModifiers: capturePauseShortcutModifiers,
            overlayDismissKeyCode: overlayDismissKeyCode,
            overlayDismissModifiers: overlayDismissModifiers
        )
    }

    private func currentCapturePolicySettings() -> CapturePolicySettings {
        CapturePolicySettings(
            captureInterval: CaptureIntervalSetting.resolved(from: captureInterval),
            reduceCaptureOnBattery: reduceCaptureOnBattery
        )
    }

    private func currentCapturePolicyEnvironment() -> CapturePolicyEnvironment {
        CapturePolicyEnvironment(
            isOnBattery: PowerManager.isOnBattery(),
            isLowPowerModeEnabled: ProcessInfo.processInfo.isLowPowerModeEnabled,
            batteryChargeFraction: PowerManager.batteryChargeFraction(),
            idleDuration: secondsSinceLastUserEvent(),
            thermalState: ProcessInfo.processInfo.thermalState
        )
    }

    private func isScreenRecordingStillDeniedAfterSettle() async -> Bool {
        !(await CapturePermissionPreflight.waitForGrant(
            hasPermission: { ScreenCaptureManager.hasScreenRecordingPermission() },
            sleep: { duration in
                try? await Task.sleep(for: duration)
            }
        ))
    }

    private func handlePendingPermissionPromptResolutionIfNeeded() {
        guard !isPresentingPermissionAlert else { return }
        let resolution = screenRecordingPermission.resolvePendingPrompt(
            hasPermission: ScreenCaptureManager.hasScreenRecordingPermission()
        )
        switch resolution {
        case .none:
            return
        case .showRestartAlert:
            ScreenRecordingSettingsGuide.shared.close(.restartAlert)
            updateCaptureStatus(.restartRequired)
            showPermissionRestartAlert()
        case .showPermissionAlert:
            // This branch is one-shot per launch: by the time it fires the user has
            // already returned to JustNow without granting. Close the guide and
            // force the alert even if it already ran from the launch path, so the
            // user is never stuck without visible guidance.
            ScreenRecordingSettingsGuide.shared.close(.permissionAlert)
            updateCaptureStatus(.noPermission)
            showPermissionAlert(force: true)
        }
    }

    private func updatePermissionHelpMenuItem() {
        // macOS can keep reporting the grant after it is revoked mid-run, so a
        // capture stuck recovering also gets the help item.
        let needsPermissionHelp = captureRecoveryNeedsAttention
            || isRecoveringFromPermissionDenial
            || !ScreenCaptureManager.hasScreenRecordingPermission()
        statusItemController?.setPermissionHelpVisible(needsPermissionHelp)
        // A grant made in System Settings reaches JustNow only after a relaunch,
        // and clicking the menu bar icon does not bring the permission alert back.
        statusItemController?.setRelaunchVisible(
            screenRecordingPermission.mayHaveGrantedThisLaunch
                && !ScreenCaptureManager.hasScreenRecordingPermission()
        )
    }

    private func showPersistentCaptureRecoveryAlert() {
        guard !hasPresentedPersistentCaptureRecoveryAlert else { return }
        hasPresentedPersistentCaptureRecoveryAlert = true

        DiagnosticsLog.shared.log(
            "Permission",
            "Presenting persistent ScreenCaptureKit recovery guidance after maximum cooldown; \(CaptureSystemState.summary())"
        )

        let alert = NSAlert()
        alert.messageText = "JustNow Still Can't Capture"
        alert.informativeText = """
        macOS is blocking capture even though Screen Recording looks turned on. JustNow will keep retrying.

        If it doesn't recover, remove JustNow from the Screen Recording list, then relaunch JustNow.
        """
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Keep Retrying")

        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        ScreenRecordingSettingsGuide.shared.show(launchingFrom: alert.window.frame)
    }

    private func schedulePersistentCaptureRecoveryAlert() {
        // Broker recovery callbacks run while its request permit is still held.
        // Defer modal presentation so queued callers are released first.
        Task { @MainActor [weak self] in
            guard let self, self.captureRecoveryNeedsAttention else { return }
            self.showPersistentCaptureRecoveryAlert()
        }
    }

    private func presentPermissionAlert(status: CaptureStatus) {
        updateCaptureStatus(status)
        showPermissionAlert()
    }

    /// Returns true when the user chose Not Now.
    @discardableResult
    private func showPermissionAlert(force: Bool = false) -> Bool {
        guard !isPresentingPermissionAlert,
              screenRecordingPermission.consumePermissionAlertPresentation(force: force) else { return false }
        ScreenRecordingSettingsGuide.shared.close(.permissionAlert)

        DiagnosticsLog.shared.log(
            "Permission",
            "Presenting Screen Recording permission alert; \(CaptureSystemState.summary())"
        )

        // macOS applies a grant made while JustNow runs only after a relaunch, and
        // this process cannot detect it, so once the user has been to System
        // Settings, offer Relaunch JustNow first.
        let offersRelaunch = screenRecordingPermission.mayHaveGrantedThisLaunch
        let alert = NSAlert()
        alert.messageText = "Allow Screen Recording"
        alert.informativeText = """
        JustNow needs Screen Recording to keep a history of your screen. The history stays on this Mac.
        \(offersRelaunch ? "\nAlready turned on JustNow? Click Relaunch JustNow.\n" : "")
        In System Settings → Screen & System Audio Recording, click + and add JustNow, or turn it on if it's already listed. When macOS asks, click Quit & Reopen.
        """
        alert.alertStyle = .warning
        let relaunchButton = offersRelaunch ? alert.addButton(withTitle: "Relaunch JustNow") : nil
        let settingsButton = alert.addButton(withTitle: "Open System Settings")
        let notNowButton = alert.addButton(withTitle: "Not Now")
        notNowButton.keyEquivalent = "\u{1b}"
        let quitButton = offersRelaunch ? nil : alert.addButton(withTitle: "Quit JustNow")

        NSApp.activate(ignoringOtherApps: true)

        isPresentingPermissionAlert = true
        let response = alert.runModal()
        isPresentingPermissionAlert = false
        let buttonIndex = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        let chosenButton = alert.buttons.indices.contains(buttonIndex) ? alert.buttons[buttonIndex] : nil

        if let relaunchButton, chosenButton === relaunchButton {
            relaunchApp()
            return false
        } else if chosenButton === settingsButton {
            if !ScreenCaptureManager.hasScreenRecordingPermission() {
                screenRecordingPermission.noteOpenedPermissionSettings()
            }
            ScreenRecordingSettingsGuide.shared.show(launchingFrom: alert.window.frame)
        } else if let quitButton, chosenButton === quitButton {
            terminateFromRunLoop()
            return false
        } else {
            // Not Now: stay in the menu bar; Screen Recording Help… reopens this.
            // Permission setup is over for now, so updates can run.
            startUpdaterIfNeeded()
        }
        // A grant made while this alert was modal deferred its resolution.
        if ScreenCaptureManager.hasScreenRecordingPermission() {
            handlePendingPermissionPromptResolutionIfNeeded()
        }
        return chosenButton === notNowButton
    }


    private func showPermissionRestartAlert() {
        guard screenRecordingPermission.consumeRestartAlertPresentation() else { return }
        ScreenRecordingSettingsGuide.shared.close(.restartAlert)

        DiagnosticsLog.shared.log(
            "Permission",
            "Presenting restart-required alert after permission grant; \(CaptureSystemState.summary())"
        )

        let alert = NSAlert()
        alert.messageText = "Relaunch JustNow to Start Recording"
        alert.informativeText = """
        JustNow needs to relaunch once to use the new permission.
        """
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Relaunch JustNow")
        alert.addButton(withTitle: "Later")

        NSApp.activate(ignoringOtherApps: true)

        isPresentingPermissionAlert = true
        let response = alert.runModal()
        isPresentingPermissionAlert = false

        if response == .alertFirstButtonReturn {
            relaunchApp()
        } else {
            startUpdaterIfNeeded()
        }
    }

    private func showErrorAlert(_ error: Error) {
        if case FrameStoreError.storeInUse = error {
            // Another JustNow process holds the history lock, so this copy can
            // never record. Explain and leave the running copy in charge.
            DiagnosticsLog.shared.log("App", "Another JustNow instance owns the history store; quitting this copy")
            let alert = NSAlert()
            alert.messageText = "JustNow Is Already Running"
            alert.informativeText = "Another copy of JustNow is keeping your history. This copy will quit."
            alert.alertStyle = .informational
            alert.addButton(withTitle: "OK")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
            terminateFromRunLoop()
            return
        }

        let alert = NSAlert()
        alert.messageText = "Capture Error"
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .critical

        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
