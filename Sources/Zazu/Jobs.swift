import Foundation

struct JobResult {
    var ok: Bool
    var code: String?
    var final = true
    var data: [String: Any] = [:]

    static func done(_ data: [String: Any] = [:]) -> JobResult { JobResult(ok: true, data: data) }
    static func failed(_ code: String, _ data: [String: Any] = [:]) -> JobResult { JobResult(ok: false, code: code, data: data) }
}

final class Jobs {
    private let config: Config
    private let server: Server
    private let sender: Sender
    private let chat: Chat
    private let location: LocationReader
    private let sending = DispatchQueue(label: "zazu.sending")
    private let locating = DispatchQueue(label: "zazu.locating", attributes: .concurrent)
    private let phone = DispatchQueue(label: "zazu.phone")
    private let lock = NSLock()
    private var seen: [String] = State.get("jobsSeen") ?? []
    private var lastWord = ""
    private var closed: Set<String> = []

    init(config: Config, server: Server, sender: Sender, chat: Chat, location: LocationReader) {
        self.config = config
        self.server = server
        self.sender = sender
        self.chat = chat
        self.location = location
        sender.settled = { [weak self] id, result in self?.finish(id, result) }
    }

    func poll() {
        DispatchQueue.global().async { [self] in
            while true {
                let reply = server.get("jobs")
                let word = reply.map { "status=\($0.status)" } ?? "unreachable"
                if word != lastWord { log("server \(word)"); lastWord = word }
                accept(reply?.jobs ?? [])
                Thread.sleep(forTimeInterval: reply?.ok == true ? Pace.shared.wait : 3)
            }
        }
    }

    func accept(_ jobs: [[String: Any]]) {
        for job in jobs {
            guard let id = job["id"] as? String, Self.plain(id), let type = job["type"] as? String else {
                log("job refused: no usable id or type")
                continue
            }
            guard isNew(id) else { continue }
            if type == "phoneLocation" { setPhone(id, job); continue }
            guard let to = job["to"] as? String, !to.isEmpty else { finish(id, .failed("no_recipient")); continue }
            guard isHandle(bareHandle(to)) else { finish(id, .failed("bad_recipient")); continue }
            guard config.allows(to) else { finish(id, .failed("not_allowed")); continue }
            run(type, id: id, to: bareHandle(to), job)
        }
    }

    private func run(_ type: String, id: String, to: String, _ job: [String: Any]) {
        let end = { [weak self] (r: JobResult) in self?.finish(id, r) ?? () }
        switch type {
        case "send":
            Pace.shared.answered(to)
            chat.stopTyping(to)
            sending.async { end(self.sender.send(id: id, to: to, text: job["text"] as? String ?? "", mediaURL: job["mediaUrl"] as? String)) }
        case "react":
            guard let guid = job["target"] as? String, let emoji = job["emoji"] as? String, !emoji.isEmpty else { return end(.failed("bad_job")) }
            Pace.shared.answered(to)
            chat.react(emoji, on: guid, in: to, end)
        case "typing":
            chat.typing(job["on"] as? Bool ?? true, to, end)
        case "location":
            guard config.location else { return end(.failed("location_off")) }
            let wait = min(600, max(0, (job["waitSeconds"] as? NSNumber)?.doubleValue ?? 0))
            locating.async { end(self.location.read(to, wait: wait)) }
        case "requestLocation":
            guard config.location else { return end(.failed("location_off")) }
            locating.async { end(self.location.request(to, explicit: job["explicit"] as? Bool ?? false)) }
        default:
            end(.failed("unknown_type"))
        }
    }

    private func setPhone(_ id: String, _ job: [String: Any]) {
        guard config.phoneLocation else { return finish(id, .failed("phone_location_off")) }
        guard let point = PhoneLocation.point(job) else { return finish(id, .failed("bad_job")) }
        if config.dryRun { return finish(id, .done(["dryRun": true])) }
        phone.async { self.finish(id, PhoneLocation.move(to: point)) }
    }

    private func finish(_ id: String, _ r: JobResult, attempt: Int = 0) {
        lock.lock()
        let late = !r.final && closed.contains(id)
        if r.final { closed.insert(id) }
        lock.unlock()
        guard !late else { return }
        if attempt == 0 { log("job \(id) ok=\(r.ok) code=\(r.code ?? "-") final=\(r.final)") }
        let body = r.data.merging(["ok": r.ok, "final": r.final, "code": r.code ?? NSNull()]) { $1 }
        DispatchQueue.global().async { [self] in
            let reply = server.post("jobs/\(id)/result", body)
            guard reply?.retryable ?? true else { return }
            let waits: [TimeInterval] = [1, 4, 16, 64, 256]
            guard attempt < waits.count else { return log("job \(id) result given up") }
            DispatchQueue.global().asyncAfter(deadline: .now() + waits[attempt]) { self.finish(id, r, attempt: attempt + 1) }
        }
    }

    private func isNew(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !seen.contains(id) else { return false }
        seen = Array((seen + [id]).suffix(500))
        State.set(["jobsSeen": seen])
        return true
    }

    private static func plain(_ id: String) -> Bool {
        (1...128).contains(id.count) && id != "." && id != ".."
            && id.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-._~".unicodeScalars.contains($0)) }
    }
}

final class Pace {
    static let shared = Pace()
    private let lock = NSLock()
    private var waiting: [String: Date] = [:]
    private var busyAt = Date.distantPast

    func heard(_ handle: String) {
        lock.lock()
        waiting[handle] = Date()
        busyAt = Date()
        lock.unlock()
    }

    func answered(_ handle: String) {
        lock.lock()
        waiting[handle] = nil
        busyAt = Date()
        lock.unlock()
    }

    var replying: Bool {
        lock.lock()
        defer { lock.unlock() }
        waiting = waiting.filter { Date().timeIntervalSince($0.value) < 60 }
        return !waiting.isEmpty || Date().timeIntervalSince(busyAt) < 20
    }

    var wait: TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        if waiting.values.contains(where: { Date().timeIntervalSince($0) < 60 }) { return 0.5 }
        return Date().timeIntervalSince(busyAt) < 60 ? 1 : 2
    }
}
