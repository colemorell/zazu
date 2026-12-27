import Foundation

final class Sender {
    private struct Unsettled { let id: String; let to: String; let after: Int64; let guid: String?; let since: Date }

    static let textWait: TimeInterval = 10
    static let mediaWait: TimeInterval = 30
    static let settleWait: TimeInterval = 120

    var settled: (String, JobResult) -> Void = { _, _ in }

    private let config: Config
    private let store: ChatStore
    private let helper: MessagesHelper
    private let lock = NSLock()
    private var unsettled: [Unsettled] = []
    private var blocked: Set<String> = []
    private var refused = 0

    init(config: Config, store: ChatStore, helper: MessagesHelper) {
        self.config = config
        self.store = store
        self.helper = helper
    }

    func send(id: String, to: String, text: String, mediaURL: String?) -> JobResult {
        guard !text.isEmpty || mediaURL != nil else { return .failed("empty") }
        guard text.utf8.count <= 100_000 else { return .failed("too_long") }
        if config.dryRun {
            log("dry run: would send \(text.count) characters\(mediaURL == nil ? "" : " and a file")")
            return .done(["dryRun": true])
        }
        let start = DispatchTime.now()
        var result = Activity.working { () -> JobResult in
            var words = text.isEmpty ? nil : sendText(id: id, to: to, text)
            if let words, !words.ok, words.final { return words }
            guard let mediaURL else { return words ?? .failed("empty") }
            let media = sendMedia(id: id, to: to, mediaURL)
            guard words != nil else { return media }
            words!.data["media"] = media.ok ? "sent" : media.code ?? "failed"
            return words!
        }
        result.data["ms"] = millis(since: start)
        restartIfRefusing(result)
        return result
    }

    private func sendText(id: String, to: String, _ text: String) -> JobResult {
        if config.linkCards, helper.alive, let link = trailingLink(text), let title = linkTitle(link.url) {
            if !link.words.isEmpty {
                let first = plain(id: id, to: to, link.words, settle: false)
                guard first.ok || first.code == "queued" else { return first }
            }
            return card(id: id, to: to, link.url, title: title)
        }
        return plain(id: id, to: to, text, settle: true)
    }

    private func plain(id: String, to: String, _ text: String, settle: Bool) -> JobResult {
        guard let before = store.maxRow() else { return .failed("db_unread") }
        switch Messages.send(text, to: to) {
        case .refused: return .failed("refused")
        case .unsure: return JobResult(ok: false, code: "timeout")
        case .ok: break
        }
        let (row, state) = store.outgoing(after: before, to: to, attachment: false, within: Self.textWait)
        let guid = row.flatMap(store.guid)
        return outcome(state, id: settle ? id : nil, to: to, after: before, guid: guid)
    }

    private func card(id: String, to: String, _ url: String, title: String) -> JobResult {
        guard let before = store.maxRow() else { return .failed("db_unread") }
        let r = helper.call("linkCard", ["handle": to, "url": url, "title": title], timeout: 3)
        if let r, !r.done {
            log("link card not sent why=\(r.why ?? "refused"): sending the plain link")
            return plain(id: id, to: to, url, settle: true)
        }
        let guid = r?.string("guid").flatMap { $0.isEmpty ? nil : $0 }
        let (row, state) = guid.map { store.outgoing(guid: $0, within: Self.textWait) }
            ?? store.outgoing(after: before, to: to, attachment: nil, within: 5)
        if r == nil, state == .missing { return plain(id: id, to: to, url, settle: true) }
        var result = outcome(state, id: id, to: to, after: before, guid: guid ?? row.flatMap(store.guid))
        result.data["linkCard"] = true
        return result
    }

    private func outcome(_ state: ChatStore.SendState, id: String?, to: String, after: Int64, guid: String?) -> JobResult {
        let data: [String: Any] = guid.map { ["guid": $0] } ?? [:]
        switch state {
        case .sent:
            unblock(to)
            return .done(data)
        case .failed(let code):
            log("not delivered: Messages error \(code)")
            return .failed("undelivered", data)
        case .queued, .missing:
            if let id {
                lock.lock()
                unsettled.append(Unsettled(id: id, to: to, after: after, guid: guid, since: Date()))
                lock.unlock()
            }
            return JobResult(ok: false, code: "queued", final: false, data: data)
        }
    }

    func settle() {
        lock.lock()
        let open = unsettled
        lock.unlock()
        for u in open {
            let (row, state) = u.guid.map { store.outgoing(guid: $0, within: 0) }
                ?? store.outgoing(after: u.after, to: u.to, attachment: false, within: 0)
            let late = Date().timeIntervalSince(u.since) >= Self.settleWait
            guard state.settled || late else { continue }
            let guid = u.guid ?? row.flatMap(store.guid)
            let data: [String: Any] = guid.map { ["guid": $0] } ?? [:]
            if state == .sent { unblock(u.to) }
            lock.lock()
            unsettled.removeAll { $0.id == u.id }
            lock.unlock()
            settled(u.id, state == .sent ? .done(data) : .failed(state.settled ? "undelivered" : "undelivered_late", data))
        }
    }

    private func sendMedia(id: String, to: String, _ url: String) -> JobResult {
        lock.lock()
        let stuck = blocked.contains(to)
        lock.unlock()
        if stuck { return .failed("media_blocked") }
        guard let file = download(url) else { return .failed("media_download") }
        guard let before = store.maxRow() else { return .failed("db_unread") }
        switch Messages.send(file: file, to: to) {
        case .refused: return .failed("refused")
        case .unsure: return .failed("timeout")
        case .ok: break
        }
        let (row, state) = store.outgoing(after: before, to: to, attachment: true, within: Self.mediaWait)
        switch state {
        case .sent: return .done(row.flatMap(store.guid).map { ["guid": $0] } ?? [:])
        case .missing: return .failed("media_not_attached")
        case .failed, .queued:
            lock.lock()
            blocked.insert(to)
            lock.unlock()
            return .failed(state == .queued ? "media_queued" : "media_undelivered")
        }
    }

    private func unblock(_ to: String) {
        lock.lock()
        blocked.remove(to)
        lock.unlock()
    }

    private func restartIfRefusing(_ r: JobResult) {
        let media = r.data["media"] as? String
        refused = r.code == "refused" || [r.code, media].contains("media_not_attached") ? refused + 1 : 0
        guard refused >= 3 else { return }
        refused = 0
        log("restarting Messages after 3 refused sends")
        Messages.restart()
    }

    private func download(_ url: String) -> String? {
        let types = ["image/jpeg": "jpg", "image/png": "png", "image/gif": "gif", "image/heic": "heic",
                     "text/vcard": "vcf", "text/x-vcard": "vcf", "application/pdf": "pdf"]
        guard let u = URL(string: url), u.scheme == "https" || Config.isLoopback(u),
              let got = LimitedFetch.file(url, types: Array(types.keys), limit: 10_000_000, seconds: 20),
              let ext = types[got.type] else { return nil }
        try? FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        let path = mediaDir.appendingPathComponent("\(UUID().uuidString).\(ext)")
        return (try? got.data.write(to: path, options: .atomic)) != nil ? path.path : nil
    }

    static func sweepMedia() {
        let files = (try? FileManager.default.contentsOfDirectory(at: mediaDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for f in files {
            let at = (try? f.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
            if Date().timeIntervalSince(at) > 3600 { try? FileManager.default.removeItem(at: f) }
        }
    }
}
