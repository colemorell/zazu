import AppKit
import ApplicationServices

final class ContactLocation {
    private let ui: MessagesUI

    private let cap: RequestCap

    init(ui: MessagesUI, cap: RequestCap) {
        self.ui = ui
        self.cap = cap
    }

    var inviter: ((_ handle: String, _ dry: Bool) -> String?)?

    private(set) var lastNote = ""

    private var unreadableLogged = false

    struct Location {
        let live: Bool
        let label: String?
        let at: String

        var fields: [String: Any] {
            var f: [String: Any] = ["live": live, "source": "messages"]
            if live { f["at"] = at }
            if let label { f["place"] = label }
            return f
        }
    }

    enum Read {
        case location(Location)
        case notSharing
        case unknown
    }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    func request(handle: String, chat known: MessagesUI.Chat?, explicit: Bool, fresh: () -> Bool,
                 sentRow: (TimeInterval) -> ChatStore.SendState) -> Bool {
        if let why = cap.refusal(handle, explicit: explicit) { lastNote = why; return false }
        var fallbackWhy: String?
        if let inviter {
            let ready = inviter(handle, true)
            if ready == nil {
                guard fresh() else { lastNote = "stale"; return false }
                guard cap.writable else { lastNote = "cap_unwritable"; return false }
                let why = inviter(handle, false)
                let row = why == nil || why == "helper_timeout" ? sentRow(3) : .missing
                log("location request via=helper why=\(why ?? "-") row=\(row)")
                switch row {
                case .sent, .queued:
                    if !cap.record(handle) { log("request cap not written") }
                    return true
                case .missing, .failed:
                    guard let why, why != "helper_timeout" else {
                        if !cap.record(handle) { log("request cap not written") }
                        lastNote = "no_card"
                        return false
                    }
                    fallbackWhy = why
                }
            } else if ready != "off" {
                fallbackWhy = ready
            }
            guard fresh() else { lastNote = "stale"; return false }
        }
        lastNote = "no_accessibility"
        guard MessagesUI.trusted else { return false }
        lastNote = "no_contact_name"
        guard let chat = known else { return false }
        if ScreenLock.isLocked() {
            lastNote = "screen_locked"
            return false
        }
        unreadableLogged = false
        ui.holdTyping()
        var cardLeft: Bool?
        defer {
            if cardLeft == true { log("request card left in the compose box: typing held") }
            ui.releaseTyping(for: chat.handle, cardStuck: cardLeft)
        }
        lastNote = "chat_not_opened"
        let t0 = Date()
        guard let w = ui.open(chat) else { return false }
        lastNote = "front_refused"
        guard ui.humanIdle else { return false }
        guard let field = findById(w, "messageBodyField") else { lastNote = "no_compose_field"; return false }
        if let why = clearCompose(field) { lastNote = why; cardLeft = cardAttached(field); return false }
        cardLeft = false

        var presses = 0, attached = false
        defer {
            if presses > 0 {
                log("location request on screen ms=\(Int(Date().timeIntervalSince(t0) * 1000)) helper=\(fallbackWhy ?? "off")")
            }
        }
        do {
            if findPopover(w) == nil {
                let opened = findByDesc(w, "info", skipping: "AXPopover").map { press($0) } ?? false
                guard opened || openDetailsViaMenu() else { lastNote = "details_not_opened"; return false }
            }
            defer { closePanel(w) }
            guard let popover = pollForPopover(w) else { lastNote = "no_panel"; return false }
            _ = settle(popover)
            let button = { self.findPopover(w).flatMap { self.findByDesc($0, "Request Location") } }
            for attempt in 1...3 {
                guard cardState(field) == false else { break }
                guard ui.humanIdle else { lastNote = "human_active"; return false }
                var btn = button()
                if btn == nil && attempt == 1 { _ = poll(1) { btn = button(); return btn != nil } }
                guard let btn else {
                    if attempt == 1 { lastNote = "no_button"; return false }
                    break
                }
                guard press(btn) || attempt > 1 else { lastNote = "press_refused"; return false }
                presses = attempt
                _ = poll(1) { self.cardState(field) == true || self.findPopover(w) == nil }
                if cardState(field) == true { break }
                if findPopover(w) == nil { _ = poll(0.5) { self.cardState(field) == true }; break }
            }
            if cardState(field) == true {
                attached = true
                _ = poll(0.5) { self.findPopover(w) == nil }
            }
        }
        let fail = { (why: String) -> Bool in
            self.lastNote = why
            if why == "chat_changed" || why == "human_active" { cardLeft = true; return false }
            if let stuck = self.clearCompose(field) { self.lastNote = stuck }
            cardLeft = self.cardAttached(field)
            return false
        }
        guard attached else { return fail("card_not_attached") }

        _ = focus(field)
        if let why = readyToSend(field, window: w, chat: chat) { return fail(why) }
        guard fresh() else { return fail("stale") }
        guard cap.record(chat.handle) else { return fail("cap_unwritable") }
        guard key(0x24) else { return fail("return_refused") }
        if poll(1, { self.cardGone(field) }) { return true }
        let row = sentRow(1.5)
        switch row {
        case .sent, .queued: return true
        case .missing, .failed: break
        }
        if cardGone(field) { return true }
        if case .missing = row, cardState(field) == true, fresh() {
            var why: String?
            var gone = false
            let came = ui.frontAndBack {
                _ = self.focus(field)
                why = self.readyToSend(field, window: w, chat: chat)
                guard why == nil, self.cardState(field) == true, self.key(0x24) else { return }
                gone = self.poll(1) { self.cardGone(field) }
            }
            if let why { return fail(why) }
            if gone { return true }
            if came != nil {
                switch sentRow(1.5) {
                case .sent, .queued: return true
                case .missing, .failed: break
                }
                if cardGone(field) { return true }
            }
        }
        return fail("return_not_taken")
    }

    private func settle(_ popover: AXUIElement) -> Int {
        let start = Date()
        var last: [CGRect]?
        var since = start
        while Date().timeIntervalSince(start) < 0.4 {
            let now = findByDesc(popover, "Request Location").flatMap { btn in
                placement(popover).flatMap { p in placement(btn).map { [p, $0] } }
            }
            if now != last { last = now; since = Date() } else if now != nil, Date().timeIntervalSince(since) >= 0.1 { break }
            usleep(25_000)
        }
        return Int(Date().timeIntervalSince(start) * 1000)
    }

    private func placement(_ el: AXUIElement) -> CGRect? {
        var p: CFTypeRef?, s: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &p) == .success, let p,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &s) == .success, let s else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    private func readyToSend(_ field: AXUIElement, window: AXUIElement, chat: MessagesUI.Chat) -> String? {
        if !boxText(field).isEmpty { return "text_with_card" }
        let seen = composeArea(field).map { descriptions($0) } ?? []
        let cards = seen.filter { $0.contains("Requested Location") }.count
        if cards != 1 || seen.filter({ $0 == "Remove app from message" }).count != 1 { return "card_count" }
        if findPopover(window) != nil { return "panel_open" }
        if !ui.humanIdle { return "human_active" }
        if axString(window, kAXTitleAttribute) != chat.name { return "chat_changed" }
        if !focused(field) { return "focus_not_in_box" }
        return nil
    }

    private func clearCompose(_ field: AXUIElement) -> String? {
        let text = boxText(field)
        guard text.isEmpty || text == "\u{2026}" else { return "compose_not_empty" }
        if !text.isEmpty { AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "" as CFString) }
        for _ in 0..<3 where cardAttached(field) {
            if let area = composeArea(field), let remove = findByDesc(area, "Remove app from message"), press(remove) {
                _ = poll(0.5) { self.cardGone(field) }
                continue
            }
            guard focus(field) else { return "focus_not_in_box" }
            _ = key(0x33)
            _ = poll(0.5) { self.cardGone(field) }
        }
        if cardAttached(field) { return "card_left" }
        return boxText(field).isEmpty ? nil : "compose_not_empty"
    }

    private func boxText(_ field: AXUIElement) -> String {
        (axString(field, kAXValueAttribute) ?? "").replacingOccurrences(of: "\u{FFFC}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func cardState(_ field: AXUIElement) -> Bool? {
        guard let area = composeArea(field) else { return nil }
        let seen = descriptions(area)
        if seen.isEmpty && !unreadableLogged { unreadableLogged = true; log("compose area unreadable: card state unknown") }
        return seen.isEmpty ? nil : seen.contains { $0.contains("Requested Location") }
    }

    private func composeArea(_ field: AXUIElement) -> AXUIElement? { axParent(field).flatMap { axParent($0) } }

    private func cardAttached(_ field: AXUIElement) -> Bool { cardState(field) != false }
    private func cardGone(_ field: AXUIElement) -> Bool { cardState(field) == false }

    private func focus(_ field: AXUIElement) -> Bool {
        AXUIElementSetAttributeValue(field, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        return poll(0.3) { self.focused(field) }
    }

    private func focused(_ field: AXUIElement) -> Bool {
        guard let app = messagesApp() else { return false }
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &v) == .success, let v else { return false }
        return CFEqual(v, field)
    }

    private func key(_ code: CGKeyCode) -> Bool {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MobileSMS").first,
              let down = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true),
              let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) else { return false }
        OwnInput.willPost()
        down.postToPid(app.processIdentifier)
        up.postToPid(app.processIdentifier)
        OwnInput.mark()
        return true
    }

    private func poll(_ seconds: TimeInterval, _ done: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        repeat { if done() { return true }; usleep(25_000) } while Date() < deadline
        return done()
    }

    func read(chat: MessagesUI.Chat) -> Read {
        lastNote = "no_accessibility"
        guard MessagesUI.trusted else { return .unknown }
        lastNote = "chat_not_opened"
        guard let w = ui.open(chat) else { return .unknown }
        if findPopover(w) == nil {
            lastNote = "details_not_opened"
            guard let btn = findByDesc(w, "info", skipping: "AXPopover"), press(btn) else { return .unknown }
        }
        defer { closePanel(w) }
        lastNote = "no_panel"
        guard let popover = pollForPopover(w) else { return .unknown }
        lastNote = "no_map"
        guard let liveMap = awaitMap(popover) else { return .notSharing }

        var isLive = false
        let settled = Date().addingTimeInterval(2)
        repeat {
            isLive = findByDesc(popover, "Live") != nil
            if isLive && !pinNames(liveMap).isEmpty { break }
            usleep(100_000)
        } while Date() < settled

        let texts = siblingTexts(of: liveMap)
        let label = texts.first {
            $0 != "Map" && $0 != "Live" && $0 != "Directions" &&
            !$0.contains("Stop Sharing") && !$0.contains("SHARED") &&
            !$0.contains("Show in") && $0 != chat.name &&
            $0 != "call" && $0 != "video" && $0 != "share" &&
            $0 != "mail" && $0 != "info" && !$0.contains("Conversation details")
        }

        lastNote = "map_read"
        let now = Self.iso.string(from: Date())

        return .location(Location(live: isLive, label: label, at: now))
    }

    private func closePanel(_ w: AXUIElement) {
        guard findPopover(w) != nil else { return }
        if let btn = findByDesc(w, "info", skipping: "AXPopover") { press(btn) }
        for _ in 0..<33 where findPopover(w) != nil { usleep(30_000) }
        if findPopover(w) != nil {
            closeDetailsViaMenu()
            for _ in 0..<10 where findPopover(w) != nil { usleep(30_000) }
            if findPopover(w) != nil { log("details panel left open") }
        }
    }

    private func findPopover(_ window: AXUIElement) -> AXUIElement? {
        axChildren(window).first { axString($0, kAXRoleAttribute) == "AXPopover" }
    }

    private func awaitMap(_ popover: AXUIElement) -> AXUIElement? {
        let start = Date()
        while Date().timeIntervalSince(start) < 3 {
            if let map = findBySubrole(popover, "AXMapArea") { return map }
            usleep(100_000)
        }
        return nil
    }

    private func pollForPopover(_ window: AXUIElement, timeout: UInt32 = 3_000_000) -> AXUIElement? {
        let step: UInt32 = 15_000
        var waited: UInt32 = 0
        while waited < timeout {
            if let p = findPopover(window) { return p }
            usleep(step)
            waited += step
        }
        return nil
    }

    private func messagesApp() -> AXUIElement? {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MobileSMS").first else { return nil }
        return AXUIElementCreateApplication(app.processIdentifier)
    }

    private func openDetailsViaMenu() -> Bool {
        guard let app = messagesApp() else { return false }
        var menuBarRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &menuBarRef) == .success else { return false }
        let menuBar = menuBarRef as! AXUIElement
        for menu in axChildren(menuBar) {
            guard axString(menu, kAXTitleAttribute) == "Conversation" else { continue }
            press(menu)
            for item in menuItems(menu, awaiting: "Show Details") {
                guard let t = axString(item, kAXTitleAttribute) else { continue }
                if t.contains("Show Details") { press(item); return true }
                if t.contains("Hide Details") {
                    AXUIElementPerformAction(menu, kAXCancelAction as CFString)
                    return true
                }
            }
            AXUIElementPerformAction(menu, kAXCancelAction as CFString)
            break
        }
        return false
    }

    private func closeDetailsViaMenu() {
        guard let app = messagesApp() else { return }
        var menuBarRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &menuBarRef) == .success else { return }
        let menuBar = menuBarRef as! AXUIElement
        for menu in axChildren(menuBar) {
            guard axString(menu, kAXTitleAttribute) == "Conversation" else { continue }
            press(menu)
            for item in menuItems(menu, awaiting: "Hide Details") {
                guard let t = axString(item, kAXTitleAttribute) else { continue }
                if t.contains("Hide Details") { press(item); return }
            }
            AXUIElementPerformAction(menu, kAXCancelAction as CFString)
            break
        }
    }

    private func menuItems(_ menu: AXUIElement, awaiting title: String) -> [AXUIElement] {
        let until = Date().addingTimeInterval(0.5)
        repeat {
            let items = axChildren(menu).flatMap { axChildren($0) }
            if items.contains(where: { axString($0, kAXTitleAttribute)?.contains(title) == true }) { return items }
            usleep(30_000)
        } while Date() < until
        return axChildren(menu).flatMap { axChildren($0) }
    }

    private func findBySubrole(_ root: AXUIElement, _ sr: String, depth: Int = 0) -> AXUIElement? {
        if depth > 20 { return nil }
        if axString(root, kAXSubroleAttribute) == sr { return root }
        for c in axChildren(root) {
            if let hit = findBySubrole(c, sr, depth: depth + 1) { return hit }
        }
        return nil
    }

    private func findByDesc(_ root: AXUIElement, _ desc: String, skipping role: String? = nil, depth: Int = 0) -> AXUIElement? {
        if depth > 20 { return nil }
        if let role, axString(root, kAXRoleAttribute) == role { return nil }
        if axString(root, kAXDescriptionAttribute) == desc { return root }
        for c in axChildren(root) {
            if let hit = findByDesc(c, desc, skipping: role, depth: depth + 1) { return hit }
        }
        return nil
    }

    private func findById(_ root: AXUIElement, _ id: String, depth: Int = 0) -> AXUIElement? {
        if axString(root, kAXIdentifierAttribute) == id { return root }
        guard depth < 25 else { return nil }
        for c in axChildren(root) { if let hit = findById(c, id, depth: depth + 1) { return hit } }
        return nil
    }

    private func axParent(_ el: AXUIElement) -> AXUIElement? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &v) == .success, let v else { return nil }
        return (v as! AXUIElement)
    }

    private func descriptions(_ el: AXUIElement, depth: Int = 0) -> [String] {
        var out = [axString(el, kAXDescriptionAttribute)].compactMap { $0 }
        if depth < 8 { for c in axChildren(el) { out += descriptions(c, depth: depth + 1) } }
        return out
    }

    @discardableResult
    private func press(_ el: AXUIElement) -> Bool {
        AXUIElementPerformAction(el, kAXPressAction as CFString) == .success
    }

    private func axString(_ el: AXUIElement, _ attr: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
        return v as? String
    }

    private func axChildren(_ el: AXUIElement) -> [AXUIElement] {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &v) == .success else { return [] }
        return v as? [AXUIElement] ?? []
    }

    private func siblingTexts(of map: AXUIElement) -> [String] {
        var parent: CFTypeRef?
        guard AXUIElementCopyAttributeValue(map, kAXParentAttribute as CFString, &parent) == .success, let parent else { return [] }
        var gp: CFTypeRef?
        AXUIElementCopyAttributeValue(parent as! AXUIElement, kAXParentAttribute as CFString, &gp)
        let area: AXUIElement = gp != nil ? (gp as! AXUIElement) : (parent as! AXUIElement)
        var texts: [String] = []
        collectTexts(area, depth: 0, into: &texts)
        return texts
    }

    private func collectTexts(_ el: AXUIElement, depth: Int, into texts: inout [String]) {
        guard depth < 5 else { return }
        if let desc = axString(el, kAXDescriptionAttribute), !desc.isEmpty { texts.append(desc) }
        for c in axChildren(el) { collectTexts(c, depth: depth + 1, into: &texts) }
    }

    private func pinNames(_ map: AXUIElement) -> [String] {
        axChildren(map).compactMap { child in
            guard axString(child, kAXIdentifierAttribute) == "VKPointFeature" else { return nil }
            return axString(child, kAXDescriptionAttribute)
        }
    }
}
