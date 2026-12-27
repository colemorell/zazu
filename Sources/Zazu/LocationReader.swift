import Foundation

final class LocationReader {
    private struct Fix { var fields: [String: Any]; let at: Date; let accuracy: Double? }

    private static let recent: TimeInterval = 300
    private static let budget: TimeInterval = 40
    private static let fineAccuracy: Double = 400
    private static let refreshGap: TimeInterval = 20
    private static let shortestShare: TimeInterval = 3600
    private static let refreshHold: TimeInterval = 65

    private let config: Config
    private let store: ChatStore
    private let helper: MessagesHelper
    private let chat: Chat
    private let panel: ContactLocation
    private let shallow = FindMyShallow()
    private let screen = DispatchQueue(label: "zazu.location.screen")
    private let lock = NSLock()
    private var refreshedAt: [String: Date] = [:]
    private var requesting: Set<String> = []

    init(config: Config, store: ChatStore, helper: MessagesHelper, chat: Chat) {
        self.config = config
        self.store = store
        self.helper = helper
        self.chat = chat
        panel = ContactLocation(ui: chat.ui, cap: RequestCap(store: store))
        panel.inviter = { [weak self] in self?.askForCard($0, dry: $1) ?? "off" }
    }

    func shares(_ handle: String) -> Bool {
        guard config.location, config.allows(handle) else { return false }
        if let r = helper.call("location", ["handle": handle], timeout: 1.5), r.ok, r.flag("listLoaded") { return r.flag("sharing") }
        return store.sharingSince(handle: handle) != nil
    }

    private func listed(_ handle: String) -> Bool {
        helper.call("location", ["handle": handle], timeout: 1.5).map { $0.ok && $0.flag("listLoaded") } ?? false
    }

    private func mayHaveEnded(_ handle: String) -> Bool {
        guard !listed(handle), let since = store.sharingSince(handle: handle) else { return false }
        return Date().timeIntervalSince(since) > Self.shortestShare
    }

    func read(_ handle: String, wait: TimeInterval) -> JobResult {
        guard config.location else { return .failed("location_off") }
        guard shares(handle) else { return .failed("not_sharing") }
        if config.dryRun { return .failed("dry_run") }
        return Activity.working {
            let first = look(handle)
            guard !first.ok, first.code == "no_fix", wait > 0 else { return first }
            return awaitFirstFix(handle, until: Date().addingTimeInterval(wait))
        }
    }

    private func look(_ handle: String) -> JobResult {
        if let fix = cached(handle) { return result(fix) }
        if let fix = live(handle, newerThan: Date().addingTimeInterval(-Self.recent)) { return result(fix) }
        if helper.alive {
            refresh(handle)
            if let fix = waitFor(handle, seconds: 6) { return result(fix) }
        }
        return screen.sync { onScreen(handle) }
    }

    private func onScreen(_ handle: String) -> JobResult {
        let end = Date().addingTimeInterval(Self.budget)
        let stale = { Date() >= end || ScreenLock.isLocked() }
        guard !ScreenLock.isLocked() else { return .failed("no_fix", ["why": "screen_locked"]) }
        let nudged = chat.queue.sync { shallow.fetch(isStale: stale) }
        if nudged, helper.alive, let fix = waitFor(handle, seconds: 8) { return result(fix) }
        guard let named = chat.known(handle) else { return .failed("no_fix", ["why": "no_contact_name"]) }
        guard shares(handle) else { return .failed("not_sharing") }
        let maps = MapsLocation(isStale: stale)
        defer { maps.restartIfMarked() }
        if let fix = maps.read(name: named.name, handle: handle) {
            return shares(handle) ? .done(fix.fields) : .failed("not_sharing")
        }
        guard shares(handle) else { return .failed("not_sharing") }
        let (seen, note) = chat.queue.sync { (stale() ? ContactLocation.Read.unknown : panel.read(chat: named), panel.lastNote) }
        switch seen {
        case .location(let place): return shares(handle) ? .done(place.fields) : .failed("not_sharing")
        case .notSharing: return .failed("no_fix", ["why": "nothing_shown"])
        case .unknown: return .failed("no_fix", ["why": note])
        }
    }

    private func awaitFirstFix(_ handle: String, until: Date) -> JobResult {
        guard helper.alive else { return .failed("no_fix", ["why": "helper_down"]) }
        let tracked = helper.call("track", ["handle": handle], timeout: 1.5)?.done == true
        defer { if tracked { _ = helper.call("track", ["handle": handle, "stop": true], timeout: 1.5) } }
        var next = Date().addingTimeInterval(30)
        while Date() < until {
            if let fix = cached(handle) { return result(fix) }
            guard shares(handle) else { return .failed("not_sharing") }
            if Date() >= next {
                next = Date().addingTimeInterval(120)
                if let fix = live(handle, newerThan: Date().addingTimeInterval(-Self.recent)) { return result(fix) }
                refresh(handle)
            }
            sleep(1)
        }
        return .failed("no_fix", ["why": "timeout"])
    }

    private func result(_ fix: Fix) -> JobResult {
        log("location source=findmy age_s=\(Int(Date().timeIntervalSince(fix.at))) accuracy_m=\(fix.accuracy.map { String(Int($0)) } ?? "-")")
        return .done(fix.fields)
    }

    private func waitFor(_ handle: String, seconds: TimeInterval) -> Fix? {
        let until = Date().addingTimeInterval(seconds)
        var coarse: Fix?
        while Date() < until {
            if let fix = cached(handle) {
                if let a = fix.accuracy, a <= Self.fineAccuracy { return fix }
                coarse = fix
            }
            usleep(250_000)
        }
        return coarse
    }

    private func cached(_ handle: String) -> Fix? {
        guard let r = helper.call("location", ["handle": handle], timeout: 1.5), r.ok, r.flag("listLoaded"), r.flag("sharing"), r.found,
              let lat = r["lat"] as? Double, let lng = r["lng"] as? Double, let ms = (r["atMs"] as? NSNumber)?.doubleValue else { return nil }
        let at = Date(timeIntervalSince1970: ms / 1000)
        guard (-60..<Self.recent).contains(Date().timeIntervalSince(at)) else { return nil }
        var fix = plain(lat: lat, lng: lng, accuracy: (r["accuracyM"] as? NSNumber)?.doubleValue, at: at)
        let street = [r.string("streetAddress"), r.string("streetName")].compactMap { $0 }.first
        let parts = [street, r.string("locality"), r.string("stateCode")].compactMap { $0 }
        if let address = street != nil ? parts.joined(separator: ", ") : r.string("address") { fix.fields["address"] = address }
        if let first = r.string("firstLine"), let street, !first.localizedCaseInsensitiveContains(street),
           !street.localizedCaseInsensitiveContains(first), first != r.string("locality") { fix.fields["place"] = first }
        return fix
    }

    private func live(_ handle: String, newerThan: Date) -> Fix? {
        let seconds: TimeInterval = 12
        let args: [String: Any] = ["handle": handle, "seconds": seconds,
                                   "newerThanMs": Int64(newerThan.timeIntervalSince1970 * 1000)]
        guard let r = helper.call("fmlLive", args, timeout: 1.5), r.done, let asked = r["askedMs"] as? Double else { return nil }
        let until = Date().addingTimeInterval(seconds + 2)
        while Date() < until {
            usleep(200_000)
            guard let s = helper.call("fmlLiveStatus", ["handle": handle], timeout: 1), s.done, s["askedMs"] as? Double == asked else { continue }
            guard s.found, shares(handle), let lat = s["lat"] as? Double, let lng = s["lng"] as? Double,
                  let ms = (s["atMs"] as? NSNumber)?.doubleValue else { return nil }
            return cached(handle) ?? plain(lat: lat, lng: lng, accuracy: (s["accuracyM"] as? NSNumber)?.doubleValue,
                                           at: Date(timeIntervalSince1970: ms / 1000))
        }
        return nil
    }

    private func plain(lat: Double, lng: Double, accuracy: Double?, at: Date) -> Fix {
        var fields: [String: Any] = ["lat": lat, "lng": lng, "at": iso8601.string(from: at), "live": true, "source": "findmy"]
        let known = accuracy.flatMap { $0 > 0 ? $0 : nil }
        if let known { fields["accuracyM"] = known }
        return Fix(fields: fields, at: at, accuracy: known)
    }

    private func refresh(_ handle: String) {
        lock.lock()
        if let at = refreshedAt[handle], Date().timeIntervalSince(at) < Self.refreshGap { lock.unlock(); return }
        let at = Date()
        refreshedAt[handle] = at
        lock.unlock()
        guard helper.call("fmlRefresh", ["handle": handle], timeout: 1.5)?.done == true else {
            _ = helper.call("refresh", ["handle": handle], timeout: 1.5)
            return
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.refreshHold) { [self] in
            lock.lock()
            let latest = refreshedAt[handle] == at
            lock.unlock()
            if latest { _ = helper.call("fmlRefresh", ["handle": handle, "stop": true], timeout: 1.5) }
        }
    }

    func request(_ handle: String, explicit: Bool) -> JobResult {
        guard config.location else { return .failed("location_off") }
        let doubtful = mayHaveEnded(handle)
        if shares(handle), !doubtful { return .failed("already_sharing") }
        if config.dryRun { return .done(["dryRun": true]) }
        lock.lock()
        let fresh = requesting.insert(handle).inserted
        lock.unlock()
        guard fresh else { return .failed("under_way") }
        defer { lock.lock(); requesting.remove(handle); lock.unlock() }
        let asked = Date()
        let inTime = { Date().timeIntervalSince(asked) <= 50 }
        return Activity.working {
            chat.queue.sync {
                guard inTime() else { return .failed("stale") }
                if shares(handle) {
                    guard doubtful, let named = chat.known(handle), !ScreenLock.isLocked(),
                          case .notSharing = panel.read(chat: named), inTime() else { return .failed("already_sharing") }
                }
                guard let top = store.maxRow() else { return .failed("db_unread") }
                let sent = panel.request(handle: handle, chat: chat.known(handle), explicit: explicit, fresh: inTime) {
                    self.store.outgoingFindMy(after: top, to: handle, within: $0)
                }
                guard sent else { return .failed(panel.lastNote) }
                if case .failed = store.outgoingFindMy(after: top, to: handle, within: 5) { return .failed("undelivered") }
                return .done()
            }
        }
    }

    private func askForCard(_ handle: String, dry: Bool) -> String? {
        guard helper.alive else { return "off" }
        guard let r = helper.call("askCard", ["handle": handle, "dry": dry], timeout: 2) else { return "helper_timeout" }
        if dry { return r.why == "dry_ok" ? nil : r.why ?? "refused" }
        guard r.flag("started") else { return r.why ?? "refused" }
        let until = Date().addingTimeInterval(8)
        while Date() < until {
            usleep(100_000)
            guard let s = helper.call("askCardStatus", timeout: 1), s.string("state") == "finished" else { continue }
            return s.done ? nil : s.why ?? "no_card"
        }
        return "helper_timeout"
    }
}
