import AppKit
import ApplicationServices

final class MapsLocation {
    struct Fix {
        let lat: Double
        let lng: Double
        let address: String?
        let live: Bool
        let at: String

        var fields: [String: Any] {
            ["at": at, "live": live, "lat": lat, "lng": lng, "address": address ?? NSNull(), "source": "maps"]
        }
    }

    private static let budget: TimeInterval = 10

    private static let liveWithin: TimeInterval = 300

    private static let settle: TimeInterval = 20

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static var typed = ""
    private static let typing = NSLock()

    private let isStale: () -> Bool

    init(isStale: @escaping () -> Bool = { false }) { self.isStale = isStale }

    private var toRestart: pid_t?

    private var firstSeen: (pid: pid_t, at: Date)?

    func read(name: String, handle: String) -> Fix? {
        guard AXIsProcessTrusted(), Contacts.isLabel(name) else { return nil }
        let deadline = Date().addingTimeInterval(Self.budget)
        guard let app = mapsApp(by: deadline) else { return nil }
        let started = started(app)
        let maps = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(maps, answerWithin)
        guard !maps.bool(kAXFrontmostAttribute) else { return nil }
        guard let field = searchField(maps, app: app, by: deadline) else { return nil }
        guard isOurs(field) else { return nil }
        guard inTime(deadline) else { return nil }
        defer {
            closeCard(maps)
            type("", in: field)
        }
        while inTime(deadline) {
            let found = lookUp(name: name, handle: handle, maps: maps, field: field, by: deadline)
            guard !isStale() else { break }
            switch found {
            case .fix(let fix):
                toRestart = nil
                return fix
            case .nothing:
                return nil
            case .textSearch:
                continue
            case .noCard:
                if Date().timeIntervalSince(started) >= Self.settle { toRestart = app.processIdentifier }
                return nil
            }
        }
        return nil
    }

    func restartIfMarked() {
        guard !isStale(), let pid = toRestart else { return }
        toRestart = nil
        guard let app = NSRunningApplication(processIdentifier: pid), app.bundleIdentifier == Self.bundle else { return }
        let maps = AXUIElementCreateApplication(pid)
        guard !maps.bool(kAXFrontmostAttribute) else { return }
        if let field = maps.first(id: "MapsSearchTextField"), !isOurs(field) { return }
        app.terminate()
        let gone = Date().addingTimeInterval(3)
        while kill(pid, 0) == 0 && Date() < gone { usleep(100_000) }
        if kill(pid, 0) != 0 { _ = openMaps() }
    }

    private enum LookUp {
        case fix(Fix)
        case nothing
        case textSearch
        case noCard
    }

    private func lookUp(name: String, handle: String, maps: AXUIElement, field: AXUIElement, by deadline: Date) -> LookUp {
        closeCard(maps)
        type("", in: field)
        guard awaitCleared(maps, by: min(deadline, Date().addingTimeInterval(1.5))) else { return .nothing }
        type(name, in: field)

        guard awaitSuggestion(maps, name: name, by: min(deadline, Date().addingTimeInterval(4))) else { return .nothing }
        guard let listed = shareRow(maps, name: name) else { return .textSearch }
        if let seconds = age(listed.age), seconds >= 60 { return .nothing }
        let settle = min(deadline, Date().addingTimeInterval(0.25))
        guard let row = settledRow(maps, name: name, by: settle) else { return .textSearch }
        guard !isStale(), row.title.press() else { return .noCard }

        let card: AXUIElement
        switch awaitCard(maps, by: min(deadline, Date().addingTimeInterval(5))) {
        case .shown(let shown): card = shown
        case .textSearch: return .textSearch
        case .nothing: return .noCard
        }
        let rows = cardRows(card)
        guard isTheirs(rows, handle: handle) else { return .nothing }
        guard let shown = rows.first(where: { $0.title == "Coordinates" })?.value,
              let point = coordinates(shown) else { return .nothing }
        let cardAge = card.first { $0.id == "PlaceSectionHeaderTitle" && $0.label?.hasPrefix("Location ") == true }?.label
        guard let seconds = age(cardAge ?? row.age) else { return .nothing }
        let address = rows.first { $0.title == "Address" }?.value.replacingOccurrences(of: "\n", with: ", ")
        return .fix(Fix(lat: point.lat, lng: point.lng, address: address, live: seconds <= Self.liveWithin,
                              at: Self.iso.string(from: Date().addingTimeInterval(-seconds))))
    }

    private static let bundle = "com.apple.Maps"

    private func mapsApp(by deadline: Date) -> NSRunningApplication? {
        let running = { NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundle).first }
        if let app = running() { return app }
        guard !isStale(), openMaps() else { return nil }
        while inTime(deadline) {
            if let app = running() { return app }
            usleep(100_000)
        }
        return nil
    }

    private func openMaps() -> Bool {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundle) else { return false }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.openApplication(at: url, configuration: config)
        return true
    }

    private func started(_ app: NSRunningApplication) -> Date {
        if let launched = app.launchDate { return launched }
        if firstSeen?.pid != app.processIdentifier { firstSeen = (app.processIdentifier, Date()) }
        return firstSeen!.at
    }

    private func searchField(_ maps: AXUIElement, app: NSRunningApplication, by deadline: Date) -> AXUIElement? {
        if app.isHidden && !isStale() { app.unhide() }
        let reopen = Date().addingTimeInterval(1)
        var reopened = false
        while inTime(deadline) {
            if let field = maps.first(id: "MapsSearchTextField") { return field }
            if !reopened && Date() >= reopen {
                guard openMaps() else { return nil }
                reopened = true
            }
            usleep(100_000)
        }
        return nil
    }

    private func isOurs(_ field: AXUIElement) -> Bool {
        let text = field.string(kAXValueAttribute) ?? ""
        Self.typing.lock()
        defer { Self.typing.unlock() }
        return text.isEmpty || text == Self.typed
    }

    private func inTime(_ deadline: Date) -> Bool { Date() < deadline && !isStale() }

    private func type(_ text: String, in field: AXUIElement) {
        Self.typing.lock()
        defer { Self.typing.unlock() }
        guard !isStale() else { return }
        Self.typed = text
        AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, text as CFString)
    }

    private struct ShareRow {
        let title: AXUIElement
        let age: String
    }

    private func shareRow(_ maps: AXUIElement, name: String) -> ShareRow? {
        guard let list = maps.first(id: "SearchAutocompleteView") else { return nil }
        var found: ShareRow?
        _ = list.first { stack in
            guard stack.id == "AutocompleteResultDetailsStack" else { return false }
            let parts = stack.children()
            guard let title = parts.first(where: { $0.id == "PlaceSummaryTitleLabel" }), title.label == name,
                  let age = parts.compactMap(\.label).first(where: { $0.hasPrefix("Location ") }) else { return false }
            found = ShareRow(title: title, age: age)
            return true
        }
        return found
    }

    private func settledRow(_ maps: AXUIElement, name: String, by deadline: Date) -> ShareRow? {
        let start = Date()
        var last = shareRow(maps, name: name)
        var lastFrame = last?.title.frame
        var held = 0
        while inTime(deadline) {
            usleep(30_000)
            let now = shareRow(maps, name: name)
            let frame = now?.title.frame
            if let a = last, let b = now, a.age == b.age, CFEqual(a.title, b.title), frame != nil, frame == lastFrame {
                held += 1
            } else {
                held = 0
            }
            last = now
            lastFrame = frame
            if held >= 2 && Date().timeIntervalSince(start) >= 0.12 { return now }
        }
        return shareRow(maps, name: name)
    }

    private func awaitCleared(_ maps: AXUIElement, by deadline: Date) -> Bool {
        while inTime(deadline) {
            let before = unanswered
            if maps.first(id: "SearchAutocompleteView") == nil, unanswered == before,
               maps.string(kAXRoleAttribute) != nil { return true }
            usleep(30_000)
        }
        return false
    }

    private func awaitSuggestion(_ maps: AXUIElement, name: String, by deadline: Date) -> Bool {
        var since: Date?
        var lastLook = Date()
        while inTime(deadline) {
            let before = unanswered
            if shareRow(maps, name: name) != nil { return true }
            let list = maps.first(id: "SearchAutocompleteView")
            let filled = list.map { !$0.children().isEmpty } ?? false
            let answered = unanswered == before && Date().timeIntervalSince(lastLook) < 0.5
            lastLook = Date()
            if filled && answered {
                let start = since ?? Date()
                since = start
                if Date().timeIntervalSince(start) > 1.5 { return false }
            } else {
                since = nil
            }
            usleep(30_000)
        }
        return false
    }

    private func card(_ maps: AXUIElement) -> AXUIElement? {
        for window in maps.children(kAXWindowsAttribute) {
            if let popover = window.children().first(where: { $0.string(kAXRoleAttribute) == "AXPopover" }) { return popover }
        }
        return nil
    }

    private enum Card {
        case shown(AXUIElement)
        case textSearch
        case nothing
    }

    private func awaitCard(_ maps: AXUIElement, by deadline: Date) -> Card {
        while inTime(deadline) {
            if let card = card(maps), cardRows(card).contains(where: { $0.title == "Coordinates" }) { return .shown(card) }
            if maps.first(where: { $0.label?.hasPrefix("No matching places") == true }) != nil { return .textSearch }
            usleep(30_000)
        }
        return .nothing
    }

    private func closeCard(_ maps: AXUIElement) {
        for attempt in 0..<20 {
            guard !isStale(), let region = maps.first(id: "PopoverDismissRegion") else { return }
            if attempt % 5 == 0 { region.press() }
            usleep(50_000)
        }
    }

    private func cardRows(_ card: AXUIElement) -> [(title: String, value: String)] {
        var rows: [(title: String, value: String)] = []
        _ = card.first { group in
            let parts = group.children()
            for (i, part) in parts.enumerated() where i + 1 < parts.count {
                guard part.id == "LabeledValueActionRowTitle", let title = part.label,
                      let value = parts[i + 1].string(kAXValueAttribute) else { continue }
                rows.append((title, value))
            }
            return false
        }
        return rows
    }

    private func isTheirs(_ rows: [(title: String, value: String)], handle: String) -> Bool {
        if handle.contains("@") {
            return rows.contains { $0.title == "Email" && $0.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == handle.lowercased() }
        }
        let digits = handle.filter(\.isNumber)
        guard digits.count >= 10 else { return false }
        return rows.contains {
            let shown = $0.value.filter(\.isNumber)
            return $0.title == "Phone" && (shown == digits || digits == "1" + shown && !$0.value.contains("+"))
        }
    }

    private func coordinates(_ shown: String) -> (lat: Double, lng: Double)? {
        let pattern = #"([0-9]+(?:\.[0-9]+)?)°\s*([NS]),\s*([0-9]+(?:\.[0-9]+)?)°\s*([EW])"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let m = regex.firstMatch(in: shown, range: NSRange(shown.startIndex..., in: shown)) else { return nil }
        let part = { (i: Int) in String(shown[Range(m.range(at: i), in: shown)!]) }
        guard let lat = Double(part(1)), let lng = Double(part(3)), lat <= 90, lng <= 180 else { return nil }
        return (part(2) == "S" ? -lat : lat, part(4) == "W" ? -lng : lng)
    }

    private func age(_ shown: String) -> TimeInterval? {
        let text = shown.dropFirst("Location ".count).lowercased()
        if text == "just now" { return 0 }
        let words = text.split(separator: " ")
        guard words.count == 3, words[2] == "ago", let n = Double(words[0]) else { return nil }
        let unit = words[1]
        let seconds: TimeInterval
        if unit.hasPrefix("sec") { seconds = n }
        else if unit.hasPrefix("min") { seconds = n * 60 }
        else if unit.hasPrefix("hour") || unit.hasPrefix("hr") { seconds = n * 3600 }
        else if unit.hasPrefix("day") { seconds = n * 86400 }
        else { return nil }
        return (0...30 * 86400).contains(seconds) ? seconds : nil
    }
}

private let answerWithin: Float = 1

private var unanswered = 0

private extension AXUIElement {
    func value(_ attr: String) -> CFTypeRef? {
        var v: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(self, attr as CFString, &v)
        if result != .success && result != .noValue && result != .attributeUnsupported { unanswered += 1 }
        return result == .success ? v : nil
    }

    func string(_ attr: String) -> String? { value(attr) as? String }

    func bool(_ attr: String) -> Bool { (value(attr) as? Bool) ?? false }

    func children(_ attr: String = kAXChildrenAttribute) -> [AXUIElement] {
        let found = value(attr) as? [AXUIElement] ?? []
        found.forEach { AXUIElementSetMessagingTimeout($0, answerWithin) }
        return found
    }

    var id: String? { string(kAXIdentifierAttribute) }

    var label: String? { string(kAXDescriptionAttribute) }

    var frame: CGRect? {
        guard let v = value("AXFrame"), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var rect = CGRect.zero
        return AXValueGetValue(v as! AXValue, .cgRect, &rect) ? rect : nil
    }

    func first(depth: Int = 0, where match: (AXUIElement) -> Bool) -> AXUIElement? {
        if match(self) { return self }
        guard depth < 25 else { return nil }
        for child in children() {
            if let hit = child.first(depth: depth + 1, where: match) { return hit }
        }
        return nil
    }

    func first(id: String) -> AXUIElement? { first { $0.id == id } }

    @discardableResult
    func press() -> Bool { AXUIElementPerformAction(self, kAXPressAction as CFString) == .success }
}
