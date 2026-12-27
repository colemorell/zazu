import CryptoKit
import AppKit

final class MessagesHelper {
    static let version = "1"
    static let dir = URL(fileURLWithPath: "/private/var/tmp/com.apple.messages/zazu-bridge")
    let dylib: URL
    private let location: Bool
    private let statePath: URL
    static let retryEvery: TimeInterval = 600
    static let maxFailures = 3
    static let idleNeeded: TimeInterval = 30

    init(dylib: URL, wanted: Bool, location: Bool) {
        self.dylib = dylib
        self.location = location
        statePath = support.appendingPathComponent("helper-state.json")
        let blocked = wanted && Doctor.systemIntegrityProtection() == true
        enabled = wanted && !blocked && FileManager.default.fileExists(atPath: dylib.path)
        if blocked { log("helper not used: System Integrity Protection is on") }
    }

    let enabled: Bool

    private static func isOurs(_ dir: URL) -> Bool {
        var s = stat()
        return lstat(dir.path, &s) == 0 && s.st_mode & S_IFMT == S_IFDIR && s.st_uid == getuid() && s.st_mode & 0o022 == 0
    }

    private func beat() -> (pid: pid_t, ageMs: Double, current: Bool)? {
        guard Self.isOurs(Self.dir.deletingLastPathComponent()), Self.isOurs(Self.dir), let d = try? Data(contentsOf: Self.dir.appendingPathComponent("hb.json")),
              let hb = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let pid = (hb["pid"] as? NSNumber)?.int32Value, let at = (hb["at"] as? NSNumber)?.doubleValue else { return nil }
        return (pid, Date().timeIntervalSince1970 * 1000 - at, hb["version"] as? String == Self.version && hb["location"] as? Bool == location)
    }

    var loaded: Bool {
        guard enabled, let pid = Self.messagesPid(), let b = beat() else { return false }
        return b.pid == pid && b.current
    }

    var alive: Bool {
        guard enabled, let pid = Self.messagesPid(), let b = beat() else { return false }
        return b.pid == pid && b.current && b.ageMs < 6000
    }

    func call(_ cmd: String, _ args: [String: Any] = [:], timeout: TimeInterval = 2) -> HelperReply? {
        guard alive else { return nil }
        let id = UUID().uuidString
        let name = "\(Int(Date().timeIntervalSince1970 * 1000))-\(id).json"
        let req = args.merging(["id": id, "cmd": cmd]) { $1 }
        guard let data = try? JSONSerialization.data(withJSONObject: req) else { return nil }
        let inDir = Self.dir.appendingPathComponent("in"), out = Self.dir.appendingPathComponent("out").appendingPathComponent(name)
        let tmp = inDir.appendingPathComponent(name + ".tmp")
        guard (try? data.write(to: tmp)) != nil, rename(tmp.path, inDir.appendingPathComponent(name).path) == 0 else { return nil }
        let outDir = Self.dir.appendingPathComponent("out")
        for f in (try? FileManager.default.contentsOfDirectory(at: outDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let m = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if Date().timeIntervalSince(m) > 5 { unlink(f.path) }
        }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let d = try? Data(contentsOf: out) {
                unlink(out.path)
                return (try? JSONSerialization.jsonObject(with: d) as? [String: Any]).map(HelperReply.init)
            }
            usleep(5_000)
        }
        unlink(inDir.appendingPathComponent(name).path)
        return nil
    }

    func maintain(uiQuiet: () -> Bool) {
        guard enabled, MessagesUI.trusted, !loaded else { return }
        var st = state()
        guard st.failures < Self.maxFailures, Date().timeIntervalSince(st.lastTry) >= Self.retryEvery else { return }
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        let front = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MobileSMS").first?.isActive == true
        let wait = idle < Self.idleNeeded ? "person_active" : front ? "messages_in_front" : !uiQuiet() ? "ui_busy" : ""
        guard wait.isEmpty else { return waiting(wait) }
        var result = "skipped"
        guard Activity.alone(afterQuiet: 5, { result = relaunch() }) else { return waiting("work_running") }
        waitLogged = ""
        st.lastTry = Date()
        if result.hasPrefix("ok") { st.failures = 0 } else { st.failures += 1 }
        if result.hasPrefix("crashed") { st.failures = Self.maxFailures }
        save(st)
        log("helper load \(result) failures=\(st.failures)\(st.failures >= Self.maxFailures ? " giving up" : "")")
    }

    private var waitLogged = ""
    private func waiting(_ why: String) {
        if waitLogged.isEmpty { log("helper load waiting: \(why)"); waitLogged = why }
    }

    private func relaunch() -> String {
        let t = Date()
        let ms = { Int(Date().timeIntervalSince(t) * 1000) }
        let staged = stage()
        guard let copy = staged.path else { return "refused hash=\(staged.check) ms=\(ms())" }
        defer { unlink(copy.path) }
        if let old = Self.messagesPid() {
            NSRunningApplication(processIdentifier: old)?.terminate()
            while kill(old, 0) == 0 && Date().timeIntervalSince(t) < 8 { usleep(100_000) }
            guard kill(old, 0) != 0 else { return "quit_timeout ms=\(ms())" }
        }
        guard let pid = open(env: ["DYLD_INSERT_LIBRARIES": copy.path, "ZAZU_LOCATION": location ? "1" : "0"]) else { plain(); return "open_failed ms=\(ms())" }
        let deadline = t.addingTimeInterval(20)
        while Date() < deadline {
            if kill(pid, 0) != 0 { plain(); return "crashed ms=\(ms())" }
            if alive, let pong = call("ping", timeout: 1), pong["ok"] as? Bool == true, pong["version"] as? String == Self.version {
                return "ok load_ms=\(ms())"
            }
            usleep(200_000)
        }
        NSRunningApplication(processIdentifier: pid)?.terminate()
        let gone = Date().addingTimeInterval(8)
        while kill(pid, 0) == 0 && Date() < gone { usleep(100_000) }
        plain()
        return "no_heartbeat ms=\(ms())"
    }

    private func stage() -> (path: URL?, check: String) {
        guard let data = try? Data(contentsOf: dylib) else { return (nil, "unreadable") }
        let got = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let check = helperSHA256 == nil ? "unpinned" : got == helperSHA256 ? "ok" : "mismatch"
        guard check != "mismatch" else { return (nil, check) }
        let dir = statePath.deletingLastPathComponent().appendingPathComponent("helper-load")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        chmod(dir.path, 0o700)
        for f in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] { unlink(f.path) }
        let copy = dir.appendingPathComponent("ZazuHelper-\(UUID().uuidString).dylib")
        let fd = Darwin.open(copy.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o500)
        guard fd >= 0 else { return (nil, "stage_failed") }
        let wrote = data.withUnsafeBytes { write(fd, $0.baseAddress, data.count) }
        close(fd)
        guard wrote == data.count else { unlink(copy.path); return (nil, "stage_failed") }
        return (copy, check)
    }

    private func plain() {
        if Self.messagesPid() == nil { _ = open(env: [:]) }
    }

    private func open(env: [String: String]) -> pid_t? {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false
        if !env.isEmpty { cfg.environment = env }
        let opened = DispatchSemaphore(value: 0)
        var pid: pid_t?
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: "/System/Applications/Messages.app"), configuration: cfg) { app, _ in
            pid = app?.processIdentifier
            opened.signal()
        }
        return opened.wait(timeout: .now() + 10) == .timedOut ? nil : pid
    }

    private struct State { var failures = 0; var lastTry = Date.distantPast }

    private func buildKey() -> String {
        let m = (try? FileManager.default.attributesOfItem(atPath: dylib.path)[.modificationDate] as? Date) ?? nil
        return String(Int(m?.timeIntervalSince1970 ?? 0))
    }

    private func state() -> State {
        guard let d = try? Data(contentsOf: statePath), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              o["build"] as? String == buildKey() else { return State() }
        return State(failures: o["failures"] as? Int ?? 0,
                     lastTry: Date(timeIntervalSince1970: (o["lastTry"] as? NSNumber)?.doubleValue ?? 0))
    }

    private func save(_ st: State) {
        let o: [String: Any] = ["build": buildKey(), "failures": st.failures, "lastTry": st.lastTry.timeIntervalSince1970]
        if let d = try? JSONSerialization.data(withJSONObject: o) { try? d.write(to: statePath, options: .atomic) }
    }

    static func messagesPid() -> pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MobileSMS").first?.processIdentifier
    }
}

struct HelperReply {
    let raw: [String: Any]
    init(_ raw: [String: Any]) { self.raw = raw }
    subscript(key: String) -> Any? { raw[key] }
    var ok: Bool { raw["ok"] as? Bool == true }
    var found: Bool { raw["found"] as? Bool == true }
    var done: Bool { raw["done"] as? Bool == true }
    var why: String? { raw["why"] as? String ?? raw["error"] as? String }
    func flag(_ key: String) -> Bool { raw[key] as? Bool == true }
    func string(_ key: String) -> String? { raw[key] as? String }
}
