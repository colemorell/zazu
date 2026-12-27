import Foundation

final class Chat {
    static let actionLimit: TimeInterval = 60

    let ui = MessagesUI()
    let queue = DispatchQueue(label: "zazu.ui")
    private let config: Config
    private let store: ChatStore
    private let helper: MessagesHelper
    private let contacts: Contacts?
    private var nameShared: Set<String> = []
    private var helperRefusedPid: pid_t?

    init(config: Config, store: ChatStore, helper: MessagesHelper, contacts: Contacts?) {
        self.config = config
        self.store = store
        self.helper = helper
        self.contacts = contacts
        ui.onTitleMismatch = { contacts?.invalidate() }
        ui.viaHelper = { cmd, handle, on in
            guard let r = helper.call(cmd, ["handle": handle, "on": on], timeout: 1) else { return false }
            return r.found && r.done
        }
    }

    func known(_ handle: String) -> MessagesUI.Chat? {
        guard MessagesUI.trusted, let name = contacts?.uniqueName(for: handle) else { return nil }
        return MessagesUI.Chat(handle: handle, name: name)
    }

    func opened(by m: Inbound) {
        guard !config.dryRun else { return }
        contacts?.ensure(m.from)
        queue.async { [self] in
            shareName(m.from)
            let named = known(m.from)
            let chat = named ?? MessagesUI.Chat(handle: m.from, name: "")
            let mayTouch = named != nil && !ScreenLock.isLocked()
            guard helper.alive || mayTouch else { return }
            Activity.working {
                let read = config.readReceipts && ui.markRead(chat, uiFallback: mayTouch)
                let typing = config.typing && m.reaction == nil && ui.startTyping(chat, uiFallback: mayTouch)
                log("chat read=\(read) typing=\(typing)")
            }
        }
    }

    func stopTyping(_ handle: String) {
        guard !config.dryRun else { return }
        ui.stopTyping(for: handle)
    }

    func typing(_ on: Bool, _ handle: String, _ done: @escaping (JobResult) -> Void) {
        if config.dryRun { return done(.done(["dryRun": true])) }
        queue.async { [self] in
            guard on else { ui.stopTyping(for: handle); return done(.done()) }
            let named = known(handle)
            let mayTouch = named != nil && !ScreenLock.isLocked()
            guard helper.alive || mayTouch else { return done(.failed(unreachable(named))) }
            let ok = Activity.working {
                ui.startTyping(named ?? MessagesUI.Chat(handle: handle, name: ""), uiFallback: mayTouch)
            }
            done(ok ? .done() : .failed("not_shown"))
        }
    }

    private func shareName(_ handle: String) {
        guard config.shareName, !nameShared.contains(handle), helper.alive,
              let r = helper.call("shareName", ["handle": handle], timeout: 1) else { return }
        if r.done || r.why == "already" { nameShared.insert(handle) }
        log("name shared=\(r.done) why=\(r.why ?? "-")")
    }

    private func unreachable(_ chat: MessagesUI.Chat?) -> String {
        !MessagesUI.trusted ? "no_accessibility" : chat == nil ? "no_contact_name" : "screen_locked"
    }

    func react(_ raw: String, on guid: String, in handle: String, _ done: @escaping (JobResult) -> Void) {
        if config.dryRun { return done(.done(["dryRun": true])) }
        let emoji = Tapback.normalized(raw)
        let asked = Date()
        queue.async { [self] in
            defer { ui.stopTyping(for: handle) }
            done(Activity.working { place(emoji, on: guid, in: handle, asked: asked) })
        }
    }

    private func place(_ emoji: String, on guid: String, in handle: String, asked: Date) -> JobResult {
        guard Date().timeIntervalSince(asked) <= Self.actionLimit else { return .failed("stale") }
        guard let before = store.maxRow() else { return .failed("db_unread") }
        guard let target = store.target(guid: guid, handle: handle) else { return .failed("not_found") }
        if let had = store.ourReaction(after: 0, on: guid, within: 0), Tapback.matches(had, emoji) { return .done(["already": true]) }

        if let result = viaHelper(emoji, on: guid, target: target, in: handle, after: before) { return result }

        let named = known(handle)
        guard let named, !ScreenLock.isLocked() else { return .failed(unreachable(named)) }
        guard SendGate.shared.beginPicker(claimedAt: asked) != nil else { return .failed("send_busy") }
        let (outcome, path) = ui.react(emoji, to: target, in: named)
        SendGate.shared.endPicker()
        log("tapback via=ui outcome=\(outcome.rawValue) path=\(path)")
        guard outcome == .pressed else { return .failed(outcome.rawValue) }
        guard let landed = store.ourReaction(after: before, on: guid, within: 5) else { return .failed("not_verified") }
        if Tapback.matches(landed, emoji) { return .done(["via": "ui"]) }
        guard (2000...2006).contains(landed.type), let wrong = Tapback.name(landed.type, emoji: landed.emoji) else {
            return .failed("not_verified")
        }
        guard SendGate.shared.beginPicker(claimedAt: .distantPast) != nil else { return .failed("wrong_emoji_left") }
        let pressed = ui.takeBack(Tapback.normalized(wrong), from: target, in: named)
        SendGate.shared.endPicker()
        let gone = pressed && (store.ourReaction(after: before, on: guid, within: 5).map { $0.type >= 3000 } ?? false)
        return .failed(gone ? "not_verified" : "wrong_emoji_left")
    }

    private func viaHelper(_ emoji: String, on guid: String, target: ChatStore.Target, in handle: String, after: Int64) -> JobResult? {
        let type = Tapback.type(emoji)
        let pid = MessagesHelper.messagesPid()
        guard type != Tapback.custom, helper.alive, helperRefusedPid != pid || pid == nil else { return nil }
        let r = helper.call("tapback", ["handle": handle, "guid": guid, "type": type,
                                        "partLength": max(1, (target.text as NSString).length)], timeout: 3)
        let refused = r.map { !$0.found || !$0.done } ?? false
        log("tapback via=helper why=\(r == nil ? "timeout" : refused ? r?.why ?? "refused" : "done")")
        if let landed = store.ourReaction(after: after, on: guid, within: refused ? 1 : 5) {
            return Tapback.matches(landed, emoji) ? .done(["via": "helper"]) : .failed("not_verified")
        }
        guard r != nil else { return .failed("helper_timeout") }
        guard refused else { return .failed("not_verified") }
        helperRefusedPid = pid
        return nil
    }
}
