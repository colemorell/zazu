import Foundation

final class RequestCap {
    static let quiet: TimeInterval = 600
    static let explicitGap: TimeInterval = 60
    private let store: ChatStore
    private let file = support.appendingPathComponent("request-cap.json")

    init(store: ChatStore) { self.store = store }

    func refusal(_ handle: String, explicit: Bool) -> String? {
        guard var caps = load() else { return "cap_unreadable" }
        guard let entry = caps[bareHandle(handle)] else { return nil }
        guard let row = (entry["row"] as? NSNumber)?.int64Value, let at = (entry["at"] as? NSNumber)?.doubleValue else {
            return "cap_unreadable"
        }
        let age = Date().timeIntervalSince1970 - at
        if age < Self.quiet && !(explicit && age >= Self.explicitGap) {
            guard let answered = store.startedSharing(handle, after: row) else { return "cap_unreadable" }
            guard answered else { return "capped" }
        }
        caps[bareHandle(handle)] = nil
        return save(caps) ? nil : "cap_unwritable"
    }

    var writable: Bool { load().map(save) ?? false }

    func record(_ handle: String) -> Bool {
        guard var caps = load(), let row = store.maxRow() else { return false }
        caps[bareHandle(handle)] = ["row": row, "at": Date().timeIntervalSince1970]
        return save(caps)
    }

    private func load() -> [String: [String: Any]]? {
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        guard let d = try? Data(contentsOf: file) else { return nil }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: [String: Any]]
    }

    private func save(_ caps: [String: [String: Any]]) -> Bool {
        prepareSupport()
        guard let d = try? JSONSerialization.data(withJSONObject: caps), (try? d.write(to: file, options: .atomic)) != nil else { return false }
        chmod(file.path, 0o600)
        return true
    }
}
