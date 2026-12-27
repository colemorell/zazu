import Foundation
import Security

struct Server {
    struct Reply {
        let status: Int
        let json: [String: Any]
        var ok: Bool { (200..<300).contains(status) }
        var retryable: Bool { status >= 500 || [401, 403, 408, 429].contains(status) }
        var jobs: [[String: Any]] { ok ? json["jobs"] as? [[String: Any]] ?? [] : [] }
    }

    let base: URL
    let token: String?

    func post(_ path: String, _ body: [String: Any]) -> Reply? {
        send(path, method: "POST", body: try? JSONSerialization.data(withJSONObject: body), timeout: 20)
    }

    func get(_ path: String) -> Reply? { send(path, method: "GET", body: nil, timeout: 40) }

    private func send(_ path: String, method: String, body: Data?, timeout: TimeInterval) -> Reply? {
        var req = URLRequest(url: base.appendingPathComponent(path), timeoutInterval: timeout)
        req.httpMethod = method
        req.httpBody = body
        req.setValue("zazu", forHTTPHeaderField: "User-Agent")
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if body != nil { req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let done = DispatchSemaphore(value: 0)
        var reply: Reply?
        Self.session.dataTask(with: req) { data, response, _ in
            if let http = response as? HTTPURLResponse {
                let json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
                reply = Reply(status: http.statusCode, json: json ?? [:])
            }
            done.signal()
        }.resume()
        done.wait()
        return reply
    }

    private static let session = URLSession(configuration: .ephemeral, delegate: NoRedirects(), delegateQueue: nil)
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

enum Token {
    private static let item: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "zazu",
        kSecAttrAccount as String: "server-token",
    ]

    static func read() -> String? {
        #if TESTING
        return ProcessInfo.processInfo.environment["ZAZU_TOKEN"]
        #else
        var out: AnyObject?
        let query = item.merging([kSecReturnData as String: true]) { $1 }
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
        #endif
    }

    static func create() -> String? {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return nil }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        return save(token) ? token : nil
    }

    static func save(_ token: String) -> Bool {
        SecItemDelete(item as CFDictionary)
        let new = item.merging([kSecValueData as String: Data(token.utf8)]) { $1 }
        return SecItemAdd(new as CFDictionary, nil) == errSecSuccess
    }
}
