import Foundation

final class Inbox {
    private let config: Config
    private let store: ChatStore
    private let server: Server
    private let voice: VoiceNotes?
    private let onMessage: (Inbound) -> Void
    private let onJobs: ([[String: Any]]) -> Void
    private var lastRow: Int64
    private var done: Set<Int64>
    private var opened: Set<Int64> = []
    private var retryAt = Date.distantPast
    private var retryWait: TimeInterval = 1
    private var refused: [Int64: (tries: Int, next: Date)] = [:]
    private var lowSince: (row: Int64, at: Date)?

    init?(config: Config, store: ChatStore, server: Server, voice: VoiceNotes?,
          onMessage: @escaping (Inbound) -> Void, onJobs: @escaping ([[String: Any]]) -> Void) {
        guard let top = store.maxRow() else { return nil }
        self.config = config
        self.store = store
        self.server = server
        self.voice = voice
        self.onMessage = onMessage
        self.onJobs = onJobs
        lastRow = (State.get("lastRow") as NSNumber?)?.int64Value ?? top
        done = Set((State.get("doneRows") as [NSNumber]? ?? []).map(\.int64Value))
        save()
    }

    func pass() {
        guard Date() >= retryAt else { return }
        resetIfRestarted()
        guard let messages = store.inbound(after: lastRow), let reactions = store.reactions(after: lastRow) else { return }
        let pages = [messages, reactions]
        let end = pages.filter { $0.count >= ChatStore.page }.compactMap(\.last?.row).min() ?? .max
        let found = pages.joined().filter { $0.row <= end }.sorted { $0.row < $1.row }
        var held: Set<String> = []
        let before = (lastRow, done)
        for m in found where !done.contains(m.row) && !held.contains(m.from) {
            let empty = m.text.isEmpty && m.attachment == nil && m.reaction == nil
            guard config.allows(m.from), !m.guid.isEmpty, !empty else { done.insert(m.row); continue }
            if opened.insert(m.row).inserted { onMessage(m) }
            guard let body = event(m) else { held.insert(m.from); continue }
            if let r = refused[m.row], Date() < r.next { held.insert(m.from); continue }
            guard let reply = post(body) else { break }
            guard !reply.retryable else {
                let tries = (refused[m.row]?.tries ?? 0) + 1
                refused[m.row] = (tries, Date().addingTimeInterval(min(pow(2, Double(tries)), 60)))
                held.insert(m.from)
                continue
            }
            refused[m.row] = nil
            done.insert(m.row)
            opened.remove(m.row)
            voice?.forget(row: m.row)
        }
        refused = refused.filter { r in found.contains { $0.row == r.key } }
        for m in found {
            guard done.contains(m.row) else { break }
            lastRow = m.row
            done.remove(m.row)
        }
        if before.0 != lastRow || before.1 != done { save() }
    }

    private func event(_ m: Inbound) -> [String: Any]? {
        var body: [String: Any] = ["type": m.reaction == nil ? "message" : "reaction", "id": m.guid, "from": m.from,
                                   "text": m.text, "at": iso8601.string(from: m.at)]
        if let reaction = m.reaction { body.merge(reaction) { $1 } }
        if let kind = m.attachment { body["attachment"] = ["kind": kind] }
        guard m.isAudio, let voice else { return body }
        guard let heard = voice.peek(row: m.row) else {
            voice.start(row: m.row, file: { self.store.audioFile(message: m.row) }, apple: { self.store.appleTranscript(message: m.row) })
            return nil
        }
        body["text"] = heard.transcript ?? ""
        var note: [String: Any] = ["transcribed": heard.transcript != nil]
        if let ms = heard.durationMs { note["durationMs"] = ms }
        if let why = heard.reason { note["why"] = why }
        body["voice"] = note
        return body
    }

    private func post(_ body: [String: Any]) -> Server.Reply? {
        let reply = server.post("events", body)
        log("event type=\(body["type"] ?? "-") status=\(reply.map { String($0.status) } ?? "unreachable")")
        guard let reply else {
            retryAt = Date().addingTimeInterval(retryWait)
            retryWait = min(retryWait * 2, 60)
            return nil
        }
        retryWait = 1
        if reply.ok, body["type"] as? String == "message", let from = body["from"] as? String { Pace.shared.heard(from) }
        onJobs(reply.jobs)
        return reply
    }

    private func resetIfRestarted() {
        guard let top = store.maxRow(), top < lastRow else { lowSince = nil; return }
        guard let low = lowSince, low.row == top else { lowSince = (top, Date()); return }
        guard Date().timeIntervalSince(low.at) >= 5 else { return }
        log("chat.db started over: reading from its end")
        lastRow = top
        done = []
        lowSince = nil
        save()
    }

    private func save() { State.set(["lastRow": lastRow, "doneRows": done.sorted()]) }
}
