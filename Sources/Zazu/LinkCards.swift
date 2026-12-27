import Foundation

func trailingLink(_ text: String) -> (words: String, url: String)? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let space = trimmed.lastIndex(where: { $0.isWhitespace }) ?? (trimmed.hasPrefix("http") ? trimmed.startIndex : nil)
    else { return nil }
    let token = String(trimmed[space...]).trimmingCharacters(in: .whitespacesAndNewlines)
    guard token.hasPrefix("https://") || token.hasPrefix("http://"), token.count <= 2000,
          let c = URLComponents(string: token), let host = c.host, !host.isEmpty, c.user == nil, c.password == nil,
          c.url?.absoluteString == token, let last = token.last, !".,;:!?)]'\"".contains(last) else { return nil }
    let words = space == trimmed.startIndex ? "" : String(trimmed[..<space]).trimmingCharacters(in: .whitespacesAndNewlines)
    return (words, token)
}

final class LimitedFetch: NSObject, URLSessionDataDelegate {
    private let limit: Int
    private let types: [String]
    private var body = Data()
    private var ok = false
    private var type = ""
    private let done = DispatchSemaphore(value: 0)

    private init(limit: Int, types: [String]) { self.limit = limit; self.types = types }

    static func get(_ url: String, types: [String], limit: Int, seconds: TimeInterval = 3) -> Data? {
        file(url, types: types, limit: limit, seconds: seconds)?.data
    }

    static func file(_ url: String, types: [String], limit: Int, seconds: TimeInterval) -> (data: Data, type: String)? {
        guard let u = URL(string: url) else { return nil }
        let f = LimitedFetch(limit: limit, types: types)
        let session = URLSession(configuration: .ephemeral, delegate: f, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var req = URLRequest(url: u, timeoutInterval: seconds)
        req.setValue(types.joined(separator: ","), forHTTPHeaderField: "Accept")
        req.setValue("LinkPreview/1.0", forHTTPHeaderField: "User-Agent")
        session.dataTask(with: req).resume()
        guard f.done.wait(timeout: .now() + seconds) == .success, f.ok else { return nil }
        return (f.body, f.type)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map(publicPage) == true ? request : nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let http = response as? HTTPURLResponse
        type = (response.mimeType ?? "").lowercased()
        let fits = response.expectedContentLength <= Int64(limit)
        completionHandler(http?.statusCode == 200 && types.contains(type) && fits ? .allow : .cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        body.append(data)
        if body.count > limit { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        ok = error == nil && body.count <= limit
        done.signal()
    }
}

func publicPage(_ url: URL) -> Bool {
    guard url.scheme == "https", url.port == nil || url.port == 443, url.user == nil, let host = url.host, host.contains(".") else { return false }
    var hints = addrinfo()
    hints.ai_socktype = SOCK_STREAM
    var list: UnsafeMutablePointer<addrinfo>?
    guard getaddrinfo(host, nil, &hints, &list) == 0, let first = list else { return false }
    defer { freeaddrinfo(first) }
    return sequence(first: first, next: { $0.pointee.ai_next }).allSatisfy { publicAddress($0.pointee) }
}

private func publicAddress(_ info: addrinfo) -> Bool {
    if info.ai_family == AF_INET {
        let ip = info.ai_addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
        return publicAddress(ip)
    }
    guard info.ai_family == AF_INET6 else { return false }
    let b = info.ai_addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) } }
    let last = b[12...].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    if b.starts(with: [0, 0x64, 0xff, 0x9b, 0, 0, 0, 0, 0, 0, 0, 0]) { return publicAddress(last) }
    return b[0] & 0xe0 == 0x20 && !b.starts(with: [0x20, 0x02]) && !b.starts(with: [0x20, 0x01, 0, 0])
}

private func publicAddress(_ ip: UInt32) -> Bool {
    let reserved: [(UInt32, UInt32)] = [(0x0000_0000, 8), (0x0A00_0000, 8), (0x6440_0000, 10), (0x7F00_0000, 8), (0xA9FE_0000, 16),
                                        (0xAC10_0000, 12), (0xC000_0000, 24), (0xC0A8_0000, 16), (0xC612_0000, 15), (0xE000_0000, 3)]
    return !reserved.contains { ip >> (32 - $0.1) == $0.0 >> (32 - $0.1) }
}

func linkTitle(_ url: String) -> String? {
    guard let u = URL(string: url), publicPage(u),
          let page = LimitedFetch.get(url, types: ["text/html", "application/xhtml+xml"], limit: 1_000_000) else { return nil }
    return String(data: page, encoding: .utf8).flatMap(pageTitle)
}

func pageTitle(_ html: String) -> String? {
    guard let title = metaValue(html, "og:title", fallback: #"<title(?:\s[^<>]{0,200})?>([^<]{1,1000})</title>"#).map(cardTitle),
          !title.isEmpty else { return nil }
    return title
}

private func metaValue(_ html: String, _ property: String, fallback: String? = nil) -> String? {
    let p = NSRegularExpression.escapedPattern(for: property)
    let patterns = [#"<meta\s[^<>]{0,500}property=["']\#(p)["'][^<>]{0,500}content="([^"<>]{1,1000})""#,
                    #"<meta\s[^<>]{0,500}property=["']\#(p)["'][^<>]{0,500}content='([^'<>]{1,1000})'"#,
                    #"<meta\s[^<>]{0,500}content="([^"<>]{1,1000})"[^<>]{0,500}property=["']\#(p)["']"#,
                    #"<meta\s[^<>]{0,500}content='([^'<>]{1,1000})'[^<>]{0,500}property=["']\#(p)["']"#] + (fallback.map { [$0] } ?? [])
    for pattern in patterns {
        guard let r = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let m = r.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              let range = Range(m.range(at: 1), in: html) else { continue }
        let v = decodeEntities(String(html[range])).trimmingCharacters(in: .whitespacesAndNewlines)
        if !v.isEmpty { return v }
    }
    return nil
}

func cardTitle(_ raw: String) -> String {
    let flat = String(String.UnicodeScalarView(raw.unicodeScalars.map {
        $0.value < 0x20 || (0x7F...0x9F).contains($0.value) ? " " : $0
    })).trimmingCharacters(in: .whitespaces)
    var out = ""
    for ch in flat {
        if out.utf16.count + String(ch).utf16.count > 300 { break }
        out.append(ch)
    }
    return out.trimmingCharacters(in: .whitespaces)
}

private let namedEntities = ["quot": "\"", "apos": "'", "lt": "<", "gt": ">", "nbsp": " ", "amp": "&", "mdash": "\u{2014}",
                             "ndash": "\u{2013}", "hellip": "\u{2026}", "rsquo": "\u{2019}", "lsquo": "\u{2018}",
                             "ldquo": "\u{201C}", "rdquo": "\u{201D}", "middot": "\u{00B7}", "bull": "\u{2022}"]

func decodeEntities(_ s: String) -> String {
    guard let r = try? NSRegularExpression(pattern: "&(#[0-9]{1,7}|#[xX][0-9a-fA-F]{1,6}|[a-zA-Z]{2,8});") else { return s }
    var out = ""
    var at = s.startIndex
    for m in r.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
        guard let whole = Range(m.range, in: s), let name = Range(m.range(at: 1), in: s) else { continue }
        out += s[at..<whole.lowerBound]
        let key = String(s[name])
        var value: String?
        if key.hasPrefix("#x") || key.hasPrefix("#X") {
            value = UInt32(key.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init).map { String($0) }
        } else if key.hasPrefix("#") {
            value = UInt32(key.dropFirst()).flatMap(Unicode.Scalar.init).map { String($0) }
        } else {
            value = namedEntities[key]
        }
        out += value ?? String(s[whole])
        at = whole.upperBound
    }
    return out + s[at...]
}

