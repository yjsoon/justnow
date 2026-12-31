import XCTest
@testable import JustNow

final class WatchModeTests: XCTestCase {
    private func window(_ id: CGWindowID, process: String = "UserNotificationCenter") -> ApprovalPromptWindow {
        ApprovalPromptWindow(
            windowID: id,
            processID: 100,
            processName: process,
            bounds: CGRect(x: 400, y: 50, width: 410, height: 384)
        )
    }

    private func content(buttons titles: [String], asksForPassword: Bool = false) -> ApprovalPromptContent {
        ApprovalPromptContent(
            frame: CGRect(x: 500, y: 120, width: 260, height: 234),
            texts: ["Allow “App” to access your microphone?", "Reason."],
            buttons: titles.enumerated().map { index, title in
                ApprovalPromptButton(
                    title: title,
                    role: .classify(title: title),
                    frame: CGRect(x: 500 + index * 120, y: 300, width: 112, height: 30),
                    isEnabled: true
                )
            },
            asksForPassword: asksForPassword
        )
    }

    // MARK: - Reading prompts

    func testButtonRolesFollowSystemPromptVocabulary() {
        // macOS writes "Don’t" with a typographic apostrophe, and it contains "Allow".
        XCTAssertEqual(ApprovalButtonRole.classify(title: "Don’t Allow"), .deny)
        XCTAssertEqual(ApprovalButtonRole.classify(title: "Deny"), .deny)
        XCTAssertEqual(ApprovalButtonRole.classify(title: "Allow"), .allow)
        XCTAssertEqual(ApprovalButtonRole.classify(title: "Allow All Photos"), .allow)
        XCTAssertEqual(ApprovalButtonRole.classify(title: "OK"), .allow)
        XCTAssertEqual(ApprovalButtonRole.classify(title: "Open System Settings"), .other)
        XCTAssertEqual(ApprovalButtonRole.classify(title: "Help"), .other)
    }

    func testPasswordPromptOffersOnlyRefusalRemotely() {
        let prompt = ApprovalPrompt(
            id: "p",
            window: window(1, process: "SecurityAgent"),
            content: content(buttons: ["Allow Access", "Don’t Allow"], asksForPassword: true)
        )

        XCTAssertNotNil(prompt.needsInPersonReason)
        XCTAssertEqual(prompt.remotelyPressableButtons.map(\.index), [1])
    }

    func testPromptWithoutApprovalButtonNeedsInPerson() {
        let prompt = ApprovalPrompt(
            id: "p",
            window: window(1, process: "universalAccessAuthWarn"),
            content: content(buttons: ["Open System Settings", "Deny"])
        )

        XCTAssertNotNil(prompt.needsInPersonReason)
        XCTAssertEqual(prompt.remotelyPressableButtons.map(\.button.title), ["Deny"])
    }

    func testReadablePromptExposesBothAnswers() {
        let prompt = ApprovalPrompt(id: "p", window: window(1), content: content(buttons: ["Don’t Allow", "Allow"]))

        XCTAssertNil(prompt.needsInPersonReason)
        XCTAssertEqual(prompt.remotelyPressableButtons.map(\.button.role), [.deny, .allow])
        XCTAssertEqual(prompt.question, "Allow “App” to access your microphone?")
    }

    func testScannerKeepsOnlyDialogSizedWindowsOfListedProcesses() {
        func info(_ id: Int, owner: String, width: Int, height: Int) -> [String: Any] {
            // The window server reports numbers as NSNumber.
            [
                kCGWindowNumber as String: NSNumber(value: id),
                kCGWindowOwnerPID as String: NSNumber(value: 100),
                kCGWindowOwnerName as String: owner,
                kCGWindowAlpha as String: NSNumber(value: 1.0),
                kCGWindowBounds as String: ["X": 10, "Y": 20, "Width": width, "Height": height] as NSDictionary,
            ]
        }
        let windows = ApprovalWindowScanner.promptWindows(
            in: [
                info(1, owner: "UserNotificationCenter", width: 410, height: 384),
                info(2, owner: "UserNotificationCenter", width: 4, height: 4),
                info(3, owner: "Finder", width: 800, height: 600),
            ],
            processNames: ["UserNotificationCenter"]
        )

        XCTAssertEqual(windows.map(\.windowID), [1])
        XCTAssertEqual(windows.first?.bounds, CGRect(x: 10, y: 20, width: 410, height: 384))
    }

    // MARK: - One alert per prompt

    func testPromptIsReportedOnceWhileItsWindowStaysOpen() {
        var tracker = ApprovalPromptTracker()
        let read: (ApprovalPromptWindow) -> ApprovalPromptContent? = { _ in self.content(buttons: ["Don’t Allow", "Allow"]) }

        XCTAssertEqual(tracker.update(windows: [window(1)], read: read).count, 1)
        XCTAssertEqual(tracker.update(windows: [window(1)], read: read).count, 0)
        XCTAssertEqual(tracker.update(windows: [window(1), window(2)], read: read).map(\.window.windowID), [2])
    }

    func testClosedPromptIsForgottenAndANewWindowIsANewPrompt() {
        var tracker = ApprovalPromptTracker()
        let read: (ApprovalPromptWindow) -> ApprovalPromptContent? = { _ in self.content(buttons: ["Allow"]) }

        let first = tracker.update(windows: [window(1)], read: read)[0]
        XCTAssertNotNil(tracker.prompt(withID: first.id))
        XCTAssertTrue(tracker.update(windows: [], read: read).isEmpty)
        XCTAssertNil(tracker.prompt(withID: first.id))

        let second = tracker.update(windows: [window(2)], read: read)[0]
        XCTAssertNotEqual(first.id, second.id)
    }

    func testUnreadablePromptIsReportedAfterWaitingForItsButtons() {
        var tracker = ApprovalPromptTracker()
        let unreadable: (ApprovalPromptWindow) -> ApprovalPromptContent? = { _ in nil }

        XCTAssertTrue(tracker.update(windows: [window(1)], read: unreadable).isEmpty)
        XCTAssertTrue(tracker.update(windows: [window(1)], read: unreadable).isEmpty)
        let reported = tracker.update(windows: [window(1)], read: unreadable)

        XCTAssertEqual(reported.count, 1)
        XCTAssertNil(reported[0].content)
        XCTAssertTrue(reported[0].remotelyPressableButtons.isEmpty)
        XCTAssertTrue(tracker.update(windows: [window(1)], read: unreadable).isEmpty)
    }

    func testButtonsArrivingLateAreStillRead() {
        var tracker = ApprovalPromptTracker()

        XCTAssertTrue(tracker.update(windows: [window(1)], read: { _ in self.content(buttons: []) }).isEmpty)
        let reported = tracker.update(windows: [window(1)], read: { _ in self.content(buttons: ["Don’t Allow", "Allow"]) })

        XCTAssertEqual(reported.first?.content?.buttons.count, 2)
    }

    func testAnsweredPromptCannotBePressedAgain() {
        var tracker = ApprovalPromptTracker()
        let prompt = tracker.update(windows: [window(1)], read: { _ in self.content(buttons: ["Allow"]) })[0]

        tracker.forget(promptID: prompt.id)

        XCTAssertNil(tracker.prompt(withID: prompt.id))
    }

    // MARK: - Remote presses

    func testPressCommandSurvivesBothTransports() {
        let command = WatchPressCommand(promptID: "ab12", buttonIndex: 1)

        XCTAssertEqual(WatchPressCommand(endpointPath: command.endpointPath), command)
        XCTAssertEqual(WatchPressCommand(replyBody: command.replyBody), command)
        XCTAssertNil(WatchPressCommand(endpointPath: "/v1/prompts/ab12/buttons/-1"))
        XCTAssertNil(WatchPressCommand(endpointPath: "/v1/prompts//buttons/1"))
        XCTAssertNil(WatchPressCommand(endpointPath: "/v1/prompts/ab12/buttons/1/extra"))
        XCTAssertNil(WatchPressCommand(replyBody: "press ab12"))
        XCTAssertNil(WatchPressCommand(replyBody: "hello"))
    }

    func testEndpointRequiresTheTokenBeforeAnythingElse() throws {
        func decide(_ head: String, token: String = "secret") throws -> WatchEndpointDecision {
            WatchEndpointDecision.decide(try XCTUnwrap(WatchEndpointRequest(head: head)), token: token)
        }
        let path = "/v1/prompts/ab12/buttons/1"

        XCTAssertEqual(
            try decide("POST \(path) HTTP/1.1\r\nHost: x\r\nauthorization: Bearer secret"),
            .press(WatchPressCommand(promptID: "ab12", buttonIndex: 1))
        )
        XCTAssertEqual(try decide("POST \(path) HTTP/1.1\r\nHost: x"), .reject(statusCode: 401))
        XCTAssertEqual(try decide("POST \(path) HTTP/1.1\r\nAuthorization: Bearer secrex"), .reject(statusCode: 401))
        XCTAssertEqual(try decide("POST \(path) HTTP/1.1\r\nAuthorization: Bearer secret2"), .reject(statusCode: 401))
        // A missing token must not make the endpoint open.
        XCTAssertEqual(try decide("POST \(path) HTTP/1.1\r\nAuthorization: Bearer ", token: ""), .reject(statusCode: 401))
        // An unauthenticated caller cannot tell a bad path from a good one.
        XCTAssertEqual(try decide("POST /nope HTTP/1.1\r\nHost: x"), .reject(statusCode: 401))
        XCTAssertEqual(try decide("GET \(path) HTTP/1.1\r\nAuthorization: Bearer secret"), .reject(statusCode: 405))
        XCTAssertEqual(try decide("POST /nope HTTP/1.1\r\nAuthorization: Bearer secret"), .reject(statusCode: 404))
    }

    func testEndpointBindsOnlyToLoopbackOrTailscaleAddresses() {
        XCTAssertEqual(WatchEndpointBinding.localhost.address(), "127.0.0.1")
        XCTAssertTrue(WatchEndpointBinding.isTailscale("100.64.0.1"))
        XCTAssertTrue(WatchEndpointBinding.isTailscale("100.127.255.254"))
        XCTAssertFalse(WatchEndpointBinding.isTailscale("100.128.0.1"))
        XCTAssertFalse(WatchEndpointBinding.isTailscale("192.168.1.10"))
        XCTAssertFalse(WatchEndpointBinding.isTailscale("10.0.0.1"))
    }

    func testWatchIsOffAndPressesNothingByDefault() throws {
        let suiteName = "WatchModeTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var settings = loadWatchSettings(from: defaults)
        XCTAssertFalse(settings.isEnabled)
        XCTAssertNil(settings.endpoint)
        XCTAssertTrue(settings.remotePressProcessNames.isEmpty)
        XCTAssertEqual(settings.processNames, ApprovalWindowScanner.defaultProcessNames)

        // Turning the endpoint on without a token leaves it off.
        defaults.set(true, forKey: WatchSettings.Key.endpointEnabled)
        XCTAssertNil(loadWatchSettings(from: defaults).endpoint)

        defaults.set("token", forKey: WatchSettings.Key.endpointToken)
        defaults.set(["SecurityAgent", "MyAgent"], forKey: WatchSettings.Key.processNames)
        settings = loadWatchSettings(from: defaults)
        XCTAssertEqual(settings.endpoint?.binding, .localhost)
        XCTAssertEqual(settings.endpoint?.port, WatchSettings.defaultEndpointPort)
        XCTAssertEqual(settings.processNames, ["SecurityAgent", "MyAgent"])
    }

    func testTurningTheEndpointOnInSettingsGivesItATokenThatIsKept() throws {
        var protected = WatchProtectedSettings()
        protected.endpointEnabled = true

        protected.ensureEndpointToken()
        let token = try XCTUnwrap(WatchSettings.load(protected: protected).endpoint?.token)
        // 256 random bits: the token is all that stands between the port and a press.
        XCTAssertNotNil(token.wholeMatch(of: /[0-9a-f]{64}/))

        // Alerts already on the phone carry the token, so it must not change.
        protected.ensureEndpointToken()
        XCTAssertEqual(protected.endpointToken, token)
    }

    func testAddressWithoutASchemeIsNotUsedForAlertButtons() throws {
        let defaults = try makeWatchDefaults()
        defaults.set(true, forKey: WatchSettings.Key.endpointEnabled)
        defaults.set("token", forKey: WatchSettings.Key.endpointToken)
        defaults.set(5000, forKey: WatchSettings.Key.endpointPort)

        // URL(string:) accepts this and reads "my-mac" as the scheme.
        defaults.set("my-mac:5000", forKey: WatchSettings.Key.endpointPublicURL)
        XCTAssertEqual(
            loadWatchSettings(from: defaults).endpoint?.buttonURL,
            URL(string: "http://127.0.0.1:5000")
        )

        defaults.set("  https://my-mac.example.ts.net/watch \n", forKey: WatchSettings.Key.endpointPublicURL)
        XCTAssertEqual(
            loadWatchSettings(from: defaults).endpoint?.buttonURL,
            URL(string: "https://my-mac.example.ts.net/watch")
        )
    }

    func testEveryWatchedProcessHasANameForSettings() {
        for processName in ApprovalWindowScanner.defaultProcessNames {
            XCTAssertNotEqual(ApprovalWindowScanner.promptKind(ofProcess: processName).title, processName)
        }
        XCTAssertEqual(ApprovalWindowScanner.promptKind(ofProcess: "MyAgent").title, "MyAgent")
    }

    func testEndpointButtonURLIsTheSameWithOrWithoutATrailingSlash() throws {
        let command = WatchPressCommand(promptID: "ab12", buttonIndex: 1)
        for base in ["http://mac.example.ts.net:47813", "http://mac.example.ts.net:47813/"] {
            let route = WatchResponseRoute.endpoint(publicURL: try XCTUnwrap(URL(string: base)), token: "secret")
            let action = try XCTUnwrap(route.action(label: "Allow", command: command))

            XCTAssertEqual(action.url.absoluteString, "http://mac.example.ts.net:47813/v1/prompts/ab12/buttons/1")
            XCTAssertEqual(WatchPressCommand(endpointPath: action.url.path), command)
            XCTAssertEqual(action.headers, ["Authorization": "Bearer secret"])
        }
    }

    func testButtonsAreOfferedOnlyWhileSomethingListensForThem() {
        var settings = WatchSettings()
        XCTAssertNil(settings.responseRoute(endpointIsListening: false))

        settings.ntfyReplyTopic = "reply"
        XCTAssertEqual(
            settings.responseRoute(endpointIsListening: false),
            .ntfyReply(server: WatchSettings.defaultNtfyServer, topic: "reply")
        )

        let publicURL = URL(string: "http://127.0.0.1:47813")!
        settings.endpoint = WatchSettings.Endpoint(binding: .tailscale, port: 47813, token: "secret", publicURL: publicURL)
        XCTAssertEqual(settings.responseRoute(endpointIsListening: true), .endpoint(publicURL: publicURL, token: "secret"))
        // A dead endpoint must not quietly move presses onto the public reply topic.
        XCTAssertNil(settings.responseRoute(endpointIsListening: false))
    }

    // MARK: - ntfy

    func testWatchGeneratesSeparateAlertAndReplyTopics() throws {
        var protected = WatchProtectedSettings()

        protected.ensureNtfyTopics()

        let settings = WatchSettings.load(protected: protected)
        let topic = try XCTUnwrap(settings.ntfyTopic)
        let replyTopic = try XCTUnwrap(settings.ntfyReplyTopic)
        XCTAssertNotEqual(topic, replyTopic)
        for name in [topic, replyTopic] {
            // 128 random bits, in characters ntfy accepts in a topic name.
            XCTAssertNotNil(name.wholeMatch(of: /justnow-[0-9a-f]{32}/))
        }
        XCTAssertEqual(
            settings.responseRoute(endpointIsListening: false),
            .ntfyReply(server: WatchSettings.defaultNtfyServer, topic: replyTopic)
        )
    }

    func testTopicsThePhoneAlreadySubscribedToAreKept() throws {
        var protected = WatchProtectedSettings()
        protected.ntfyTopic = "my-alerts"

        protected.ensureNtfyTopics()
        let replyTopic = try XCTUnwrap(protected.ntfyReplyTopic)
        // Starting Watch again must not strand the phone on a stale topic.
        protected.ensureNtfyTopics()

        XCTAssertEqual(protected.ntfyTopic, "my-alerts")
        XCTAssertEqual(protected.ntfyReplyTopic, replyTopic)
    }

    func testAlertsGoToTheServerSetInSettingsOnceItIsAFullAddress() {
        var protected = WatchProtectedSettings()
        XCTAssertEqual(WatchSettings.load(protected: protected).ntfyServer, WatchSettings.defaultNtfyServer)

        protected.ntfyServer = "ntfy.example.com"
        XCTAssertEqual(WatchSettings.load(protected: protected).ntfyServer, WatchSettings.defaultNtfyServer)

        protected.ntfyServer = "https://ntfy.example.com"
        XCTAssertEqual(WatchSettings.load(protected: protected).ntfyServer, URL(string: "https://ntfy.example.com"))
    }

    // MARK: - Protected settings

    func testPreferencesCannotTurnAnsweringOnWhenSettingsAreKeptInTheKeychain() throws {
        // What another app could write to JustNow's preferences.
        let defaults = try makeWatchDefaults()
        defaults.set(["UserNotificationCenter"], forKey: WatchSettings.Key.remotePressProcessNames)
        defaults.set("planted-alerts", forKey: WatchSettings.Key.ntfyTopic)
        defaults.set("planted-replies", forKey: WatchSettings.Key.ntfyReplyTopic)
        defaults.set("https://ntfy.example.com", forKey: WatchSettings.Key.ntfyServer)
        defaults.set(true, forKey: WatchSettings.Key.endpointEnabled)
        defaults.set("planted-token", forKey: WatchSettings.Key.endpointToken)
        let store = WatchSettingsStore(storage: FakeProtectedStorage())

        let settings = WatchSettings.load(from: defaults, protected: store.protected)

        XCTAssertTrue(settings.remotePressProcessNames.isEmpty)
        XCTAssertNil(settings.ntfyTopic)
        XCTAssertNil(settings.ntfyReplyTopic)
        XCTAssertEqual(settings.ntfyServer, WatchSettings.defaultNtfyServer)
        XCTAssertNil(settings.endpoint)
    }

    func testAChangeIsSavedAndReportedOnce() {
        let storage = FakeProtectedStorage()
        let store = WatchSettingsStore(storage: storage)
        var changes = 0
        store.onChange = { changes += 1 }

        store.protected.remotePressProcessNames.insert("UserNotificationCenter")
        // Setting what is already set is not a change.
        store.protected.remotePressProcessNames.insert("UserNotificationCenter")

        XCTAssertEqual(storage.stored?.remotePressProcessNames, ["UserNotificationCenter"])
        XCTAssertEqual(changes, 1)
        // The next launch reads back what this one saved.
        XCTAssertEqual(WatchSettingsStore(storage: storage).protected, store.protected)
    }

    func testSettingsThatCouldNotBeReadAreNotSavedOver() {
        let storage = FakeProtectedStorage()
        storage.loadFails = true
        let store = WatchSettingsStore(storage: storage, diagnostics: SilentDiagnostics())

        store.protected.ensureNtfyTopics()

        XCTAssertTrue(store.isUnreadable)
        XCTAssertNil(storage.stored)
    }

    func testBuildsWithoutTheKeychainKeepEverySettingInPreferences() throws {
        let defaults = try makeWatchDefaults()
        let storage = WatchPreferencesStorage(defaults: defaults)
        XCTAssertFalse(storage.isProtected)
        XCTAssertEqual(storage.load(), WatchProtectedSettings())

        var protected = WatchProtectedSettings()
        protected.ntfyServer = "https://ntfy.example.com"
        protected.ensureNtfyTopics()
        protected.remotePressProcessNames = ["SecurityAgent", "UserNotificationCenter"]
        protected.endpointEnabled = true
        protected.endpointBinding = .tailscale
        protected.endpointPort = 5000
        protected.ensureEndpointToken()
        protected.endpointPublicURL = "https://my-mac.example.ts.net"
        storage.save(protected)

        XCTAssertEqual(storage.load(), protected)

        // Turning answering back off must not leave the old values behind.
        storage.save(WatchProtectedSettings())
        XCTAssertEqual(storage.load(), WatchProtectedSettings())
    }

    private func loadWatchSettings(from defaults: UserDefaults) -> WatchSettings {
        WatchSettings.load(from: defaults, protected: WatchPreferencesStorage(defaults: defaults).load())
    }

    private func makeWatchDefaults() throws -> UserDefaults {
        let suiteName = "WatchModeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        addTeardownBlock {
            defaults.removePersistentDomain(forName: suiteName)
        }
        return defaults
    }

    func testNtfyAlertCarriesTheImageAndAnswerButtons() throws {
        let channel = NtfyAlertChannel(server: URL(string: "https://ntfy.example")!, topic: "topic")
        let alert = WatchAlert(
            title: "Allow “App” to access your microphone?",
            message: "Reason.\nFrom UserNotificationCenter.",
            imagePNG: Data([1, 2, 3]),
            actions: [
                WatchAlertAction(
                    label: "Don’t Allow",
                    url: URL(string: "http://127.0.0.1:47813/v1/prompts/ab12/buttons/0")!,
                    headers: ["Authorization": "Bearer secret"],
                    body: nil
                ),
                WatchAlertAction(
                    label: "Allow",
                    url: URL(string: "https://ntfy.example/reply")!,
                    headers: [:],
                    body: "press ab12 1"
                ),
            ]
        )

        let request = channel.request(for: alert)

        XCTAssertEqual(request.url?.absoluteString, "https://ntfy.example/topic")
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.httpBody, Data([1, 2, 3]))
        XCTAssertEqual(request.value(forHTTPHeaderField: "Filename"), "prompt.png")
        XCTAssertEqual(
            try decodedHeader(request, "Actions"),
            "http, \"Don’t Allow\", http://127.0.0.1:47813/v1/prompts/ab12/buttons/0, method=POST, "
                + "headers.Authorization=\"Bearer secret\", clear=true; "
                + "http, \"Allow\", https://ntfy.example/reply, method=POST, body=\"press ab12 1\", clear=true"
        )
        XCTAssertEqual(try decodedHeader(request, "Title"), alert.title)
        // Headers cannot hold line breaks; ntfy restores them from a literal \n.
        XCTAssertEqual(try decodedHeader(request, "Message"), #"Reason.\nFrom UserNotificationCenter."#)
    }

    func testNtfyAlertWithoutImageSendsTextAsTheBody() {
        let channel = NtfyAlertChannel(server: URL(string: "https://ntfy.example")!, topic: "topic")
        let request = channel.request(for: WatchAlert(title: "Pressed", message: "Question?", imagePNG: nil, actions: []))

        XCTAssertEqual(request.httpBody, Data("Question?".utf8))
        XCTAssertNil(request.value(forHTTPHeaderField: "Actions"))
        XCTAssertNil(request.value(forHTTPHeaderField: "Filename"))
    }

    func testReplyStreamIgnoresEverythingButMessages() {
        XCTAssertNil(NtfyReplyListener.message(fromLine: #"{"id":"a","event":"open","topic":"t"}"#))
        XCTAssertNil(NtfyReplyListener.message(fromLine: #"{"id":"b","event":"keepalive","topic":"t"}"#))
        XCTAssertNil(NtfyReplyListener.message(fromLine: "not json"))

        let message = NtfyReplyListener.message(fromLine: #"{"id":"c","event":"message","message":"press ab12 1"}"#)
        XCTAssertEqual(message?.id, "c")
        XCTAssertEqual(message.flatMap { WatchPressCommand(replyBody: $0.text) }, WatchPressCommand(promptID: "ab12", buttonIndex: 1))
    }

    /// ntfy decodes RFC 2047 header values; undo it the same way to check content.
    private func decodedHeader(_ request: URLRequest, _ name: String) throws -> String {
        let value = try XCTUnwrap(request.value(forHTTPHeaderField: name))
        guard value.hasPrefix("=?UTF-8?B?"), value.hasSuffix("?=") else { return value }
        let base64 = String(value.dropFirst("=?UTF-8?B?".count).dropLast(2))
        return String(decoding: try XCTUnwrap(Data(base64Encoded: base64)), as: UTF8.self)
    }
}

/// Stands in for the Keychain: storage that preferences cannot reach.
private final class FakeProtectedStorage: WatchProtectedStorage {
    var stored: WatchProtectedSettings?
    var loadFails = false
    let isProtected = true

    func load() throws -> WatchProtectedSettings {
        if loadFails {
            throw CocoaError(.fileReadUnknown)
        }
        return stored ?? WatchProtectedSettings()
    }

    func save(_ settings: WatchProtectedSettings) {
        stored = settings
    }
}

private final class SilentDiagnostics: DiagnosticsLogSink {
    func log(_ category: String, _ message: String) {}
}
