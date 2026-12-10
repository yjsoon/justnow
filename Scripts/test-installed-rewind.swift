// Run with `swift Scripts/test-installed-rewind.swift --disposable-vm`.
// See Docs/local-development.md for permission and isolation prerequisites.
import AppKit
import Carbon.HIToolbox
import Security

struct SmokeFailure: Error, CustomStringConvertible {
    let description: String
    init(_ message: String) { description = message }
}

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

// Only inspect JustNow's windows, never another app's content or the history database.
func contains(_ element: AXUIElement, _ predicate: (AXUIElement) -> Bool) -> Bool {
    if predicate(element) { return true }
    let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    return children.contains { contains($0, predicate) }
}

// Press and release modifier keys like a keyboard. Setting flags on the main key
// alone leaves ⌘/⌥ held in the HID state, so later keys arrive as shortcuts.
func key(_ code: Int, _ flags: CGEventFlags = []) throws {
    func post(_ code: Int, _ down: Bool, _ flags: CGEventFlags) throws {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: down) else {
            throw SmokeFailure("Could not create keyboard event.")
        }
        event.flags = flags
        event.post(tap: .cghidEventTap)
        usleep(20_000)
    }
    let modifiers = [(kVK_Command, CGEventFlags.maskCommand), (kVK_Option, .maskAlternate)]
        .filter { flags.contains($0.1) }
    var held: CGEventFlags = []
    for (modifier, flag) in modifiers { held.insert(flag); try post(modifier, true, held) }
    try post(code, true, held)
    try post(code, false, held)
    for (modifier, flag) in modifiers.reversed() { held.remove(flag); try post(modifier, false, held) }
}

func center(of element: AXUIElement) -> CGPoint? {
    guard let posValue = attribute(element, kAXPositionAttribute),
          let sizeValue = attribute(element, kAXSizeAttribute) else { return nil }
    var origin = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(posValue as! AXValue, .cgPoint, &origin),
          AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else { return nil }
    return CGPoint(x: origin.x + size.width / 2, y: origin.y + size.height / 2)
}

func click(_ point: CGPoint) throws {
    for (type, delay) in [(CGEventType.mouseMoved, 50_000 as useconds_t),
                          (.leftMouseDown, 50_000),
                          (.leftMouseUp, 80_000)] {
        guard let event = CGEvent(mouseEventSource: nil, mouseType: type,
                                  mouseCursorPosition: point, mouseButton: .left) else {
            throw SmokeFailure("Could not create mouse event.")
        }
        event.post(tap: .cghidEventTap)
        usleep(delay)
    }
}

func findElement(_ element: AXUIElement, _ predicate: (AXUIElement) -> Bool) -> AXUIElement? {
    if predicate(element) { return element }
    let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
    for child in children {
        if let match = findElement(child, predicate) { return match }
    }
    return nil
}

func verifyRunningAppCode(_ app: NSRunningApplication, expectedCDHashHex hex: String) throws {
    var code: SecCode?
    var sameCode: SecRequirement?
    guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: app.processIdentifier] as CFDictionary,
                                         [], &code) == errSecSuccess, let code,
          SecRequirementCreateWithString("cdhash H\"\(hex)\"" as CFString, [], &sameCode) == errSecSuccess,
          let sameCode, SecCodeCheckValidity(code, [], sameCode) == errSecSuccess else {
        throw SmokeFailure("The running JustNow isn't the build in /Applications. Quit and relaunch it.")
    }
}

func verifyPrivacy(markers: [Int]) throws {
    let home = FileManager.default.homeDirectoryForCurrentUser
    let storageURL = home.appendingPathComponent("Library/Application Support/JustNow", isDirectory: true)
    var isDir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: storageURL.path, isDirectory: &isDir), isDir.boolValue else {
        throw SmokeFailure("Expected storage directory at ~/Library/Application Support/JustNow.")
    }
    let attrs = try FileManager.default.attributesOfItem(atPath: storageURL.path)
    guard let perms = attrs[.posixPermissions] as? NSNumber, (perms.uint16Value & 0o777) == 0o700 else {
        throw SmokeFailure("Storage directory permissions are not owner-only 0700.")
    }
    let resourceValues = try storageURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
    guard resourceValues.isExcludedFromBackup == true else {
        throw SmokeFailure("Storage directory is not excluded from Time Machine backups.")
    }

    let logsDir = home.appendingPathComponent("Library/Logs/JustNow", isDirectory: true)
    let logURL = logsDir.appendingPathComponent("diagnostics.log")
    guard FileManager.default.fileExists(atPath: logURL.path) else {
        throw SmokeFailure("Expected diagnostics.log at ~/Library/Logs/JustNow/diagnostics.log.")
    }
    let rotatedURL = logsDir.appendingPathComponent("diagnostics.log.1")
    for url in [logURL, rotatedURL] where FileManager.default.fileExists(atPath: url.path) {
        let contents = try String(contentsOf: url, encoding: .utf8)
        for marker in markers where contents.contains(String(marker)) {
            throw SmokeFailure("Synthetic marker leaked into \(url.lastPathComponent).")
        }
    }
}

final class LaunchResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var app: NSRunningApplication?
    private var error: Error?

    func store(app: NSRunningApplication?, error: Error?) {
        lock.lock()
        self.app = app
        self.error = error
        lock.unlock()
    }

    func snapshot() -> (app: NSRunningApplication?, error: Error?) {
        lock.lock()
        defer { lock.unlock() }
        return (app, error)
    }
}

func run() throws {
    var virtualized: Int32 = 0
    var size = MemoryLayout.size(ofValue: virtualized)
    let arguments = Array(CommandLine.arguments.dropFirst())
    guard arguments.first == "--disposable-vm",
          arguments.count == 1 || (arguments.count == 3 && arguments[1] == "--expect-version"),
          sysctlbyname("kern.hv_vmm_present", &virtualized, &size, nil, 0) == 0, virtualized == 1 else {
        throw SmokeFailure("Usage: --disposable-vm [--expect-version X.Y.Z] on an isolated macOS VM with only synthetic content.")
    }
    guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
        throw SmokeFailure("Grant Accessibility to the driver’s terminal in the disposable VM, then retry.")
    }
    let installed = NSRunningApplication.runningApplications(withBundleIdentifier: "sg.tk.JustNow")
    guard installed.count == 1, var app = installed.first, app.bundleURL?.path == "/Applications/JustNow.app" else {
        throw SmokeFailure("Start the signed /Applications/JustNow.app in the disposable VM first.")
    }
    // Read the installed bundle's signed identity, then require the running process to carry the
    // same CDHash, so a bundle replaced without relaunching can't vouch for the old process.
    var staticCode: SecStaticCode?
    var signing: CFDictionary?
    guard SecStaticCodeCreateWithPath(app.bundleURL! as CFURL, [], &staticCode) == errSecSuccess, let staticCode,
          SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation),
                                        &signing) == errSecSuccess,
          let signing = signing as? [String: Any],
          let info = signing[kSecCodeInfoPList as String] as? [String: Any],
          let cdhash = signing[kSecCodeInfoUnique as String] as? Data else {
        throw SmokeFailure("Could not read the installed JustNow code signature.")
    }
    let hex = cdhash.map { String(format: "%02x", $0) }.joined()
    try verifyRunningAppCode(app, expectedCDHashHex: hex)
    let version = info["CFBundleShortVersionString"] as? String ?? "?"
    let team = signing[kSecCodeInfoTeamIdentifier as String] as? String ?? "none (ad-hoc)"
    print("Testing JustNow \(version) (\(info["CFBundleVersion"] as? String ?? "?")), team \(team), CDHash \(hex)")
    if arguments.count == 3, version != arguments[2] {
        throw SmokeFailure("Expected JustNow \(arguments[2]) but the running app is \(version).")
    }
    var ax = AXUIElementCreateApplication(app.processIdentifier)
    func windows() throws -> [AXUIElement] {
        guard !app.isTerminated, let windows = attribute(ax, kAXWindowsAttribute) as? [AXUIElement] else {
            throw SmokeFailure("Lost access to the running JustNow app.")
        }
        return windows
    }
    guard try windows().isEmpty else {
        throw SmokeFailure("Finish Screen Recording permission setup and close JustNow windows before running.")
    }
    guard NSScreen.screens.count == 1, let screen = NSScreen.main else {
        throw SmokeFailure("Requires one unlocked display in the disposable VM.")
    }

    let fixture = NSApplication.shared
    fixture.setActivationPolicy(.regular)
    fixture.finishLaunching()
    let window = NSWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
    let label = NSTextField(labelWithString: "")
    label.font = .monospacedDigitSystemFont(ofSize: 64, weight: .bold)
    label.alignment = .center
    window.contentView?.addSubview(label)
    defer { window.orderOut(nil) }

    func pump(until deadline: Date) {
        while Date() < deadline, let event = fixture.nextEvent(matching: .any, until: deadline,
                                                              inMode: .default, dequeue: true) {
            fixture.sendEvent(event)
        }
    }
    func wait(_ message: String, seconds: TimeInterval = 10, until ready: () throws -> Bool) throws {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        repeat {
            if try ready() { return }
            pump(until: Date(timeIntervalSinceNow: 0.15))
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw SmokeFailure(message)
    }
    func shows(_ predicate: (AXUIElement) -> Bool) throws -> Bool {
        try windows().contains { contains($0, predicate) }
    }
    func hasOpenSearchButton() throws -> Bool {
        try shows { element in
            attribute(element, kAXRoleAttribute) as? String == kAXButtonRole &&
                [kAXTitleAttribute, kAXDescriptionAttribute].contains { attribute(element, $0) as? String == "Open search" }
        }
    }
    func overlayKey(_ code: Int, _ flags: CGEventFlags = []) throws {
        guard app.isActive, try !windows().isEmpty else { throw SmokeFailure("JustNow lost overlay focus.") }
        try key(code, flags)
    }
    func search(_ number: Int) throws {
        let digits = [kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4,
                      kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
        try overlayKey(kVK_ANSI_A, .maskCommand)
        for digit in String(number) { try overlayKey(digits[digit.wholeNumberValue!]) }
        try wait("Search field did not receive the query.") {
            try shows { attribute($0, kAXRoleAttribute) as? String == kAXTextFieldRole &&
                attribute($0, kAXValueAttribute) as? String == String(number) }
        }
        // Let the 220ms search debounce settle so any intermediate prefix hit is superseded.
        pump(until: Date(timeIntervalSinceNow: 0.45))
    }
    func hasSearchHits(for marker: Int) throws -> Bool {
        let fieldMatches = try shows {
            attribute($0, kAXRoleAttribute) as? String == kAXTextFieldRole &&
                attribute($0, kAXValueAttribute) as? String == String(marker)
        }
        guard fieldMatches else { return false }
        let isStillSearching = try shows {
            attribute($0, kAXRoleAttribute) as? String == kAXStaticTextRole &&
                attribute($0, kAXValueAttribute) as? String == "Searching…"
        }
        guard !isStillSearching else { return false }
        return try shows { element in
            guard attribute(element, kAXRoleAttribute) as? String == kAXStaticTextRole,
                  let value = attribute(element, kAXValueAttribute) as? String else { return false }
            return value.range(of: #"^[1-9][0-9]* found\b"#, options: .regularExpression) != nil
        }
    }
    func clearResultsWithAbsentMarker(_ markers: inout [Int]) throws {
        let absent = Int.random(in: 710_000_000..<799_999_999)
        markers.append(absent)
        try search(absent)
        try wait("Absent marker did not produce No matches found.") {
            try shows { attribute($0, kAXValueAttribute) as? String == "No matches found" }
        }
    }
    func openOverlayAndFocusSearch() throws {
        try key(kVK_ANSI_J, [.maskCommand, .maskAlternate])
        try wait("Global ⌘⌥J did not open rewind.") { try app.isActive && hasOpenSearchButton() }
        if try shows({ attribute($0, kAXValueAttribute) as? String == "No frames captured yet" }) {
            throw SmokeFailure("Rewind opened but has no frames. Check Screen Recording and Capture: Active.")
        }
        try overlayKey(kVK_ANSI_Slash)
        try wait("Slash opened search but did not focus its field.") {
            try shows { attribute($0, kAXRoleAttribute) as? String == kAXTextFieldRole &&
                attribute($0, kAXFocusedAttribute) as? Bool == true }
        }
    }
    func dismissSearchAndOverlay() throws {
        try overlayKey(kVK_Escape)
        try wait("Escape did not close search.", until: hasOpenSearchButton)
        try overlayKey(kVK_Escape)
        try wait("Escape did not dismiss rewind.") { try windows().isEmpty }
    }
    func showMarker(_ marker: Int, background: NSColor, text: NSColor, yRatio: CGFloat, seconds: TimeInterval) throws {
        label.stringValue = "Rewind \(marker)"
        window.backgroundColor = background
        label.textColor = text
        label.sizeToFit()
        label.setFrameOrigin(NSPoint(x: (screen.frame.width - label.frame.width) / 2,
                                     y: screen.frame.height * yRatio))
        fixture.activate(ignoringOtherApps: true)
        window.orderFrontRegardless()
        window.display()
        try wait("Fixture did not become active.") { fixture.isActive }
        pump(until: Date(timeIntervalSinceNow: seconds))
    }
    func statusExtrasMenuBar() throws -> AXUIElement {
        guard !app.isTerminated, let raw = attribute(ax, "AXExtrasMenuBar") else {
            throw SmokeFailure("Could not access JustNow status menu bar.")
        }
        return raw as! AXUIElement
    }
    func statusMenuHasItem(titled title: String) throws -> Bool {
        let extras = try statusExtrasMenuBar()
        return findElement(extras) { attribute($0, kAXTitleAttribute) as? String == title } != nil
    }
    func clickStatusMenuItem(titled title: String) throws {
        window.orderOut(nil)
        // Wait for the menu bar to finish unhiding after a fullscreen overlay dismisses.
        pump(until: Date(timeIntervalSinceNow: 0.6))
        let extras = try statusExtrasMenuBar()
        guard let barItem = (attribute(extras, kAXChildrenAttribute) as? [AXUIElement])?.first,
              let barPoint = center(of: barItem) else {
            throw SmokeFailure("Could not locate JustNow status bar icon.")
        }
        try click(barPoint)
        pump(until: Date(timeIntervalSinceNow: 0.35))
        var targetPoint: CGPoint?
        try wait("Status menu did not expose \(title).") {
            guard let menuItem = findElement(extras, { attribute($0, kAXTitleAttribute) as? String == title }),
                  let pt = center(of: menuItem), pt.y > 24 else { return false }
            targetPoint = pt
            return true
        }
        try click(targetPoint!)
    }

    var allMarkers: [Int] = []

    for phase in 1...2 {
        // Disjoint ranges: neither the first capture nor a previous query can supply phase two.
        let marker = phase * 100_000_000 + Int.random(in: 10_000_000..<99_999_999)
        let absent = Int.random(in: 710_000_000..<799_999_999)
        allMarkers.append(contentsOf: [marker, absent])
        // Leave the marker visible across the normal capture, durable-anchor and OCR cadences.
        try showMarker(marker,
                       background: phase == 1 ? .white : .darkGray,
                       text: phase == 1 ? .black : .white,
                       yRatio: phase == 1 ? 0.6 : 0.35,
                       seconds: 20)
        try openOverlayAndFocusSearch()
        // Start with a never-displayed marker. Neither an old result nor a generic success badge can pass.
        try search(absent)
        try wait("Absent marker did not produce No matches found.") {
            try shows { attribute($0, kAXValueAttribute) as? String == "No matches found" }
        }
        try search(marker)
        try wait("Phase \(phase): captured marker was not found.", seconds: 45) {
            try hasSearchHits(for: marker)
        }
        try dismissSearchAndOverlay()
        print("PASS phase \(phase): capture → global shortcut → search miss and hit → dismiss")
    }

    // Privacy check: owner-only storage, Time Machine exclusion, and no markers in diagnostics.log.
    try verifyPrivacy(markers: allMarkers)
    print("PASS privacy: 0700 storage, Time Machine excluded, no markers in diagnostics.log")

    // Pause / resume check: paused marker must NOT be captured; resumed marker MUST be captured.
    try clickStatusMenuItem(titled: "Pause Recording")
    try wait("Pause Recording did not switch menu to Resume Recording / Capture: Paused (User).") {
        try statusMenuHasItem(titled: "Resume Recording") && statusMenuHasItem(titled: "Capture: Paused (User)")
    }
    let pausedMarker = 300_000_000 + Int.random(in: 10_000_000..<99_999_999)
    allMarkers.append(pausedMarker)
    try showMarker(pausedMarker, background: .systemIndigo, text: .white, yRatio: 0.5, seconds: 15)
    try openOverlayAndFocusSearch()
    try search(pausedMarker)
    try wait("Paused marker should not have been captured.") {
        try shows { attribute($0, kAXValueAttribute) as? String == "No matches found" }
    }
    try dismissSearchAndOverlay()

    try clickStatusMenuItem(titled: "Resume Recording")
    try wait("Resume Recording did not restore Pause Recording / Capture: Active.", seconds: 15) {
        try statusMenuHasItem(titled: "Pause Recording") && statusMenuHasItem(titled: "Capture: Active")
    }
    let resumedMarker = 400_000_000 + Int.random(in: 10_000_000..<99_999_999)
    allMarkers.append(resumedMarker)
    try showMarker(resumedMarker, background: .systemTeal, text: .black, yRatio: 0.45, seconds: 20)
    try openOverlayAndFocusSearch()
    try clearResultsWithAbsentMarker(&allMarkers)
    try search(resumedMarker)
    try wait("Resumed marker was not captured after resuming.", seconds: 45) {
        try hasSearchHits(for: resumedMarker)
    }
    try dismissSearchAndOverlay()
    print("PASS pause/resume: paused marker absent, resumed marker captured and found")

    // Graceful quit + relaunch durability check: pre-quit marker must survive restart.
    window.orderOut(nil)
    let oldPID = app.processIdentifier
    guard app.terminate() else {
        throw SmokeFailure("Failed to request graceful quit of JustNow.")
    }
    try wait("JustNow did not exit gracefully.", seconds: 15) { app.isTerminated }

    let launchConfig = NSWorkspace.OpenConfiguration()
    let launchResult = LaunchResultBox()
    var relaunchedApp: NSRunningApplication?
    let appURL = URL(fileURLWithPath: "/Applications/JustNow.app")
    NSWorkspace.shared.openApplication(at: appURL, configuration: launchConfig) { running, error in
        launchResult.store(app: running, error: error)
    }
    try wait("JustNow did not relaunch from /Applications.", seconds: 15) {
        let (callbackApp, callbackError) = launchResult.snapshot()
        if let callbackError { throw SmokeFailure("Relaunch failed: \(callbackError)") }
        if let running = callbackApp, !running.isTerminated, running.processIdentifier != oldPID {
            relaunchedApp = running
            return true
        }
        let candidates = NSRunningApplication.runningApplications(withBundleIdentifier: "sg.tk.JustNow")
            .filter { $0.bundleURL?.path == "/Applications/JustNow.app" && $0.processIdentifier != oldPID }
        if let first = candidates.first {
            relaunchedApp = first
            return true
        }
        return false
    }
    app = relaunchedApp!
    try verifyRunningAppCode(app, expectedCDHashHex: hex)
    ax = AXUIElementCreateApplication(app.processIdentifier)
    try wait("Relaunched JustNow did not become Capture: Active.", seconds: 20) {
        (try? statusMenuHasItem(titled: "Capture: Active")) == true && (try? windows().isEmpty) == true
    }
    try openOverlayAndFocusSearch()
    try clearResultsWithAbsentMarker(&allMarkers)
    try search(resumedMarker)
    try wait("Pre-quit marker did not survive graceful quit and relaunch.", seconds: 25) {
        try hasSearchHits(for: resumedMarker)
    }
    try dismissSearchAndOverlay()
    try verifyPrivacy(markers: allMarkers)
    print("PASS relaunch durability: pre-quit marker survived graceful quit and relaunch")
}

do { try run() } catch {
    FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8))
    exit(1)
}
