import AppKit
import ApplicationServices
import Foundation

// MARK: - Configuration & Logging

struct Config {
    static let version = "1.0.0"
    static let targetBundleID = "com.meta.endo"
    static let targetLabels: Set<String> = [
        "Always allow this site",
        "Always allow for this scheduled task",
    ]
    static let dropdownLabel = "More allow options"
    static let approvalsTabLabel = "Approvals"
    static let needsApprovalBadge = "Needs approval"
    static let pollInterval: TimeInterval = 1.5
    static let observerDebounce: TimeInterval = 0.25
    static let maxClicksPerPass = 20
    static let maxDepth = 45
    static let dropdownPollTimeout: TimeInterval = 0.8
    static let dropdownPollStep: TimeInterval = 0.05
    static let postClickDelay: TimeInterval = 0.25
    static let tabToggleCooldown: TimeInterval = 5.0
    static let stuckCardThreshold = 3
    static let stuckCardCooldown: TimeInterval = 15.0
    static let unknownLogCooldown: TimeInterval = 300.0
    static let maxLogBytes: UInt64 = 5 * 1024 * 1024 // 5 MB

    static var stateDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/state/muse-auto-approver", isDirectory: true)
    }
    static var auditLogURL: URL { stateDir.appendingPathComponent("approvals.log") }
    static var daemonLogURL: URL { stateDir.appendingPathComponent("daemon.log") }
    static var pauseFileURL: URL { stateDir.appendingPathComponent("PAUSE") }
    static var allowedHostsURL: URL { stateDir.appendingPathComponent("allowed-hosts.txt") }

    static func matchesTargetLabel(_ text: String) -> Bool {
        targetLabels.contains(text)
    }

    /// Optional substring host/context allowlist loaded from `allowed-hosts.txt` (one entry per line, `#` comments ignored).
    /// Returns `nil` when the file is absent or has no active entries (meaning all exact-label prompts are allowed).
    static func loadAllowedHostFilters() -> [String]? {
        guard let raw = try? String(contentsOf: allowedHostsURL, encoding: .utf8) else {
            return nil
        }
        let entries = raw
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        return entries.isEmpty ? nil : entries
    }

    static func matchesAllowedHost(context: String, filters: [String]?) -> Bool {
        guard let filters else { return true }
        let lower = context.lowercased()
        return filters.contains { lower.contains($0.lowercased()) }
    }
}

final class Logger {
    private let iso = ISO8601DateFormatter()
    private let fm = FileManager.default

    init() {
        try? fm.createDirectory(
            at: Config.stateDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    private func timestamp() -> String {
        iso.string(from: Date())
    }

    private func sanitize(_ msg: String) -> String {
        msg.replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }

    @discardableResult
    func rotateIfNeeded(url: URL) -> Bool {
        guard let attrs = try? fm.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? UInt64,
              size >= Config.maxLogBytes
        else { return false }
        let backup = URL(fileURLWithPath: url.path + ".1")
        try? fm.removeItem(at: backup)
        return (try? fm.moveItem(at: url, to: backup)) != nil
    }

    /// Rotates daemon.log if it exceeds `maxLogBytes` and reopens stdout/stderr onto the
    /// fresh file so launchd's inherited descriptors do not keep writing to `daemon.log.1`.
    func rotateDaemonLogIfNeeded() {
        fflush(stdout)
        fflush(stderr)
        guard rotateIfNeeded(url: Config.daemonLogURL) else { return }
        let path = Config.daemonLogURL.path
        if !fm.fileExists(atPath: path) {
            fm.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        _ = freopen(path, "a", stdout)
        _ = freopen(path, "a", stderr)
    }

    func info(_ msg: String) {
        let line = "[\(timestamp())] \(sanitize(msg))"
        print(line)
        fflush(stdout)
    }

    func audit(_ msg: String) {
        let clean = sanitize(msg)
        let line = "[\(timestamp())] \(clean)\n"
        print(line, terminator: "")
        fflush(stdout)

        rotateIfNeeded(url: Config.auditLogURL)
        guard let data = line.data(using: .utf8) else { return }

        if fm.fileExists(atPath: Config.auditLogURL.path) {
            if let fh = try? FileHandle(forWritingTo: Config.auditLogURL) {
                defer { try? fh.close() }
                _ = try? fh.seekToEnd()
                try? fh.write(contentsOf: data)
            }
        } else {
            fm.createFile(
                atPath: Config.auditLogURL.path,
                contents: data,
                attributes: [.posixPermissions: 0o600]
            )
        }
    }
}

// MARK: - AX Helpers

func axAttr(_ el: AXUIElement, _ name: String) -> AnyObject? {
    var val: AnyObject?
    return AXUIElementCopyAttributeValue(el, name as CFString, &val) == .success ? val : nil
}

func axString(_ el: AXUIElement, _ name: String) -> String {
    axAttr(el, name) as? String ?? ""
}

func axInt(_ el: AXUIElement, _ name: String) -> Int? {
    if let n = axAttr(el, name) as? NSNumber {
        return n.intValue
    }
    return nil
}

func axChildren(_ el: AXUIElement) -> [AXUIElement] {
    axAttr(el, kAXChildrenAttribute) as? [AXUIElement] ?? []
}

@discardableResult
func axPress(_ el: AXUIElement) -> AXError {
    AXUIElementPerformAction(el, kAXPressAction as CFString)
}

func postKey(_ keyCode: CGKeyCode, to pid: pid_t) {
    guard let down = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true),
          let up = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: false)
    else { return }
    down.postToPid(pid)
    up.postToPid(pid)
}

/// Focuses `target` inside `appEl` and verifies `kAXFocusedUIElementAttribute`
/// actually points to `target` before returning true. This prevents synthetic
/// key events from landing in an unrelated input (e.g. a chat composer).
func focusAndVerify(_ target: AXUIElement, in appEl: AXUIElement) -> Bool {
    guard AXUIElementSetAttributeValue(target, kAXFocusedAttribute as CFString, kCFBooleanTrue) == .success else {
        return false
    }
    Thread.sleep(forTimeInterval: 0.06)
    if let focused = axAttr(appEl, kAXFocusedUIElementAttribute) {
        return CFEqual(focused, target)
    }
    // Fallback check on the element itself if app-level focused element is unavailable
    return (axInt(target, kAXFocusedAttribute) ?? 0) != 0
}

func openRadixDropdown(_ el: AXUIElement, in appEl: AXUIElement, pid: pid_t) -> Bool {
    if focusAndVerify(el, in: appEl) {
        postKey(36, to: pid) // Return opens Radix DropdownMenuTrigger in WKWebView without raising the window
        return true
    }
    return false
}

func firstStaticText(in el: AXUIElement, depth: Int = 0) -> String? {
    if depth > 8 { return nil }
    let role = axString(el, kAXRoleAttribute)
    if role == kAXStaticTextRole as String {
        let v = axString(el, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
        if !v.isEmpty { return v }
    }
    for c in axChildren(el) {
        if let found = firstStaticText(in: c, depth: depth + 1) {
            return found
        }
    }
    return nil
}

struct FoundTarget {
    enum Kind {
        case directAlwaysAllow
        case moreAllowOptionsDropdown
    }
    let kind: Kind
    let element: AXUIElement
    let label: String
    let context: String
}

struct ScanResult {
    var directButtons: [FoundTarget] = []
    var dropdownButtons: [FoundTarget] = []
    var unknownAlwaysAllowLabels: [String] = []
    var hasNeedsApprovalBadge = false
    var approvalsTab: AXUIElement?
    var approvalsTabChecked = false
}

func scanElement(
    _ el: AXUIElement,
    approvalContext: String? = nil,
    depth: Int = 0,
    result: inout ScanResult
) {
    if depth > Config.maxDepth { return }

    let role = axString(el, kAXRoleAttribute)
    let title = axString(el, kAXTitleAttribute)
    let desc = axString(el, kAXDescriptionAttribute)
    let val = axString(el, kAXValueAttribute)

    var nextContext = approvalContext
    if role == kAXGroupRole as String && (title.hasPrefix("Approval request") || desc.hasPrefix("Approval request")) {
        nextContext = firstStaticText(in: el) ?? title
    }

    if role == kAXButtonRole as String || role == kAXMenuItemRole as String {
        let matchedLabel: String? = Config.matchesTargetLabel(title) ? title :
            (Config.matchesTargetLabel(desc) ? desc : nil)
        if let label = matchedLabel {
            result.directButtons.append(
                FoundTarget(
                    kind: .directAlwaysAllow,
                    element: el,
                    label: label,
                    context: nextContext ?? "direct/menu"
                )
            )
        } else if title.hasPrefix("Always allow") {
            result.unknownAlwaysAllowLabels.append(title)
        } else if desc.hasPrefix("Always allow") {
            result.unknownAlwaysAllowLabels.append(desc)
        }
    } else if role == kAXPopUpButtonRole as String &&
        (title == Config.dropdownLabel || desc == Config.dropdownLabel) {
        result.dropdownButtons.append(
            FoundTarget(
                kind: .moreAllowOptionsDropdown,
                element: el,
                label: Config.dropdownLabel,
                context: nextContext ?? "approvals panel"
            )
        )
    } else if role == kAXCheckBoxRole as String &&
        (title == Config.approvalsTabLabel || desc == Config.approvalsTabLabel) {
        result.approvalsTab = el
        result.approvalsTabChecked = (axInt(el, kAXValueAttribute) ?? 0) != 0
    } else if role == kAXStaticTextRole as String && val == Config.needsApprovalBadge {
        result.hasNeedsApprovalBadge = true
    }

    for child in axChildren(el) {
        scanElement(child, approvalContext: nextContext, depth: depth + 1, result: &result)
    }
}

/// Finds an allowlisted Radix dropdown menu item (`AXMenuItem` only) so a backed-off
/// direct `AXButton` elsewhere in the window cannot be matched as a dropdown option.
func findDropdownAlwaysAllow(in root: AXUIElement, depth: Int = 0) -> (AXUIElement, String)? {
    if depth > Config.maxDepth { return nil }
    let role = axString(root, kAXRoleAttribute)
    if role == kAXMenuItemRole as String {
        let title = axString(root, kAXTitleAttribute)
        let desc = axString(root, kAXDescriptionAttribute)
        if Config.matchesTargetLabel(title) {
            return (root, title)
        }
        if Config.matchesTargetLabel(desc) {
            return (root, desc)
        }
    }
    for child in axChildren(root) {
        if let found = findDropdownAlwaysAllow(in: child, depth: depth + 1) {
            return found
        }
    }
    return nil
}

// MARK: - Approver Engine

enum PassOutcome {
    case completed(clicks: Int)
    case notTrusted
    case appNotRunning
    case paused
}

final class MuseAutoApprover: @unchecked Sendable {
    let logger = Logger()
    let dryRun: Bool
    let observeApp: Bool
    private var lastTabToggle: Date = .distantPast
    private var lastTrustWarning: Date = .distantPast
    private var lastPrune: Date = .distantPast
    private var stuckCounts: [String: Int] = [:]
    private var backoffUntil: [String: Date] = [:]
    private var unknownLabelLastLogged: [String: Date] = [:]
    private var observer: AXObserver?
    private var observedPID: pid_t = 0
    private var observedAppElement: AXUIElement?
    private var isProcessing = false
    private var needsRescan = false
    private var observerPassScheduled = false
    private var signalSources: [DispatchSourceSignal] = []

    private static let observedNotifications: [String] = [
        kAXCreatedNotification,
        kAXLayoutChangedNotification,
        kAXTitleChangedNotification,
        kAXFocusedWindowChangedNotification,
    ]

    init(dryRun: Bool, observeApp: Bool = false) {
        self.dryRun = dryRun
        self.observeApp = observeApp
    }

    private func isPaused() -> Bool {
        FileManager.default.fileExists(atPath: Config.pauseFileURL.path)
    }

    private func museApp() -> NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first {
            $0.bundleIdentifier == Config.targetBundleID
        }
    }

    private func pruneStateIfNeeded() {
        let now = Date()
        guard now.timeIntervalSince(lastPrune) > 60 else { return }
        lastPrune = now
        for (key, until) in backoffUntil where now >= until {
            backoffUntil.removeValue(forKey: key)
            stuckCounts.removeValue(forKey: key)
        }
        if stuckCounts.count > 200 {
            stuckCounts.removeAll()
        }
        for (label, loggedAt) in unknownLabelLastLogged where now.timeIntervalSince(loggedAt) > Config.unknownLogCooldown {
            unknownLabelLastLogged.removeValue(forKey: label)
        }
    }

    private func logUnrecognizedLabelIfNeeded(_ label: String) {
        let now = Date()
        if let last = unknownLabelLastLogged[label], now.timeIntervalSince(last) < Config.unknownLogCooldown {
            return
        }
        unknownLabelLastLogged[label] = now
        logger.info("Skipping unrecognized label (not in exact allowlist): '\(label)'")
    }

    private func isBackedOff(_ key: String) -> Bool {
        if let until = backoffUntil[key] {
            if Date() < until { return true }
            backoffUntil.removeValue(forKey: key)
            stuckCounts.removeValue(forKey: key)
        }
        return false
    }

    private func recordFailure(key: String) {
        let next = (stuckCounts[key] ?? 0) + 1
        stuckCounts[key] = next
        if next >= Config.stuckCardThreshold {
            backoffUntil[key] = Date().addingTimeInterval(Config.stuckCardCooldown)
            logger.info("Backing off \(Int(Config.stuckCardCooldown))s for stuck prompt: \(key)")
        }
    }

    private func clearIfResolved(key: String, stillPresent: Bool) {
        if stillPresent {
            recordFailure(key: key)
        } else if !isBackedOff(key) {
            stuckCounts.removeValue(forKey: key)
        }
    }

    @discardableResult
    func runPass() -> PassOutcome {
        if isProcessing {
            needsRescan = true
            return .completed(clicks: 0)
        }
        isProcessing = true
        defer {
            isProcessing = false
            if needsRescan {
                needsRescan = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                    _ = self?.runPass()
                }
            }
        }

        pruneStateIfNeeded()

        if isPaused() {
            return .paused
        }

        if !AXIsProcessTrusted() {
            if Date().timeIntervalSince(lastTrustWarning) > 60 {
                lastTrustWarning = Date()
                logger.info("Accessibility permission not granted yet. Enable MuseAutoApprover in System Settings -> Privacy & Security -> Accessibility.")
            }
            return .notTrusted
        }

        guard let running = museApp() else {
            detachObserver()
            return .appNotRunning
        }

        if observeApp {
            ensureObserver(pid: running.processIdentifier)
        }

        let appEl = AXUIElementCreateApplication(running.processIdentifier)
        guard let windows = axAttr(appEl, kAXWindowsAttribute) as? [AXUIElement], !windows.isEmpty else {
            return .completed(clicks: 0)
        }

        let hostFilters = Config.loadAllowedHostFilters()

        // Dry-run scans all windows and reports every matching candidate without clicking.
        if dryRun {
            var candidates = 0
            for window in windows {
                var scan = ScanResult()
                scanElement(window, result: &scan)
                for target in scan.directButtons {
                    if !Config.matchesAllowedHost(context: target.context, filters: hostFilters) {
                        logger.info("[DRY-RUN] Skipping direct '\(target.label)' (context not in allowed-hosts.txt) | context=\(target.context)")
                        continue
                    }
                    candidates += 1
                    logger.info("[DRY-RUN] Would click direct '\(target.label)' | context=\(target.context)")
                }
                for target in scan.dropdownButtons {
                    if !Config.matchesAllowedHost(context: target.context, filters: hostFilters) {
                        logger.info("[DRY-RUN] Skipping dropdown '\(Config.dropdownLabel)' (context not in allowed-hosts.txt) | context=\(target.context)")
                        continue
                    }
                    candidates += 1
                    logger.info("[DRY-RUN] Would open '\(Config.dropdownLabel)' and click matching target | context=\(target.context)")
                }
                for unknown in scan.unknownAlwaysAllowLabels {
                    logger.info("[DRY-RUN] Skipping unrecognized label: '\(unknown)'")
                }
                if scan.hasNeedsApprovalBadge && !scan.approvalsTabChecked && scan.approvalsTab != nil {
                    logger.info("[DRY-RUN] Would open '\(Config.approvalsTabLabel)' tab ('\(Config.needsApprovalBadge)' badge visible)")
                }
            }
            return .completed(clicks: candidates)
        }

        var clicks = 0

        // Note: each pass runs synchronously on the main RunLoop (bounded by maxClicksPerPass)
        // to serialize AX mutations; needsRescan coalesces any notifications arriving mid-pass.
        while clicks < Config.maxClicksPerPass {
            var actedThisIteration = false

            for window in windows {
                var scan = ScanResult()
                scanElement(window, result: &scan)

                for unknown in scan.unknownAlwaysAllowLabels {
                    logUnrecognizedLabelIfNeeded(unknown)
                }

                // 1. Direct "Always allow..." button (inline chat or already-open dropdown)
                if let target = scan.directButtons.first(where: {
                    !isBackedOff($0.context) && Config.matchesAllowedHost(context: $0.context, filters: hostFilters)
                }) {
                    let err = axPress(target.element)
                    if err == .success {
                        clicks += 1
                        actedThisIteration = true
                        logger.audit("APPROVED (direct, '\(target.label)'): \(target.context)")
                        Thread.sleep(forTimeInterval: Config.postClickDelay)
                        var verify = ScanResult()
                        scanElement(window, result: &verify)
                        let stillPresent = verify.directButtons.contains { $0.context == target.context }
                        clearIfResolved(key: target.context, stillPresent: stillPresent)
                        break
                    } else {
                        logger.info("AXPress failed (\(err.rawValue)) for direct button: \(target.context)")
                        recordFailure(key: target.context)
                    }
                }

                // 2. Dropdown "More allow options" -> exact target menu item
                if let target = scan.dropdownButtons.first(where: {
                    !isBackedOff($0.context) && Config.matchesAllowedHost(context: $0.context, filters: hostFilters)
                }) {
                    let opened = openRadixDropdown(target.element, in: appEl, pid: running.processIdentifier)
                    if !opened {
                        logger.info("Skipping dropdown (could not verify focus on trigger): \(target.context)")
                        recordFailure(key: target.context)
                        continue
                    }

                    let deadline = Date().addingTimeInterval(Config.dropdownPollTimeout)
                    var menuMatch: (AXUIElement, String)?
                    while Date() < deadline {
                        Thread.sleep(forTimeInterval: Config.dropdownPollStep)
                        if let found = findDropdownAlwaysAllow(in: window) {
                            menuMatch = found
                            break
                        }
                    }

                    if let (menuItem, matchedLabel) = menuMatch {
                        var activated = (axPress(menuItem) == .success)
                        Thread.sleep(forTimeInterval: 0.15)
                        // If Radix MenuItem ignored synthetic click, activate via verified focus + Return
                        if !activated || findDropdownAlwaysAllow(in: window) != nil {
                            if focusAndVerify(menuItem, in: appEl) {
                                postKey(36, to: running.processIdentifier)
                                activated = true
                            }
                        }
                        if activated {
                            clicks += 1
                            actedThisIteration = true
                            logger.audit("APPROVED (dropdown, '\(matchedLabel)'): \(target.context)")
                            Thread.sleep(forTimeInterval: Config.postClickDelay)
                            var verify = ScanResult()
                            scanElement(window, result: &verify)
                            let stillPresent = verify.dropdownButtons.contains { $0.context == target.context }
                            clearIfResolved(key: target.context, stillPresent: stillPresent)
                            break
                        } else {
                            logger.info("Failed to activate menu item: \(target.context)")
                            recordFailure(key: target.context)
                        }
                    } else {
                        logger.info("Dropdown opened but no allowlisted item appeared (skipping): \(target.context)")
                        if focusAndVerify(target.element, in: appEl) {
                            postKey(53, to: running.processIdentifier) // Escape to close dropdown safely
                        }
                        recordFailure(key: target.context)
                    }
                }

                // 3. Auto-open hidden Approvals tab if "Needs approval" badge is present
                if !actedThisIteration &&
                    scan.hasNeedsApprovalBadge &&
                    !scan.approvalsTabChecked,
                    let tab = scan.approvalsTab,
                    Date().timeIntervalSince(lastTabToggle) > Config.tabToggleCooldown
                {
                    lastTabToggle = Date()
                    let err = axPress(tab)
                    if err == .success {
                        actedThisIteration = true
                        logger.info("Opened '\(Config.approvalsTabLabel)' tab to inspect pending approvals")
                        Thread.sleep(forTimeInterval: 0.35)
                        break
                    }
                }
            }

            if !actedThisIteration {
                break
            }
        }

        return .completed(clicks: clicks)
    }

    private func scheduleDebouncedPass() {
        if observerPassScheduled { return }
        observerPassScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Config.observerDebounce) { [weak self] in
            guard let self else { return }
            self.observerPassScheduled = false
            _ = self.runPass()
        }
    }

    // MARK: - AXObserver

    private func ensureObserver(pid: pid_t) {
        if observedPID == pid && observer != nil { return }
        detachObserver()

        var obs: AXObserver?
        let callback: AXObserverCallback = { _, _, _, refcon in
            guard let refcon = refcon else { return }
            let approver = Unmanaged<MuseAutoApprover>.fromOpaque(refcon).takeUnretainedValue()
            DispatchQueue.main.async {
                approver.scheduleDebouncedPass()
            }
        }

        guard AXObserverCreate(pid, callback, &obs) == .success, let obs = obs else {
            return
        }

        let appEl = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        for notif in Self.observedNotifications {
            _ = AXObserverAddNotification(obs, appEl, notif as CFString, refcon)
        }

        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        self.observer = obs
        self.observedPID = pid
        self.observedAppElement = appEl
        logger.info("Attached AXObserver to Muse (PID \(pid))")
    }

    func detachObserver() {
        if let obs = observer {
            if let appEl = observedAppElement {
                for notif in Self.observedNotifications {
                    _ = AXObserverRemoveNotification(obs, appEl, notif as CFString)
                }
            }
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .defaultMode)
        }
        observer = nil
        observedAppElement = nil
        observedPID = 0
    }

    private func installSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { [weak self] in
                self?.logger.info("Received signal \(sig); shutting down cleanly")
                self?.detachObserver()
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    func startDaemon() {
        logger.rotateDaemonLogIfNeeded()
        installSignalHandlers()
        logger.info("MuseAutoApprover v\(Config.version) daemon started (poll=\(Config.pollInterval)s, audit=\(Config.auditLogURL.path))")

        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self else { return }
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               app.bundleIdentifier == Config.targetBundleID {
                self.logger.info("Detected Muse launch (PID \(app.processIdentifier))")
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    _ = self?.runPass()
                }
            }
        }
        nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               app.bundleIdentifier == Config.targetBundleID {
                self?.logger.info("Detected Muse termination")
                self?.detachObserver()
            }
        }

        _ = runPass()

        Timer.scheduledTimer(withTimeInterval: Config.pollInterval, repeats: true) { [weak self] _ in
            _ = self?.runPass()
        }

        RunLoop.main.run()
    }
}

// MARK: - CLI Entry Point

func printUsage() {
    print("""
    muse-auto-approver v\(Config.version)
    Usage: muse-auto-approver [--daemon | --once | --dry-run | --version | --help]
      --daemon   Run continuously watching Muse (default)
      --once     Drain currently pending approvals once and exit
      --dry-run  Scan all windows and report what would be clicked without clicking
      --version  Print version and exit
      --help     Show this help message
    Pause file: \(Config.pauseFileURL.path)
    Audit log:  \(Config.auditLogURL.path)
    """)
}

enum RunMode {
    case daemon
    case once
    case dryRun
}

let rawArgs = Array(CommandLine.arguments.dropFirst())
var mode: RunMode = .daemon
var modeSelected = false

for arg in rawArgs {
    switch arg {
    case "-h", "--help":
        printUsage()
        exit(0)
    case "-v", "--version":
        print(Config.version)
        exit(0)
    case "--daemon":
        if modeSelected {
            fputs("Error: specify only one mode (--daemon, --once, or --dry-run)\n", stderr)
            exit(2)
        }
        mode = .daemon
        modeSelected = true
    case "--once":
        if modeSelected {
            fputs("Error: specify only one mode (--daemon, --once, or --dry-run)\n", stderr)
            exit(2)
        }
        mode = .once
        modeSelected = true
    case "--dry-run":
        if modeSelected {
            fputs("Error: specify only one mode (--daemon, --once, or --dry-run)\n", stderr)
            exit(2)
        }
        mode = .dryRun
        modeSelected = true
    default:
        fputs("Error: unknown argument '\(arg)'\n", stderr)
        printUsage()
        exit(2)
    }
}

let approver = MuseAutoApprover(dryRun: mode == .dryRun, observeApp: mode == .daemon)

switch mode {
case .daemon:
    approver.startDaemon()
case .dryRun, .once:
    switch approver.runPass() {
    case .completed(let count):
        if mode == .dryRun {
            print("Dry-run complete (candidates reported: \(count))")
        } else {
            print("Approved \(count) prompt(s)")
        }
        exit(0)
    case .paused:
        print("Paused (\(Config.pauseFileURL.path) exists)")
        exit(0)
    case .notTrusted:
        fputs("Error: Accessibility permission is not granted.\n", stderr)
        fputs("Note: Interactive CLI runs inherit your terminal app's Accessibility permission; the LaunchAgent uses MuseAutoApprover.app.\n", stderr)
        exit(2)
    case .appNotRunning:
        fputs("Error: Muse (\(Config.targetBundleID)) is not running.\n", stderr)
        exit(3)
    }
}
