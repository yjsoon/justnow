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
    guard installed.count == 1, let app = installed.first, app.bundleURL?.path == "/Applications/JustNow.app" else {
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
    var code: SecCode?
    var sameCode: SecRequirement?
    guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: app.processIdentifier] as CFDictionary,
                                         [], &code) == errSecSuccess, let code,
          SecRequirementCreateWithString("cdhash H\"\(hex)\"" as CFString, [], &sameCode) == errSecSuccess,
          let sameCode, SecCodeCheckValidity(code, [], sameCode) == errSecSuccess else {
        throw SmokeFailure("The running JustNow isn't the build in /Applications. Quit and relaunch it.")
    }
    let version = info["CFBundleShortVersionString"] as? String ?? "?"
    let team = signing[kSecCodeInfoTeamIdentifier as String] as? String ?? "none (ad-hoc)"
    print("Testing JustNow \(version) (\(info["CFBundleVersion"] as? String ?? "?")), team \(team), CDHash \(hex)")
    if arguments.count == 3, version != arguments[2] {
        throw SmokeFailure("Expected JustNow \(arguments[2]) but the running app is \(version).")
    }
    let ax = AXUIElementCreateApplication(app.processIdentifier)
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
    }

    for phase in 1...2 {
        // Disjoint ranges: neither the first capture nor a previous query can supply phase two.
        let marker = phase * 100_000_000 + Int.random(in: 10_000_000..<99_999_999)
        label.stringValue = "Rewind \(marker)"
        window.backgroundColor = phase == 1 ? .white : .darkGray
        label.textColor = phase == 1 ? .black : .white
        label.sizeToFit()
        label.setFrameOrigin(NSPoint(x: (screen.frame.width - label.frame.width) / 2,
                                     y: screen.frame.height * (phase == 1 ? 0.6 : 0.35)))
        fixture.activate(ignoringOtherApps: true)
        window.orderFrontRegardless()
        window.display()
        try wait("Fixture did not become active.") { fixture.isActive }
        // Leave the marker visible across the normal capture, durable-anchor and OCR cadences.
        pump(until: Date(timeIntervalSinceNow: 20))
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
        // Start with a never-displayed marker. Neither an old result nor a generic success badge can pass.
        try search(Int.random(in: 710_000_000..<799_999_999))
        try wait("Absent marker did not produce No matches found.") {
            try shows { attribute($0, kAXValueAttribute) as? String == "No matches found" }
        }
        try search(marker)
        try wait("Phase \(phase): captured marker was not found.", seconds: 45) {
            try shows { element in
                guard attribute(element, kAXRoleAttribute) as? String == kAXStaticTextRole,
                      let value = attribute(element, kAXValueAttribute) as? String else { return false }
                return value.range(of: #"^[1-9][0-9]* found\b"#, options: .regularExpression) != nil
            }
        }
        try overlayKey(kVK_Escape)
        try wait("Escape did not close search.", until: hasOpenSearchButton)
        try overlayKey(kVK_Escape)
        try wait("Escape did not dismiss rewind.") { try windows().isEmpty }
        print("PASS phase \(phase): capture → global shortcut → search miss and hit → dismiss")
    }
}

do { try run() } catch {
    FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8))
    exit(1)
}
