import Foundation

final class Sharing {
    private static let every: TimeInterval = 5
    private let config: Config
    private let store: ChatStore
    private let server: Server
    private let helper: MessagesHelper
    private let onJobs: ([[String: Any]]) -> Void
    private var lastRow: Int64
    private var known: Set<String>? = (State.get("sharing") as [String]?).map(Set.init)
    private var pending: [String: (started: Bool, first: Date, id: String)] = [:]
    private var told: [String: (started: Bool, at: Date)] = [:]
    private var fileAt: Date?
    private var polledAt = Date.distantPast
    private var quietUntil = Date.distantPast
    private var messagesPid: pid_t?
    private var retryAt = Date.distantPast

    init(config: Config, store: ChatStore, server: Server, helper: MessagesHelper, onJobs: @escaping ([[String: Any]]) -> Void) {
        self.config = config
        self.store = store
        self.server = server
        self.helper = helper
        self.onJobs = onJobs
        lastRow = (State.get("lastShareRow") as NSNumber?)?.int64Value ?? store.maxRow() ?? 0
        State.set(["lastShareRow": lastRow])
    }

    func pass() {
        guard config.location, Date() >= retryAt else { return }
        if let top = store.maxRow(), top < lastRow { lastRow = top }
        for s in store.shares(after: lastRow) {
            if s.theirs, config.allows(s.handle) {
                guard tell(s.guid.isEmpty ? "share-\(s.row)" : s.guid, bareHandle(s.handle), started: s.started, at: s.at, source: "messages") else { return }
            }
            lastRow = s.row
            State.set(["lastShareRow": lastRow])
        }
        poll()
    }

    private func tell(_ id: String, _ handle: String, started: Bool, at: Date, source: String) -> Bool {
        if let last = told[handle], last.started == started, abs(last.at.timeIntervalSinceNow) < 120 { return true }
        let reply = server.post("events", ["type": "share", "id": id, "from": handle, "started": started,
                                           "at": iso8601.string(from: at), "source": source])
        log("event type=share started=\(started) source=\(source) status=\(reply.map { String($0.status) } ?? "unreachable")")
        guard let reply, !reply.retryable else { retryAt = Date().addingTimeInterval(30); return false }
        told[handle] = (started, Date())
        onJobs(reply.jobs)
        return true
    }

    private func poll() {
        let file = MessagesHelper.dir.appendingPathComponent("sharing.json").path
        let at = (try? FileManager.default.attributesOfItem(atPath: file))?[.modificationDate] as? Date
        let changed = at != nil && at != fileAt
        fileAt = at
        guard changed || Date().timeIntervalSince(polledAt) >= (pending.isEmpty ? Self.every : 1.5) else { return }
        polledAt = Date()
        guard helper.alive, let r = helper.call("sharing", timeout: 1.5), r.ok, r.flag("listLoaded"),
              let list = r["handles"] as? [String] else { pending = [:]; return }
        let pid = MessagesHelper.messagesPid()
        if pid != messagesPid {
            messagesPid = pid
            quietUntil = Date().addingTimeInterval(20)
        }
        guard Date() >= quietUntil else { pending = [:]; return }
        let now = Set(list.map(bareHandle).filter(config.allows))
        guard var next = known else { return remember(now) }
        let gone = next.subtracting(now)
        if next.count >= 3, gone.count * 2 > next.count { pending = [:]; return }
        var changes: [String: Bool] = [:]
        now.subtracting(next).forEach { changes[$0] = true }
        gone.forEach { changes[$0] = false }
        pending = pending.filter { changes[$0.key] == $0.value.started }
        for (handle, started) in changes {
            guard let seen = pending[handle] else { pending[handle] = (started, Date(), "share-\(UUID().uuidString)"); continue }
            guard Date().timeIntervalSince(seen.first) >= 4, tell(seen.id, handle, started: started, at: Date(), source: "findmy") else { continue }
            pending[handle] = nil
            if started { next.insert(handle) } else { next.remove(handle) }
        }
        if next != known { remember(next) }
    }

    private func remember(_ now: Set<String>) {
        known = now
        State.set(["sharing": now.sorted()])
    }
}
