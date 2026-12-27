import AppKit
import ApplicationServices

final class MessagesUI {
    struct Chat { let handle: String; let name: String }

    private var typingIn: AXUIElement?
    private var ticker: DispatchSourceTimer?
    private let keys = DispatchQueue(label: "zazu.keys")
    private var blinks = 0
    private var typingPid: pid_t?
    private var typingHandle: String?
    private var requestRunning = false
    private var cardStuckIn: [String: Date] = [:]
    static let stuckHoldMax: TimeInterval = 600

    static var trusted: Bool { AXIsProcessTrusted() }

    var onTitleMismatch: (() -> Void)?

    var viaHelper: ((_ cmd: String, _ handle: String, _ on: Bool) -> Bool)?
    private var helperTyping: (handle: String, since: Date, timer: DispatchSourceTimer)?
    @discardableResult
    func open(_ chat: Chat) -> AXUIElement? {
        guard Self.trusted, let url = URL(string: "imessage://\(chat.handle)") else { return nil }
        if let w = window(), title(w) == chat.name { return w }
        let hadWindow = window() != nil
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.open(url, configuration: config)
        let deadline = Date().addingTimeInterval(hadWindow ? 2 : 5)
        while Date() < deadline {
            if let w = window(), title(w) == chat.name { return w }
            usleep(20_000)
        }
        let mismatch = window() != nil
        log("chat not opened: \(mismatch ? "title mismatch" : "no window")")
        if mismatch { onTitleMismatch?() }
        return nil
    }

    func markRead(_ chat: Chat, uiFallback: Bool = true) -> Bool {
        if viaHelper?("read", chat.handle, true) == true { return true }
        guard uiFallback else { return false }
        guard let w = open(chat), let list = find(w, id: "ConversationList") else { return false }
        guard let row = children(list).first(where: { bool($0, kAXSelectedAttribute) }) else { return false }
        _ = perform(row, named: "Mark as Read")
        return true
    }

    func startTyping(_ chat: Chat, uiFallback: Bool = true) -> Bool {
        if let via = viaHelper {
            let t = DispatchTime.now()
            let result: Bool? = keys.sync {
                if stillHeld() { return false }
                if let h = helperTyping, h.handle == chat.handle { helperTyping = (h.handle, Date(), h.timer); return true }
                teardown("switch", blinkClear: true)
                endHelperTyping("switch")
                guard via("typing", chat.handle, true) else { return nil }
                let timer = DispatchSource.makeTimerSource(queue: keys)
                timer.schedule(deadline: .now() + Self.typingEvery, repeating: Self.typingEvery)
                timer.setEventHandler { [weak self] in
                    guard let self, let h = self.helperTyping, h.handle == chat.handle else { return }
                    if Date().timeIntervalSince(h.since) >= Self.typingMax { return self.endHelperTyping("timeout") }
                    let again = via("typing", chat.handle, true)
                    log("typing again via=helper sent=\(again) up_s=\(Int(Date().timeIntervalSince(h.since)))")
                }
                helperTyping = (chat.handle, Date(), timer)
                timer.resume()
                return true
            }
            if result == false { log("typing skipped: a location request card may be in a box"); return false }
            if result == true { log("typing on via=helper ms=\(millis(since: t))"); return true }
        }
        guard uiFallback else { log("typing skipped: screen locked and the helper did not take it"); return false }
        if let busy = humanActive() { log("typing skipped: human active \(Int(busy * 1000))ms ago"); return false }
        if keys.sync(execute: { stillHeld() }) { log("typing skipped: a location request card may be in a box"); return false }
        keys.sync { teardown("switch", blinkClear: true) }
        guard let w = open(chat), let field = find(w, id: "messageBodyField"), let app = messagesApp() else { return false }
        let ms = keys.sync { blink(app.processIdentifier) { AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "\u{2026}" as CFString) } }
        guard let ms else { log("typing skipped: Messages did not come forward"); return false }
        let refresh = DispatchSource.makeTimerSource(queue: keys)
        refresh.schedule(deadline: .now() + Self.typingEvery, repeating: Self.typingEvery)
        let started = Date()
        refresh.setEventHandler { [weak self] in
            guard let self, self.typingIn != nil, !self.stillHeld() else { return }
            if Date().timeIntervalSince(started) >= Self.typingMax { return self.teardown("timeout", blinkClear: true) }
            guard self.humanActive() == nil else { return }
            _ = self.blink(app.processIdentifier) {
                AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "" as CFString)
                _ = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "\u{2026}" as CFString)
            }
        }
        keys.sync {
            typingIn = field
            typingHandle = chat.handle
            typingPid = app.processIdentifier
            ticker = refresh
            blinks = 1
        }
        refresh.resume()
        log("typing on blink_ms=\(ms)")
        return true
    }

    static let typingMax: TimeInterval = 150
    static let typingEvery: TimeInterval = 20

    func stopTyping(for handle: String) {
        keys.sync {
            if typingHandle == handle { teardown("reply", blinkClear: false) }
            if helperTyping?.handle == handle { endHelperTyping("reply") }
        }
    }

    func holdTyping() { keys.sync { requestRunning = true; teardown("request", blinkClear: false); endHelperTyping("request") } }

    private func endHelperTyping(_ why: String) {
        guard let h = helperTyping else { return }
        h.timer.cancel()
        helperTyping = nil
        let off = viaHelper?("typing", h.handle, false) == true
        log("typing off via=helper why=\(why) sent=\(off) up_ms=\(Int(Date().timeIntervalSince(h.since) * 1000))")
    }
    func releaseTyping(for handle: String, cardStuck stuck: Bool?) {
        keys.sync {
            if stuck == true { cardStuckIn[handle] = Date() } else if stuck == false { cardStuckIn[handle] = nil }
            requestRunning = false
        }
    }

    private func stillHeld() -> Bool {
        let expired = cardStuckIn.filter { Date().timeIntervalSince($0.value) > Self.stuckHoldMax }
        if !expired.isEmpty {
            expired.keys.forEach { cardStuckIn[$0] = nil }
            log("stuck card hold let go after \(Int(Self.stuckHoldMax)) s: \(expired.count) chat(s)")
        }
        return requestRunning || !cardStuckIn.isEmpty
    }

    var quiet: Bool { keys.sync { typingIn == nil && helperTyping == nil && !stillHeld() } }

    var humanIdle: Bool { humanActive() == nil }

    private func teardown(_ why: String, blinkClear: Bool) {
        ticker?.cancel()
        ticker = nil
        guard let field = typingIn else { return }
        typingIn = nil
        typingHandle = nil
        let clear = { _ = AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, "" as CFString) }
        if blinkClear, let pid = typingPid, humanActive() == nil { _ = blink(pid, clear) } else { clear() }
        let deadline = Date().addingTimeInterval(0.5)
        var cleared = (string(field, kAXValueAttribute) ?? "").isEmpty
        while !cleared && Date() < deadline {
            clear()
            usleep(50_000)
            cleared = (string(field, kAXValueAttribute) ?? "").isEmpty
        }
        log("typing off why=\(why) blinks=\(blinks)\(cleared ? "" : " draft not cleared")")
    }

    private func blink(_ pid: pid_t, _ change: () -> Void) -> Int? {
        let start = Date()
        let previous = Self.frontPid()
        let messages = AXUIElementCreateApplication(pid)
        AXUIElementSetAttributeValue(messages, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        let arrive = Date().addingTimeInterval(0.3)
        while !bool(messages, kAXFrontmostAttribute) && Date() < arrive { usleep(5_000) }
        let arrived = bool(messages, kAXFrontmostAttribute)
        if arrived { change() }
        if let previous, previous != pid {
            AXUIElementSetAttributeValue(AXUIElementCreateApplication(previous), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
        blinks += 1
        return arrived ? Int(Date().timeIntervalSince(start) * 1000) : nil
    }

    private static func frontPid() -> pid_t? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        return list.first { ($0[kCGWindowLayer as String] as? Int) == 0 }.flatMap { $0[kCGWindowOwnerPID as String] as? pid_t }
    }

    private static func handsOn() -> Bool {
        CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: CGEventType(rawValue: ~0)!) < 2
    }

    private func humanActive() -> TimeInterval? {
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        return idle < 2 ? idle : nil
    }

    static let classic = ["heart": "Heart", "thumbsUp": "Thumbs up", "thumbsDown": "Thumbs down", "haha": "Ha ha!",
                          "exclamation": "Exclamation mark", "question": "Question mark"]

    enum ReactOutcome: String {
        case pressed, notFound = "not_found", ambiguous, wrongChat = "wrong_chat", pickerFailed = "picker_failed", busy
    }

    private(set) var lastBlinkMs: Int?

    func react(_ emoji: String, to target: ChatStore.Target, in chat: Chat) -> (ReactOutcome, path: String) {
        lastBlinkMs = nil
        if humanActive() != nil { return (.busy, "-") }
        guard let w = open(chat), let app = messagesApp() else { return (.wrongChat, "-") }
        if !pickerGone(w) { closePicker(w, app.processIdentifier) }
        guard pickerGone(w) else { return (.busy, "stale_picker") }
        var (bubble, why) = locate(target, in: w, chat: chat)
        if bubble == nil, why == .notFound, Date().timeIntervalSince(target.sentAt) < 5 {
            usleep(500_000)
            (bubble, why) = locate(target, in: w, chat: chat)
        }
        guard let bubble else { return (why, "-") }
        let pid = app.processIdentifier
        defer { closePicker(w, pid) }
        let wanted = Self.classic[emoji] ?? emoji
        if hasAction(bubble, named: wanted) { _ = perform(bubble, named: wanted); return (.pressed, "direct") }
        guard Self.classic[emoji] == nil, let term = Self.searchTerm(emoji) else { return (.pickerFailed, "no_name") }
        stopTyping(for: chat.handle)
        guard let box = find(w, id: "messageBodyField"), (string(box, kAXValueAttribute) ?? "").isEmpty else {
            return (.busy, "draft")
        }
        guard perform(bubble, named: "Add Emoji as Tapback") else { return (.pickerFailed, "no_action") }
        let opened = Date().addingTimeInterval(2)
        var field: AXUIElement?
        while field == nil && Date() < opened {
            field = popover(w).flatMap { p in children(p).first { string($0, kAXSubroleAttribute) == "AXSearchField" } }
            if field == nil { usleep(20_000) }
        }
        guard let field else { return (.pickerFailed, "no_popover") }
        AXUIElementSetAttributeValue(field, kAXValueAttribute as CFString, term as CFString)
        usleep(400_000)
        let app_ = AXUIElementCreateApplication(pid)
        guard popover(w) != nil, humanActive() == nil, let focused = element(app_, kAXFocusedUIElementAttribute),
              CFEqual(focused, field) else { return (.pickerFailed, "focus_lost") }
        var stop: String?
        lastBlinkMs = frontAndBack {
            guard element(app_, kAXFocusedUIElementAttribute).map({ CFEqual($0, field) }) == true else {
                stop = "focus_moved"
                return
            }
            if Self.handsOn() { stop = "hands"; return }
            post(pid, key: 125)
            usleep(150_000)
            let focus = element(app_, kAXFocusedUIElementAttribute)
            let up = popover(w)
            if up == nil { stop = "picker_gone" }
            else if focus.map({ CFEqual($0, box) }) != false { stop = "box_focus" }
            else if let focus, let up, !inside(focus, up) {
                stop = "focus_outside role=\(string(focus, kAXRoleAttribute) ?? "-")"
            }
            else if !(string(box, kAXValueAttribute) ?? "").isEmpty { stop = "box_text" }
            if stop == nil { post(pid, key: 36) }
        }
        guard lastBlinkMs != nil else { return humanActive() != nil ? (.busy, "human") : (.pickerFailed, "no_front") }
        if let stop { return (.pickerFailed, stop) }
        let closed = Date().addingTimeInterval(1.5)
        while Date() < closed {
            if pickerGone(w) { return (.pressed, "picker") }
            usleep(100_000)
        }
        return (.pressed, "picker_not_closed")
    }

    func takeBack(_ emoji: String, from target: ChatStore.Target, in chat: Chat) -> Bool {
        guard let w = open(chat), case let (bubble?, _) = locate(target, in: w, chat: chat) else { return false }
        let name = Self.classic[emoji] ?? emoji
        return hasAction(bubble, named: name) && perform(bubble, named: name)
    }

    private func locate(_ target: ChatStore.Target, in w: AXUIElement, chat: Chat) -> (AXUIElement?, ReactOutcome) {
        guard let transcript = find(w, id: "TranscriptCollectionView") else { return (nil, .notFound) }
        let prefix = (target.fromMe ? "Your iMessage" : chat.name) + ", "
        let suffix = ", " + Self.minute(target.sentAt)
        let words = Self.plain(target.text)
        let hits = children(transcript).filter { row in
            guard let d = string(row, kAXDescriptionAttribute).map(Self.plain), d.hasPrefix(prefix), d.hasSuffix(suffix),
                  d.count >= prefix.count + suffix.count else { return false }
            let body = Self.plain(String(d.dropFirst(prefix.count).dropLast(suffix.count)))
            if body == words { return true }
            return body.hasSuffix("…") && body.count > 20 && words.hasPrefix(String(body.dropLast()))
        }
        guard !hits.isEmpty else { return (nil, .notFound) }
        guard hits.count == target.twins, target.twinsAfter < hits.count else { return (nil, .ambiguous) }
        guard let bubble = find(hits[hits.count - 1 - target.twinsAfter], id: "Sticker") else { return (nil, .notFound) }
        return (bubble, .pressed)
    }

    static func plain(_ s: String) -> String {
        s.replacingOccurrences(of: "[\\s\u{00A0}\u{202F}]+", with: " ", options: .regularExpression)
            .replacingOccurrences(of: "[\u{2018}\u{2019}]", with: "'", options: .regularExpression)
            .replacingOccurrences(of: "[\u{201C}\u{201D}]", with: "\"", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    private static func minute(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "h:mm a"
        return plain(f.string(from: d))
    }

    static let pickerNames: [String: String] = [
        "😂": "face with tears of joy", "😆": "grinning squinting face", "😁": "beaming face with smiling eyes",
        "😄": "grinning face with smiling eyes", "😃": "grinning face with big eyes", "😅": "grinning face with sweat",
        "😍": "smiling face with heart-eyes", "😘": "face blowing a kiss", "😡": "enraged face", "🙏": "folded hands",
        "👏": "clapping hands", "🙌": "raising hands", "💯": "hundred points", "✅": "check mark button",
        "👌": "ok hand", "💪": "flexed biceps",
        "😮": "face with open mouth", "🤝": "handshake", "😬": "grimacing face",
        "😴": "sleeping face", "🤯": "exploding head", "💀": "skull", "🙃": "upside-down face", "😐": "neutral face",
        "😊": "smiling face with smiling eyes", "😀": "grinning face", "🙂": "slightly smiling face", "😉": "winking face",
        "😎": "smiling face with sunglasses", "🤔": "thinking face", "😢": "crying face", "😭": "loudly crying face",
        "🎉": "party popper", "👀": "eyes", "🔥": "fire", "🥳": "partying face",
        "🫶": "heart hands", "😒": "unamused face", "🤣": "rolling on the floor laughing", "🥰": "smiling face with hearts",
    ]

    static func searchTerm(_ emoji: String) -> String? {
        if let known = pickerNames[emoji] { return known }
        let core = emoji.unicodeScalars.filter { $0.value != 0xFE0F }
        guard core.count == 1, let scalar = core.first, let name = scalar.properties.name,
              scalar.properties.isEmojiPresentation || emoji.unicodeScalars.contains(where: { $0.value == 0xFE0F }) else { return nil }
        return name.lowercased()
    }

    private func popover(_ w: AXUIElement) -> AXUIElement? { first(w, role: "AXPopover", depth: 0) }

    private func inside(_ e: AXUIElement, _ root: AXUIElement) -> Bool {
        var at: AXUIElement? = e
        for _ in 0..<12 {
            guard let cur = at else { return false }
            if CFEqual(cur, root) { return true }
            at = element(cur, kAXParentAttribute)
        }
        return false
    }

    private func pickerGone(_ w: AXUIElement) -> Bool {
        popover(w) == nil && find(w, id: "TapbackPickerCollectionView") == nil && find(w, id: "TranscriptCollectionView") != nil
    }

    private func closePicker(_ w: AXUIElement, _ pid: pid_t) {
        var tries = 0
        while !pickerGone(w) && tries < 4 {
            post(pid, key: 53)
            tries += 1
            usleep(300_000)
        }
        if !pickerGone(w) { _ = frontAndBack { post(pid, key: 53); usleep(300_000) }; tries += 1 }
        if tries > 0 { log("tapback picker closed escapes=\(tries)\(pickerGone(w) ? "" : " STILL OPEN")") }
    }

    private func post(_ pid: pid_t, key: CGKeyCode) {
        for down in [true, false] {
            OwnInput.willPost()
            CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)?.postToPid(pid)
            OwnInput.mark()
            usleep(20_000)
        }
    }

    private func first(_ root: AXUIElement, role: String, depth: Int) -> AXUIElement? {
        if string(root, kAXRoleAttribute) == role { return root }
        guard depth < 6 else { return nil }
        for c in children(root) { if let hit = first(c, role: role, depth: depth + 1) { return hit } }
        return nil
    }

    func frontAndBack(_ work: () -> Void) -> Int? {
        if humanActive() != nil { return nil }
        guard let app = messagesApp() else { return nil }
        let start = Date()
        let previous = Self.frontPid()
        let messages = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(messages, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        let arrive = Date().addingTimeInterval(0.3)
        while !bool(messages, kAXFrontmostAttribute) && Date() < arrive { usleep(5_000) }
        let arrived = bool(messages, kAXFrontmostAttribute)
        if arrived { work() }
        if let previous, previous != app.processIdentifier {
            AXUIElementSetAttributeValue(AXUIElementCreateApplication(previous), kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        }
        return arrived ? Int(Date().timeIntervalSince(start) * 1000) : nil
    }

    private func messagesApp() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MobileSMS").first
    }

    private func window() -> AXUIElement? {
        guard let app = messagesApp() else { return nil }
        let el = AXUIElementCreateApplication(app.processIdentifier)
        return children(el, kAXWindowsAttribute).first { string($0, kAXIdentifierAttribute) == "SceneWindow" }
    }

    private func title(_ el: AXUIElement) -> String? { string(el, kAXTitleAttribute) }

    private func find(_ root: AXUIElement, id: String, depth: Int = 0) -> AXUIElement? {
        if string(root, kAXIdentifierAttribute) == id { return root }
        guard depth < 25 else { return nil }
        for c in children(root) { if let hit = find(c, id: id, depth: depth + 1) { return hit } }
        return nil
    }

    private func children(_ el: AXUIElement, _ attr: String = kAXChildrenAttribute) -> [AXUIElement] {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return [] }
        return v as? [AXUIElement] ?? []
    }

    private func string(_ el: AXUIElement, _ attr: String) -> String? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return nil }
        return v as? String
    }

    private func bool(_ el: AXUIElement, _ attr: String) -> Bool {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success else { return false }
        return (v as? Bool) ?? false
    }

    private func hasAction(_ el: AXUIElement, named: String) -> Bool {
        var names: CFArray?
        guard AXUIElementCopyActionNames(el, &names) == .success, let list = names as? [String] else { return false }
        return list.contains { $0 == named || $0.hasPrefix("Name:\(named)\n") }
    }

    private func element(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success, let v,
              CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    private func perform(_ el: AXUIElement, named: String) -> Bool {
        var names: CFArray?
        guard AXUIElementCopyActionNames(el, &names) == .success, let list = names as? [String] else { return false }
        guard let action = list.first(where: { $0 == named || $0.hasPrefix("Name:\(named)\n") }) else { return false }
        return AXUIElementPerformAction(el, action as CFString) == .success
    }
}
