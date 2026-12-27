import Foundation

let home = FileManager.default.homeDirectoryForCurrentUser

#if TESTING
let support = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ZAZU_HOME"]!)
let messagesDir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ZAZU_MESSAGES_DIR"]!)
#else
let support = home.appendingPathComponent("Library/Application Support/Zazu")
let messagesDir = home.appendingPathComponent("Library/Messages")
#endif

let mediaDir = messagesDir.appendingPathComponent("Zazu")

struct Config {
    var server = URL(string: "http://127.0.0.1:8787")!
    var allow: Set<String> = []
    var dryRun = false
    var readReceipts = true
    var typing = true
    var linkCards = false
    var helper = false
    var location = false
    var phoneLocation = false
    var contacts = false
    var voice = false
    var shareName = false

    struct Problem: Error, CustomStringConvertible { let description: String }

    static var file: URL { support.appendingPathComponent("config.json") }

    static func load() throws -> Config {
        guard FileManager.default.fileExists(atPath: file.path) else { return Config() }
        guard let top = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any] else {
            throw Problem(description: "config.json is not a JSON object")
        }
        var c = Config()
        let switches: [String: WritableKeyPath<Config, Bool>] = [
            "dryRun": \.dryRun, "readReceipts": \.readReceipts, "typing": \.typing, "linkCards": \.linkCards,
            "helper": \.helper, "location": \.location, "phoneLocation": \.phoneLocation, "contacts": \.contacts, "voice": \.voice, "shareName": \.shareName,
        ]
        for (key, value) in top {
            if let path = switches[key] {
                guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else {
                    throw Problem(description: "\(key) must be true or false")
                }
                c[keyPath: path] = n.boolValue
            } else if key == "server" {
                guard let s = value as? String, let u = URL(string: s), u.host != nil else {
                    throw Problem(description: "server must be a URL")
                }
                c.server = u
            } else if key == "allow" {
                guard let list = value as? [String] else { throw Problem(description: "allow must be a list of strings") }
                c.allow = Set(list.map(bareHandle))
            } else {
                throw Problem(description: "unknown key \(key)")
            }
        }
        if !isLoopback(c.server), c.server.scheme != "https" {
            throw Problem(description: "server must use https unless it is on this Mac")
        }
        return c
    }

    static func isLoopback(_ url: URL) -> Bool {
        ["127.0.0.1", "localhost", "::1"].contains(url.host ?? "")
    }

    func allows(_ handle: String) -> Bool { allow.isEmpty || allow.contains(bareHandle(handle)) }
}

func isHandle(_ handle: String) -> Bool {
    handle.count <= 64 && handle.range(of: #"^(\+?[0-9]{3,20}|[A-Za-z0-9][!-?A-~]*@[!-?A-~]+)$"#, options: .regularExpression) != nil
}

func bareHandle(_ handle: String) -> String {
    var h = handle.trimmingCharacters(in: .whitespaces)
    for p in ["tel:", "mailto:"] where h.lowercased().hasPrefix(p) { h = String(h.dropFirst(p.count)) }
    return h.contains("@") ? h.lowercased() : h
}

enum State {
    private static let lock = NSLock()
    private static let file = support.appendingPathComponent("state.json")
    private static var values: [String: Any] = {
        guard let d = try? Data(contentsOf: file) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:]
    }()

    static func get<T>(_ key: String) -> T? {
        lock.lock()
        defer { lock.unlock() }
        return values[key] as? T
    }

    static func set(_ new: [String: Any]) {
        lock.lock()
        defer { lock.unlock() }
        values.merge(new) { $1 }
        prepareSupport()
        guard let d = try? JSONSerialization.data(withJSONObject: values),
              (try? d.write(to: file, options: .atomic)) != nil else { return log("state not saved") }
        chmod(file.path, 0o600)
    }
}

func prepareSupport() {
    try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
}

let iso8601: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()
