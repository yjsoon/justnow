//
//  SettingsView.swift
//  JustNow
//

import SwiftUI
import Sparkle
import Foundation
import AppKit
import Combine

struct SettingsView: View {
    @AppStorage(AppStorageKey.captureInterval) private var captureInterval: Double = AppStorageDefault.captureInterval
    @AppStorage(AppStorageKey.rewindHistorySeconds)
    private var rewindHistorySeconds: Double = AppStorageDefault.rewindHistorySeconds
    @AppStorage(AppStorageKey.recentTimelineWindowSeconds)
    private var recentTimelineWindowSeconds: Double = AppStorageDefault.recentTimelineWindowSeconds
    @AppStorage(AppStorageKey.reduceCaptureOnBattery) private var reduceCaptureOnBattery: Bool = AppStorageDefault.reduceCaptureOnBattery
    @AppStorage(AppStorageKey.shortcutKeyCode) private var shortcutKeyCode: Int = AppStorageDefault.shortcutKeyCode
    @AppStorage(AppStorageKey.shortcutModifiers) private var shortcutModifiers: Int = AppStorageDefault.shortcutModifiers
    @AppStorage(AppStorageKey.capturePauseShortcutKeyCode) private var capturePauseShortcutKeyCode: Int = AppStorageDefault.capturePauseShortcutKeyCode
    @AppStorage(AppStorageKey.capturePauseShortcutModifiers) private var capturePauseShortcutModifiers: Int = AppStorageDefault.capturePauseShortcutModifiers
    @AppStorage(AppStorageKey.overlayDismissKeyCode) private var overlayDismissKeyCode: Int = AppStorageDefault.overlayDismissKeyCode
    @AppStorage(AppStorageKey.overlayDismissModifiers) private var overlayDismissModifiers: Int = AppStorageDefault.overlayDismissModifiers
    @AppStorage(AppStorageKey.textGrabSoundEnabled) private var textGrabSoundEnabled: Bool = AppStorageDefault.textGrabSoundEnabled
    @AppStorage(AppStorageKey.saveScreenshotSoundEnabled) private var saveScreenshotSoundEnabled: Bool = AppStorageDefault.saveScreenshotSoundEnabled
    @AppStorage(AppStorageKey.rewindDragAction) private var rewindDragAction: String = AppStorageDefault.rewindDragAction
    @AppStorage(AppStorageKey.timelineScrollDirection)
    private var timelineScrollDirection: String = AppStorageDefault.timelineScrollDirection
    @AppStorage(AppStorageKey.showMenuBarIcon) private var showMenuBarIcon: Bool = AppStorageDefault.showMenuBarIcon
    @AppStorage(AppStorageKey.hasSeenMenuBarHideInfo) private var hasSeenMenuBarHideInfo: Bool = AppStorageDefault.hasSeenMenuBarHideInfo
    @AppStorage(AppStorageKey.screenshotSaveLocationOverride)
    private var screenshotSaveLocationOverride: String = AppStorageDefault.screenshotSaveLocationOverride
    @AppStorage(AppStorageKey.screenshotSaveToFolder) private var screenshotSaveToFolder: Bool = AppStorageDefault.screenshotSaveToFolder
    @AppStorage(AppStorageKey.screenshotSaveToClipboard) private var screenshotSaveToClipboard: Bool = AppStorageDefault.screenshotSaveToClipboard
    @AppStorage(AppStorageKey.reducedDiskWritesEnabled)
    private var reducedDiskWritesEnabled: Bool = AppStorageDefault.reducedDiskWritesEnabled
    @AppStorage(AppStorageKey.recentDetailMemoryMiB)
    private var recentDetailMemoryMiB: Int = AppStorageDefault.recentDetailMemoryMiB
    @AppStorage(AppStorageKey.fasterSearchEnabled)
    private var fasterSearchEnabled: Bool = AppStorageDefault.fasterSearchEnabled
    @AppStorage(AppStorageKey.rewindEnabled) private var rewindEnabled: Bool = true
    @AppStorage(WatchSettings.Key.isEnabled) private var watchEnabled: Bool = false
    @State private var showHideIconInfoAlert: Bool = false
    @AppStorage(WatchSettings.Key.includesScreenshot) private var watchIncludesScreenshot: Bool = true
    @Bindable private var watchStore = WatchSettingsStore.shared
    @State private var watchStatus: WatchStatus = .current
    @State private var watchHasScreenRecording = CGPreflightScreenCaptureAccess()
    @State private var watchEndpointStatus: WatchEndpointStatus?

    var context: SettingsContext = SettingsContext()

    static let privacyPolicyURL = URL(string: "https://justnow.tk.sg/privacy")!

    enum Tab: Hashable {
        case general, rewind, capture, shortcuts, watch
    }

    @State var selectedTab: Tab = .general

    @State private var storageStatistics: FrameStorageStatistics = .empty
    @State private var projectionSamples: [FrameStorageSample] = []
    @State private var connectedDisplayIDs: [UUID] = []
    @State private var showClearConfirmation = false
    @State private var launchAtLoginAlertMessage: String?
    @State private var clearHistoryAlertMessage: String?
    @State private var showRelaunchConfirmation = false

    var body: some View {
        TabView(selection: $selectedTab) {
            generalSettingsTab.tag(Tab.general)
            // A Watch-only launch has no history, capture loop or shortcuts to set up.
            if context.launchMode.keepsHistory {
                rewindSettingsTab.tag(Tab.rewind)
                captureSettingsTab.tag(Tab.capture)
                shortcutsSettingsTab.tag(Tab.shortcuts)
            }
            if savedMode.watchesPrompts {
                watchSettingsTab.tag(Tab.watch)
            }
        }
        .tabViewStyle(.tabBarOnly)
        .frame(width: 660, height: 520)
        .navigationTitle("JustNow Settings")
        .task(id: frameBufferIdentity) {
            await updateStorageInfo()
        }
        .task(id: launchAtLoginIdentity) {
            context.refreshLaunchAtLoginState()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            context.refreshLaunchAtLoginState()
            // Returning from System Settings is when permissions change.
            watchStatus = .current
            watchHasScreenRecording = CGPreflightScreenCaptureAccess()
        }
        .task {
            await refreshSettingsLoop()
        }
        .alert("Clear History?", isPresented: $showClearConfirmation) {
            Button("Cancel", role: .cancel) { }
            Button("Clear All", role: .destructive) {
                Task {
                    do {
                        try await context.frameBuffer?.clear()
                    } catch {
                        clearHistoryAlertMessage = error.localizedDescription
                    }
                    await updateStorageInfo()
                }
            }
        } message: {
            Text("This will delete all captured frames. This cannot be undone.")
        }
        .alert("History clear needs attention", isPresented: clearHistoryAlertIsPresented) {
            Button("OK", role: .cancel) {
                clearHistoryAlertMessage = nil
            }
        } message: {
            Text(clearHistoryAlertMessage ?? "")
        }
        .alert("Launch on startup", isPresented: launchAtLoginAlertIsPresented) {
            Button("OK", role: .cancel) {
                launchAtLoginAlertMessage = nil
            }
        } message: {
            Text(launchAtLoginAlertMessage ?? "")
        }
        .alert("Menu bar icon hidden", isPresented: $showHideIconInfoAlert) {
            Button("Got it", role: .cancel) { }
        } message: {
            Text("To bring it back, open JustNow from Finder or Spotlight.")
        }
        .alert("Relaunch JustNow?", isPresented: $showRelaunchConfirmation) {
            Button("Cancel", role: .cancel) { }
            Button("Relaunch", role: .destructive) {
                context.relaunch()
            }
        } message: {
            Text("Recent detail held only in memory will be cleared.")
        }
    }

    private var clearHistoryAlertIsPresented: Binding<Bool> {
        Binding(
            get: { clearHistoryAlertMessage != nil },
            set: { if !$0 { clearHistoryAlertMessage = nil } }
        )
    }

    private var generalSettingsTab: some View {
        Form {
            Section("Mode") {
                Picker("JustNow does", selection: savedModeBinding) {
                    ForEach(AppMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                Text(savedMode.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if savedMode != context.launchMode {
                    LabeledContent("Relaunch JustNow to switch to \(savedMode.title).") {
                        Button("Relaunch…") {
                            // Only a launch that keeps history has recent detail to lose.
                            if context.launchMode.keepsHistory {
                                showRelaunchConfirmation = true
                            } else {
                                context.relaunch()
                            }
                        }
                    }
                    if !savedMode.keepsHistory {
                        Text("History already saved stays on this Mac until you clear it in Capture settings.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            Section("Launch") {
                Toggle("Launch on startup", isOn: launchAtLoginBinding)
                    .disabled(!context.canConfigureLaunchAtLogin)

                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Show menu bar icon", isOn: $showMenuBarIcon)
                        .onChange(of: showMenuBarIcon) { _, newValue in
                            if !newValue && !hasSeenMenuBarHideInfo {
                                showHideIconInfoAlert = true
                                hasSeenMenuBarHideInfo = true
                            }
                        }

                    if context.launchMode.keepsHistory {
                        Text("macOS may still show its recording indicator. Pause or quit JustNow to stop capture.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            Section("Software Update") {
                Button("Check for Updates…") {
                    context.checkForUpdates()
                }
                .disabled(!context.canCheckForUpdates)

                Toggle("Check for updates automatically", isOn: automaticChecksBinding)

                Toggle("Download updates automatically", isOn: automaticDownloadsBinding)
                    .disabled(!context.allowsAutomaticUpdates)
            }

            Section("Privacy") {
                Text(privacySummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Link("Privacy Policy", destination: Self.privacyPolicyURL)
            }
        }
        .formStyle(.grouped)
        .tabItem {
            Text("General")
        }
    }

    private var watchSettingsTab: some View {
        Form {
            Section("Phone alerts") {
                WatchPhoneSetupRows()

                TextField(
                    "ntfy server",
                    text: $watchStore.protected.ntfyServer,
                    prompt: Text(WatchSettings.defaultNtfyServer.absoluteString)
                )

                if !watchStore.protected.ntfyServer.isEmpty,
                   WatchSettings.webURL(from: watchStore.protected.ntfyServer) == nil {
                    Text("Enter the server's address in full, starting with https://. Until then alerts use \(watchNtfyServerName).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Toggle("Include a picture of the prompt", isOn: $watchIncludesScreenshot)
            }

            Section("Answer from your phone") {
                ForEach(watchSettings.processNames, id: \.self) { processName in
                    let kind = ApprovalWindowScanner.promptKind(ofProcess: processName)
                    Toggle(isOn: watchRemotePressBinding(for: processName)) {
                        Text(kind.title)
                        if let detail = kind.detail {
                            Text(detail)
                        }
                    }
                }

                Text("Alerts for the kinds you turn on get buttons, and a tap presses that button on this Mac. JustNow saves each press with a picture in its storage on this Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let watchStorageWarning {
                    Text(watchStorageWarning)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section("How answers reach this Mac") {
                Picker("Send answers through", selection: watchEndpointEnabledBinding) {
                    Text("ntfy").tag(false)
                    Text("Local endpoint").tag(true)
                }

                if watchStore.protected.endpointEnabled {
                    Picker("Listen on", selection: $watchStore.protected.endpointBinding) {
                        Text("This Mac only").tag(WatchEndpointBinding.localhost)
                        Text("Tailscale").tag(WatchEndpointBinding.tailscale)
                    }

                    TextField("Port", value: watchEndpointPortBinding, format: .number.grouping(.never))

                    TextField(
                        "Address your phone uses",
                        text: $watchStore.protected.endpointPublicURL,
                        prompt: Text(watchDefaultEndpointAddress)
                    )

                    if let watchEndpointStatus {
                        LabeledContent("Status") {
                            Text(watchEndpointStatus.displayText)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Text(watchAnswerRouteNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .task(id: watchStore.protected.endpointEnabled) {
                // The listener opens, fails and recovers on its own schedule.
                while !Task.isCancelled {
                    watchEndpointStatus = context.watchEndpointStatus()
                    try? await Task.sleep(for: .seconds(1))
                }
            }

            Section("Permissions") {
                LabeledContent("Accessibility") {
                    HStack(spacing: 8) {
                        Text(watchStatus == .active ? "Allowed" : "Not allowed")
                            .foregroundStyle(.secondary)
                        if watchStatus == .needsAccessibility {
                            Button("Open System Settings") {
                                WatchPermissions.openAccessibilitySettings()
                            }
                        }
                    }
                }

                Text(
                    ["JustNow uses Accessibility to read approval prompts and press their buttons.",
                     WatchPermissions.accessibilitySettingsNote]
                        .compactMap { $0 }
                        .joined(separator: " ")
                )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if watchIncludesScreenshot {
                    LabeledContent("Screen Recording") {
                        HStack(spacing: 8) {
                            Text(watchHasScreenRecording ? "Allowed" : "Not allowed")
                                .foregroundStyle(.secondary)
                            if !watchHasScreenRecording {
                                Button("Open System Settings") {
                                    ScreenRecordingSettingsGuide.shared.show(launchingFrom: nil)
                                }
                            }
                        }
                    }

                    Text("Used for the picture in an alert. Without it, alerts arrive with text only.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .formStyle(.grouped)
        .tabItem {
            Text("Watch")
        }
    }

    private var watchSettings: WatchSettings {
        .load(protected: watchStore.protected)
    }

    private func watchRemotePressBinding(for processName: String) -> Binding<Bool> {
        Binding(
            get: { watchStore.protected.remotePressProcessNames.contains(processName) },
            set: { isAllowed in
                if isAllowed {
                    watchStore.protected.remotePressProcessNames.insert(processName)
                } else {
                    watchStore.protected.remotePressProcessNames.remove(processName)
                }
            }
        )
    }

    private var watchEndpointEnabledBinding: Binding<Bool> {
        Binding(
            get: { watchStore.protected.endpointEnabled },
            set: { isEnabled in
                var protected = watchStore.protected
                if isEnabled {
                    protected.ensureEndpointToken()
                }
                protected.endpointEnabled = isEnabled
                watchStore.protected = protected
            }
        )
    }

    /// Keeps a port that cannot be listened on from being saved.
    private var watchEndpointPortBinding: Binding<Int> {
        Binding(
            get: { watchStore.protected.endpointPort },
            set: { port in
                if (1...Int(UInt16.max)).contains(port) {
                    watchStore.protected.endpointPort = port
                }
            }
        )
    }

    /// What alert buttons call when the address field is left empty.
    private var watchDefaultEndpointAddress: String {
        WatchSettings.defaultPublicURL(
            binding: watchStore.protected.endpointBinding,
            port: UInt16(clamping: watchStore.protected.endpointPort)
        ).absoluteString
    }

    private var watchAnswerRouteNote: String {
        guard watchStore.protected.endpointEnabled else {
            return "Taps pass through \(watchNtfyServerName) on a second private topic, and nothing on this Mac is reachable from outside. Anyone who learns your alert topic could answer as well as read."
        }
        let address = watchStore.protected.endpointPublicURL
        if !address.isEmpty, WatchSettings.webURL(from: address) == nil {
            return "Enter the address in full, starting with http:// or https://. Until then alerts use \(watchDefaultEndpointAddress)."
        }
        return "Taps go straight to this Mac and not through \(watchNtfyServerName), so your phone has to reach the address above. While the endpoint is not listening, alerts arrive without buttons."
    }

    private var watchNtfyServerName: String {
        let server = watchSettings.ntfyServer
        return server.host() ?? server.absoluteString
    }

    /// Says so when the settings above are not where only JustNow can reach them.
    private var watchStorageWarning: String? {
        if watchStore.isUnreadable {
            return "JustNow could not read its Watch settings from the Keychain, so changes here are not saved. Relaunch JustNow to try again."
        }
        if !watchStore.isProtected {
            return "This build of JustNow is not signed to keep Watch's settings in the Keychain, so other apps on this Mac can read and change them."
        }
        return nil
    }

    /// Watch is the one feature that sends screen content off this Mac, so
    /// the privacy summary has to say so whenever it is on.
    private var privacySummary: String {
        let history = "Your screen history stays on this Mac."
        guard savedMode.watchesPrompts else {
            return "\(history) JustNow only goes online for updates."
        }
        let content = watchIncludesScreenshot ? "the text and a picture" : "the text"
        let watch = "Watch sends \(content) of each approval prompt to your phone through \(watchNtfyServerName)."
        return savedMode.keepsHistory
            ? "\(history) \(watch) Otherwise JustNow only goes online for updates."
            : "\(watch) Otherwise JustNow only goes online for updates."
    }

    private var savedMode: AppMode {
        AppMode(keepsHistory: rewindEnabled, watchesPrompts: watchEnabled)
    }

    private var savedModeBinding: Binding<AppMode> {
        Binding(
            get: { savedMode },
            set: { mode in
                rewindEnabled = mode.keepsHistory
                watchEnabled = mode.watchesPrompts
            }
        )
    }

    private var rewindSettingsTab: some View {
        Form {
            Section("Timeline navigation") {
                LabeledContent {
                    Picker("", selection: $timelineScrollDirection) {
                        ForEach(TimelineScrollDirection.allCases) { direction in
                            Text(direction.settingsLabel).tag(direction.rawValue)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                } label: {
                    Text("Scrolling")
                }
            }

            Section("Text and screenshots") {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent {
                        Picker("", selection: $rewindDragAction) {
                            ForEach(RewindDragAction.allCases) { action in
                                Text(action.settingsLabel).tag(action.rawValue)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                    } label: {
                        Text("Default drag action")
                    }

                    Text("Hold ⌘ while dragging for the other action.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Toggle("Play copied-text sound", isOn: $textGrabSoundEnabled)
            }

            Section("Screenshot save location") {
                ScreenshotSaveLocationSettingsSection(
                    overridePath: $screenshotSaveLocationOverride,
                    saveToFolder: $screenshotSaveToFolder,
                    saveToClipboard: $screenshotSaveToClipboard,
                    saveScreenshotSoundEnabled: $saveScreenshotSoundEnabled
                )
            }
        }
        .formStyle(.grouped)
        .tabItem {
            Text("Rewind")
        }
    }

    private var captureSettingsTab: some View {
        Form {
            Section("History") {
                LabeledContent {
                    HStack(spacing: 8) {
                        Slider(value: resolvedCaptureInterval, in: CaptureIntervalSetting.allowedRange, step: 0.25)
                            .frame(width: 180)

                        Text(captureIntervalLabel)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 96, alignment: .trailing)
                    }
                } label: {
                    Text("Capture interval")
                }

                LabeledContent {
                    Picker("", selection: $rewindHistorySeconds) {
                        ForEach(RewindHistoryOption.allCases) { option in
                            Text(option.settingsLabel).tag(option.rawValue)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                } label: {
                    Text("Rewind history")
                }

                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent {
                        Picker("", selection: $recentTimelineWindowSeconds) {
                            ForEach(RecentTimelineWindow.allCases) { window in
                                Text(window.label).tag(window.rawValue)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .accessibilityLabel("Full-detail window")
                    } label: {
                        Text("Full-detail window")
                    }

                    Text("Older history keeps fewer frames.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                LabeledContent("Estimated image storage") {
                    Text(projectedStorage.map { "\(storageProjectionPrefix)\(formatBytes($0))" } ?? "Estimating…")
                        .foregroundStyle(.secondary)
                }
            }

            Section("Recent detail") {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Keep recent history in memory", isOn: $reducedDiskWritesEnabled)

                    if reducedDiskWritesEnabled {
                        Text("Some recent detail is lost when JustNow quits.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent {
                        Picker("", selection: resolvedRecentDetailMemoryMiB) {
                            ForEach(RecentDetailMemoryLimit.allCases) { limit in
                                Text(limit.label).tag(limit.rawValue)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .disabled(!reducedDiskWritesEnabled)
                    } label: {
                        Text("Memory limit")
                    }

                    if historyStorageChangeNeedsRelaunch {
                        HStack(spacing: 12) {
                            Text("Applies after relaunch.")
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            Spacer()

                            Button("Relaunch JustNow…", role: .destructive) {
                                showRelaunchConfirmation = true
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .tint(.red)
                        }
                    }
                }
            }

            Section("Battery") {
                Toggle("Reduce power use automatically", isOn: $reduceCaptureOnBattery)
                Text("On battery, in Low Power Mode, or when idle, JustNow captures less often at lower quality.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Storage") {
                LabeledContent("Durable disk payloads") {
                    Text("\(storageStatistics.durableFrameCount)")
                        .foregroundStyle(.secondary)
                }

                LabeledContent("Durable JPEG payload bytes") {
                    Text(formatBytes(storageStatistics.durableJPEGPayloadBytes))
                        .foregroundStyle(.secondary)
                }

                LabeledContent("SQLite allocated space") {
                    Text(formatBytes(storageStatistics.knownSQLiteAllocatedBytes))
                        .foregroundStyle(.secondary)
                }

                if storageStatistics.sqliteWALAllocatedBytes > 0 {
                    LabeledContent("SQLite WAL allocated space") {
                        Text(formatBytes(storageStatistics.sqliteWALAllocatedBytes))
                            .foregroundStyle(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Faster search", isOn: $fasterSearchEnabled)
                        .onChange(of: fasterSearchEnabled) { _, newValue in
                            context.applyFasterSearch(newValue)
                        }

                    Text("Uses about a quarter more disk.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                LabeledContent("RAM payloads") {
                    Text("\(storageStatistics.volatileFrameCount)")
                        .foregroundStyle(.secondary)
                }

                LabeledContent("Coalesced payloads") {
                    Text("\(storageStatistics.frameCount)")
                        .foregroundStyle(.secondary)
                }

                LabeledContent("RAM recent detail") {
                    Text(ramUsageDescription)
                        .foregroundStyle(.secondary)
                }

                if !storageStatistics.displayCoverage.isEmpty {
                    ForEach(storageStatistics.displayCoverage) { coverage in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(coverage.displayLabel)
                            Text(
                                "Disk \(formatCoveredTime(coverage.durable.coveredSeconds)) · RAM \(formatCoveredTime(coverage.volatile.coveredSeconds)) · Combined \(formatCoveredTime(coverage.combined.coveredSeconds))\(coverage.combined.hasGaps ? " · has gaps" : "")"
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                HStack(spacing: 8) {
                    Button("Open Storage Folder") {
                        openStorageFolder()
                    }

                    Spacer()

                    Button("Clear All History", role: .destructive) {
                        showClearConfirmation = true
                    }
                }
            }
        }
        .formStyle(.grouped)
        .tabItem {
            Text("Capture")
        }
    }

    private var shortcutsSettingsTab: some View {
        Form {
            Section("Keyboard Shortcuts") {
                shortcutRow("Open rewind") {
                    KeyboardShortcutRecorder(
                        keyCode: $shortcutKeyCode,
                        modifiers: $shortcutModifiers,
                        onRecordingChanged: context.notifyShortcutRecordingChanged
                    )
                    .frame(maxWidth: 240)
                    .onChange(of: shortcutKeyCode) { _, _ in context.notifyShortcutChanged() }
                    .onChange(of: shortcutModifiers) { _, _ in context.notifyShortcutChanged() }
                }

                shortcutRow("Pause or resume recording") {
                    KeyboardShortcutRecorder(
                        keyCode: $capturePauseShortcutKeyCode,
                        modifiers: $capturePauseShortcutModifiers,
                        onRecordingChanged: context.notifyShortcutRecordingChanged
                    )
                    .frame(maxWidth: 240)
                    .onChange(of: capturePauseShortcutKeyCode) { _, _ in context.notifyShortcutChanged() }
                    .onChange(of: capturePauseShortcutModifiers) { _, _ in context.notifyShortcutChanged() }
                }

                shortcutRow("Close rewind") {
                    KeyboardShortcutRecorder(
                        keyCode: $overlayDismissKeyCode,
                        modifiers: $overlayDismissModifiers,
                        allowsEscapeShortcut: true,
                        placeholder: "Press key",
                        onRecordingChanged: context.notifyShortcutRecordingChanged
                    )
                    .frame(maxWidth: 240)
                    .onChange(of: overlayDismissKeyCode) { _, _ in context.notifyShortcutChanged() }
                    .onChange(of: overlayDismissModifiers) { _, _ in context.notifyShortcutChanged() }
                }

                if let shortcutConflictMessage {
                    Text(shortcutConflictMessage)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .formStyle(.grouped)
        .tabItem {
            Text("Shortcuts")
        }
    }

    private var captureIntervalLabel: String {
        let resolvedInterval = CaptureIntervalSetting.resolved(from: captureInterval)
        let seconds = resolvedInterval.formatted(
            .number.precision(.fractionLength(0...2))
        )
        let framesPerSecond = (1 / resolvedInterval).formatted(
            .number.precision(.fractionLength(0...1))
        )
        return "\(seconds)s · up to \(framesPerSecond) fps"
    }

    private var resolvedCaptureInterval: Binding<Double> {
        Binding(
            get: { CaptureIntervalSetting.resolved(from: captureInterval) },
            set: { captureInterval = CaptureIntervalSetting.resolved(from: $0) }
        )
    }

    private var resolvedRecentDetailMemoryMiB: Binding<Int> {
        Binding(
            get: { RecentDetailMemoryLimit.resolved(from: recentDetailMemoryMiB).rawValue },
            set: { recentDetailMemoryMiB = RecentDetailMemoryLimit.resolved(from: $0).rawValue }
        )
    }

    private var desiredHistoryStorageMode: HistoryStorageMode {
        guard reducedDiskWritesEnabled else { return .allDisk }
        return .hybridRAM(
            byteCap: RecentDetailMemoryLimit.resolved(from: recentDetailMemoryMiB).byteCount
        )
    }

    private var historyStorageChangeNeedsRelaunch: Bool {
        guard let frameBuffer = context.frameBuffer else { return false }
        return frameBuffer.historyStorageMode != desiredHistoryStorageMode
    }

    private var projectedStorage: Int64? {
        StorageEstimate.projectedBytes(
            policy: .rewindHistory(
                RewindHistoryOption.resolved(from: rewindHistorySeconds),
                captureInterval: captureInterval,
                fullDetailWindow: RecentTimelineWindow.resolved(
                    from: recentTimelineWindowSeconds
                ).rawValue
            ),
            captureInterval: captureInterval,
            samples: projectionSamples,
            connectedDisplayIDs: connectedDisplayIDs
        )
    }

    private var storageProjectionPrefix: String {
        StorageEstimate.projectionKind(for: desiredHistoryStorageMode).valuePrefix
    }

    private func updateStorageInfo() async {
        if let buffer = context.frameBuffer {
            let bufferIdentity = ObjectIdentifier(buffer)
            let statistics = await buffer.storageStatistics()
            guard !Task.isCancelled, context.frameBuffer.map(ObjectIdentifier.init) == bufferIdentity else { return }
            storageStatistics = statistics
            projectionSamples = statistics.projectionSamples
            connectedDisplayIDs = NSScreen.screens.compactMap { screen in
                DisplayIdentity.displayID(for: screen).map { DisplayIdentity.info(for: $0).id }
            }
        } else {
            storageStatistics = .empty
            projectionSamples = []
            connectedDisplayIDs = []
        }
    }

    private func openStorageFolder() {
        let storageURL = PrivateStorageProtection.defaultStorageDirectory
        try? FileManager.default.createDirectory(
            at: storageURL,
            withIntermediateDirectories: true,
            attributes: PrivateStorageProtection.ownerOnlyDirectoryAttributes
        )
        PrivateStorageProtection.apply(to: storageURL)
        NSWorkspace.shared.open(storageURL)
    }

    private var frameBufferIdentity: ObjectIdentifier? {
        context.frameBuffer.map(ObjectIdentifier.init)
    }

    private var launchAtLoginIdentity: ObjectIdentifier? {
        context.launchAtLoginManager.map(ObjectIdentifier.init)
    }

    /// Storage aggregation touches SQLite and filesystem allocation metadata,
    /// so refresh it on a slow cadence while Settings is open.
    private func refreshSettingsLoop() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled else { return }
            await updateStorageInfo()
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        return bytes.formatted(.byteCount(style: .file))
    }

    private var ramUsageDescription: String {
        guard storageStatistics.configuredVolatileByteCap > 0 else { return "Off" }
        let effective = storageStatistics.volatileByteCap
        let configured = storageStatistics.configuredVolatileByteCap
        let base = "\(formatBytes(storageStatistics.volatileBytes)) of \(formatBytes(effective))"
        guard effective < configured else { return base }
        return "\(base) effective (\(formatBytes(configured)) configured)"
    }

    private func formatCoveredTime(_ seconds: TimeInterval) -> String {
        let rounded = max(0, Int(seconds.rounded()))
        if rounded >= 3600 {
            return "\(rounded / 3600)h \((rounded % 3600) / 60)m"
        }
        if rounded >= 60 {
            return "\(rounded / 60)m \(rounded % 60)s"
        }
        return "\(rounded)s"
    }

    private var automaticChecksBinding: Binding<Bool> {
        Binding(
            get: { context.automaticallyChecksForUpdates },
            set: context.setAutomaticallyChecksForUpdates
        )
    }

    private var automaticDownloadsBinding: Binding<Bool> {
        Binding(
            get: { context.automaticallyDownloadsUpdates },
            set: context.setAutomaticallyDownloadsUpdates
        )
    }

    private var launchAtLoginBinding: Binding<Bool> {
        Binding(
            get: { context.launchAtLoginEnabled },
            set: { newValue in
                do {
                    let result = try context.setLaunchAtLoginEnabled(newValue)

                    if result == .requiresApproval {
                        launchAtLoginAlertMessage = "Turn on JustNow in System Settings > General > Login Items."
                    }
                } catch {
                    launchAtLoginAlertMessage = error.localizedDescription
                }
            }
        )
    }

    private var launchAtLoginAlertIsPresented: Binding<Bool> {
        Binding(
            get: { launchAtLoginAlertMessage != nil },
            set: { isPresented in
                if !isPresented {
                    launchAtLoginAlertMessage = nil
                }
            }
        )
    }

    @ViewBuilder
    private func shortcutRow<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        LabeledContent {
            content()
                .frame(width: 240, alignment: .trailing)
        } label: {
            Text(title)
        }
    }

    private var shortcutConflictMessage: String? {
        let shortcuts: [(label: String, keyCode: Int, modifiers: Int)] = [
            ("Open rewind", shortcutKeyCode, shortcutModifiers),
            ("Pause or resume recording", capturePauseShortcutKeyCode, capturePauseShortcutModifiers),
            ("Close rewind", overlayDismissKeyCode, overlayDismissModifiers)
        ]

        for index in shortcuts.indices {
            let current = shortcuts[index]
            guard current.keyCode != -1 else { continue }

            guard index + 1 < shortcuts.count else { continue }

            for comparisonIndex in (index + 1)..<shortcuts.count {
                let comparison = shortcuts[comparisonIndex]
                guard comparison.keyCode != -1 else { continue }

                if HotKeyController.conflicts(current.keyCode, current.modifiers, comparison.keyCode, comparison.modifiers) {
                    return "\(current.label) and \(comparison.label) should not share the same shortcut."
                }
            }
        }

        return nil
    }
}

#Preview {
    SettingsView()
}
