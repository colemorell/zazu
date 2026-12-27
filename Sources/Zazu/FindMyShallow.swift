import AppKit
import ApplicationServices

final class FindMyShallow {
    private static let bundle = "com.apple.findmy"
    private static let minInterval: TimeInterval = 60
    private static let idleBefore: TimeInterval = 30

    private var lastFetch: Date?

    func fetch(isStale: () -> Bool) -> Bool {
        if let at = lastFetch, Date().timeIntervalSince(at) < Self.minInterval { return true }
        guard !ScreenLock.isLocked(), !isStale() else { return false }
        guard AXIsProcessTrusted() else { return false }
        guard idleSeconds() >= Self.idleBefore else { return false }
        guard let app = findMy() else { return false }
        let pid = app.processIdentifier
        if appFlag(pid, kAXFrontmostAttribute) {
            lastFetch = Date()
            return true
        }
        guard !personSelected(pid) else { return false }
        guard idleSeconds() >= Self.idleBefore, !isStale() else { return false }
        let before = frontPid()
        if appFlag(pid, kAXHiddenAttribute) { app.unhide() }
        app.activate()
        let until = Date().addingTimeInterval(1.2)
        while Date() < until && !isStale() { usleep(100_000) }
        if appFlag(pid, kAXFrontmostAttribute) {
            if idleSeconds() < 1 {
                log("find my left in front: a person used the Mac while it was brought forward")
            } else if let before, before != pid, let previous = NSRunningApplication(processIdentifier: before) {
                previous.activate()
            } else {
                NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first?.activate()
            }
        }
        lastFetch = Date()
        return true
    }

    private func findMy() -> NSRunningApplication? {
        if let app = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundle).first { return app }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundle) else { return nil }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in }
        let until = Date().addingTimeInterval(3)
        while Date() < until {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundle).first { return app }
            usleep(100_000)
        }
        return nil
    }

    private func personSelected(_ pid: pid_t) -> Bool {
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.5)
        var cells: [AXUIElement] = []
        var budget = 4000
        let deadline = Date().addingTimeInterval(2)
        var timedOut = false
        func walk(_ e: AXUIElement, _ depth: Int) {
            guard depth < 30, budget > 0, !timedOut else { return }
            if Date() >= deadline { timedOut = true; return }
            budget -= 1
            if attr(e, kAXIdentifierAttribute) as? String == "HomeElementCell" { cells.append(e); return }
            for c in (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { walk(c, depth + 1) }
        }
        walk(root, 0)
        guard !timedOut, !cells.isEmpty else { return true }
        for cell in cells where (attr(cell, kAXSelectedAttribute) as? Bool) == true {
            if !label(cell).hasPrefix("Me,") { return true }
        }
        return false
    }

    private func label(_ e: AXUIElement) -> String {
        if let t = attr(e, kAXDescriptionAttribute) as? String, !t.isEmpty { return t }
        if let t = attr(e, kAXValueAttribute) as? String, !t.isEmpty { return t }
        for c in (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] {
            let t = label(c)
            if !t.isEmpty { return t }
        }
        return ""
    }

    private func attr(_ e: AXUIElement, _ name: String) -> Any? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success else { return nil }
        return v
    }

    private func idleSeconds() -> TimeInterval {
        OwnInput.personIdle(CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!))
    }

    private func appFlag(_ pid: pid_t, _ attr: String) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, attr as CFString, &v) == .success else { return false }
        return (v as? Bool) ?? ((v as? NSNumber)?.boolValue ?? false)
    }

    private func frontPid() -> pid_t? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        return list.first { ($0[kCGWindowLayer as String] as? Int) == 0 }.flatMap { $0[kCGWindowOwnerPID as String] as? pid_t }
    }
}
