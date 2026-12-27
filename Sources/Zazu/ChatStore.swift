import Foundation
import SQLite3

struct Inbound {
    let row: Int64
    let guid: String
    let from: String
    let text: String
    let at: Date
    var attachment: String?
    var isAudio = false
    var reaction: [String: Any]?
}

struct ChatStore {
    let path: String
    var pins = false

    enum SendState: Equatable {
        case missing
        case queued
        case sent
        case failed(code: Int64)

        var settled: Bool {
            switch self {
            case .sent, .failed: return true
            case .missing, .queued: return false
            }
        }
    }

    private static let findMyBalloon = "%com.apple.findmy.FindMyMessagesApp"
    static let page = 500
    private static let epoch: Int64 = 978_307_200
    private static func since(_ seconds: Int) -> String {
        "m.date > (strftime('%s', 'now') - \(epoch) - \(seconds)) * 1000000000"
    }
    private static let notSelf = """
        lower(h.id) != lower(replace(replace(ifnull(m.destination_caller_id, ''), 'tel:', ''), 'mailto:', ''))
        """
    private static let inChat = "join chat_message_join j on j.message_id = m.ROWID join chat c on c.ROWID = j.chat_id"

    var readable: Bool { open { _ in true } ?? false }

    func maxRow() -> Int64? { rows("select ifnull(max(ROWID), 0) from message") { $0.int(0) }?.first }

    func inbound(after row: Int64) -> [Inbound]? {
        let sql = """
            select m.ROWID, m.guid, h.id, m.text, m.attributedBody, m.cache_has_attachments, m.date, m.is_audio_message
              from message m join handle h on h.ROWID = m.handle_id \(Self.inChat)
             where m.ROWID > ? and m.is_from_me = 0 and m.service = 'iMessage' and c.style = 45
               and m.associated_message_type = 0 and m.item_type = 0
               and ifnull(m.balloon_bundle_id, '') not like '\(Self.findMyBalloon)'
               and \(Self.notSelf) and \(Self.since(600))
             order by m.ROWID limit \(Self.page)
            """
        return open { db in
            Self.rows(db, sql, [row]) { r -> Inbound in
                var text = r.text(3) ?? r.attributed(4) ?? ""
                var kind: String?
                if r.int(5) == 1 {
                    if let pin = pinLink(db, message: r.int(0)) {
                        kind = "location"
                        if pins { text += " " + pin }
                    } else {
                        kind = attachmentKind(db, message: r.int(0))
                    }
                }
                let audio = r.int(7) == 1
                return Inbound(row: r.int(0), guid: r.text(1) ?? "", from: r.text(2) ?? "", text: Self.clean(text), at: r.date(6),
                               attachment: audio ? "audio" : kind, isAudio: audio)
            }
        } ?? nil
    }

    func reactions(after row: Int64) -> [Inbound]? {
        open { db in
            let emoji = Self.has(db, column: "associated_message_emoji") ? "m.associated_message_emoji" : "null"
            let sql = """
                select m.ROWID, m.guid, h.id, m.associated_message_type, \(emoji), t.text, t.attributedBody, m.date, t.guid
                  from message m join handle h on h.ROWID = m.handle_id \(Self.inChat)
                  left join message t on t.guid = substr(m.associated_message_guid, instr(m.associated_message_guid, '/') + 1)
                       or t.guid = substr(m.associated_message_guid, 4)
                 where m.ROWID > ? and m.is_from_me = 0 and m.service = 'iMessage' and c.style = 45
                   and m.associated_message_type between 2000 and 2006 and \(Self.notSelf) and \(Self.since(600))
                 order by m.ROWID limit \(Self.page)
                """
            return Self.rows(db, sql, [row]) { r -> Inbound? in
                let type = Int(r.int(3))
                guard let name = Tapback.name(type, emoji: r.text(4)) else { return nil }
                var fields: [String: Any] = ["emoji": name]
                if let target = r.text(8), !target.isEmpty { fields["target"] = target }
                let on = Self.clean(r.text(5) ?? r.attributed(6) ?? "")
                return Inbound(row: r.int(0), guid: r.text(1) ?? "", from: r.text(2) ?? "", text: on, at: r.date(7), reaction: fields)
            }?.compactMap { $0 }
        } ?? nil
    }

    struct Share {
        let row: Int64
        let guid: String
        let handle: String
        let started: Bool
        let theirs: Bool
        let at: Date
    }

    func shares(after row: Int64) -> [Share] {
        open { db in
            guard Self.has(db, column: "share_status"), Self.has(db, column: "share_direction") else { return [] }
            let sql = """
                select m.ROWID, m.guid, coalesce(h.id, c.chat_identifier), m.share_status, m.share_direction, m.date
                  from message m \(Self.inChat) left join handle h on h.ROWID = m.handle_id
                 where m.ROWID > ? and m.item_type = 4 and c.style = 45 and \(Self.since(86400))
                 order by m.ROWID limit 50
                """
            return Self.rows(db, sql, [row]) { r in
                Share(row: r.int(0), guid: r.text(1) ?? "", handle: r.text(2) ?? "", started: r.int(3) == 0,
                      theirs: r.int(4) == 1, at: r.date(5))
            } ?? []
        } ?? []
    }

    func sharingSince(handle: String) -> Date? {
        (open { db -> Date? in
            guard Self.has(db, column: "share_status"), Self.has(db, column: "share_direction") else { return nil }
            let sql = """
                select m.share_status, m.date from message m \(Self.inChat) left join handle h on h.ROWID = m.handle_id
                 where m.item_type = 4 and m.share_direction = 1 and c.style = 45 and coalesce(h.id, c.chat_identifier) = ?
                 order by m.ROWID desc limit 1
                """
            guard let last = Self.rows(db, sql, [handle], { ($0.int(0), $0.date(1)) })?.first, last.0 == 0 else { return nil }
            return last.1
        }) ?? nil
    }

    func startedSharing(_ handle: String, after row: Int64) -> Bool? {
        let sql = """
            select count(*) from message m \(Self.inChat)
             where m.ROWID > ? and c.chat_identifier = ?
               and m.is_from_me = 0 and m.item_type = 4 and m.share_direction = 1 and m.share_status = 0
            """
        return rows(sql, [row, handle]) { $0.int(0) > 0 }?.first
    }

    func outgoing(after row: Int64, to: String, attachment: Bool?, within seconds: TimeInterval) -> (row: Int64?, state: SendState) {
        let sql = """
            select m.ROWID, m.is_sent, m.is_delivered, m.error from message m left join handle h on h.ROWID = m.handle_id
             where m.ROWID > ? and m.is_from_me = 1 and m.cache_has_attachments = coalesce(?, m.cache_has_attachments)
               and m.associated_message_type = 0 and (h.id = ? or h.id is null)
             order by m.ROWID limit 1
            """
        return awaitSent(sql, [row, attachment.map { $0 ? 1 : 0 }, to], within: seconds)
    }

    func outgoing(guid: String, within seconds: TimeInterval) -> (row: Int64?, state: SendState) {
        awaitSent("select ROWID, is_sent, is_delivered, error from message where guid = ? and is_from_me = 1", [guid], within: seconds)
    }

    func outgoingFindMy(after row: Int64, to: String, within seconds: TimeInterval) -> SendState {
        let sql = """
            select m.ROWID, m.is_sent, m.is_delivered, m.error from message m \(Self.inChat)
             where m.ROWID > ? and m.is_from_me = 1 and c.chat_identifier = ?
               and ifnull(m.balloon_bundle_id, '') like '\(Self.findMyBalloon)'
             order by m.ROWID limit 1
            """
        return awaitSent(sql, [row, to], within: seconds).state
    }

    private func awaitSent(_ sql: String, _ args: [Any?], within seconds: TimeInterval) -> (row: Int64?, state: SendState) {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            let last = rows(sql, args) { r -> (Int64?, SendState) in
                if r.int(3) != 0 { return (r.int(0), .failed(code: r.int(3))) }
                return (r.int(0), r.int(1) != 0 || r.int(2) != 0 ? .sent : .queued)
            }?.first ?? (nil, .missing)
            if last.1.settled || Date() >= deadline { return last }
            usleep(50_000)
        }
    }

    func guid(row: Int64) -> String? { rows("select guid from message where ROWID = ?", [row]) { $0.text(0) }?.first ?? nil }

    struct Target {
        let fromMe: Bool
        let text: String
        let sentAt: Date
        let twins: Int
        let twinsAfter: Int
    }

    func target(guid: String, handle: String) -> Target? {
        let sql = """
            select m.guid, m.is_from_me, m.text, m.attributedBody, m.date from message m \(Self.inChat)
             where c.chat_identifier = ? and c.style = 45 and m.associated_message_type = 0 and m.item_type = 0
               and m.date between (select date from message where guid = ?) - 120000000000
                              and (select date from message where guid = ?) + 120000000000
             order by m.ROWID limit 400
            """
        typealias Seen = (guid: String, fromMe: Bool, text: String, at: Date)
        guard let near = rows(sql, [handle, guid, guid], { r -> Seen in
            (r.text(0) ?? "", r.int(1) != 0, Self.clean(r.text(2) ?? r.attributed(3) ?? ""), r.date(4))
        }), near.count < 400, let i = near.firstIndex(where: { $0.guid == guid }), !near[i].text.isEmpty else { return nil }
        let it = near[i]
        let minute = { (d: Date) in Int(d.timeIntervalSince1970 / 60) }
        let twin = { (r: Seen) in
            r.fromMe == it.fromMe && MessagesUI.plain(r.text) == MessagesUI.plain(it.text) && minute(r.at) == minute(it.at)
        }
        return Target(fromMe: it.fromMe, text: it.text, sentAt: it.at, twins: near.filter(twin).count,
                      twinsAfter: near[(i + 1)...].filter(twin).count)
    }

    func ourReaction(after row: Int64, on guid: String, within seconds: TimeInterval) -> (type: Int, emoji: String?)? {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            let hit = (open { db -> (Int, String?)? in
                let emoji = Self.has(db, column: "associated_message_emoji") ? "associated_message_emoji" : "null"
                let sql = """
                    select associated_message_type, \(emoji) from message
                     where ROWID > ? and is_from_me = 1
                       and (associated_message_type between 2000 and 2006 or associated_message_type between 3000 and 3006)
                       and (associated_message_guid = ? or associated_message_guid like '%/' || ?)
                     order by ROWID desc limit 1
                    """
                return Self.rows(db, sql, [row, "bp:" + guid, guid]) { (Int($0.int(0)), $0.text(1)) }?.first
            }) ?? nil
            if let hit { return (hit.0, hit.1) }
            if Date() >= deadline { return nil }
            usleep(200_000)
        }
    }

    func audioFile(message: Int64) -> String? {
        let sql = """
            select a.filename from attachment a join message_attachment_join x on x.attachment_id = a.ROWID
             where x.message_id = ? and (a.mime_type like 'audio/%' or a.uti like '%audio%' or a.filename like '%.caf') limit 1
            """
        guard let name = rows(sql, [message], { $0.text(0) })?.first ?? nil else { return nil }
        let path = (name as NSString).expandingTildeInPath
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    func appleTranscript(message: Int64) -> String? {
        rows("select attributedBody from message where ROWID = ?", [message]) { r -> String? in
            guard let body = r.attributedString(0) else { return nil }
            var said: String?
            body.enumerateAttribute(NSAttributedString.Key("IMAudioTranscription"),
                                    in: NSRange(location: 0, length: body.length)) { v, _, stop in
                if let t = (v as? String).map(Self.clean), !t.isEmpty { said = t; stop.pointee = true }
            }
            return said
        }?.first ?? nil
    }

    private func attachmentKind(_ db: OpaquePointer, message: Int64) -> String {
        let sql = """
            select ifnull(a.mime_type, ''), ifnull(a.uti, ''), ifnull(a.filename, '') from attachment a
              join message_attachment_join x on x.attachment_id = a.ROWID
             where x.message_id = ? and ifnull(a.filename, '') not like '%.pluginPayloadAttachment'
             order by a.ROWID limit 1
            """
        guard let a = Self.rows(db, sql, [message], { ($0.text(0) ?? "", $0.text(1) ?? "", $0.text(2) ?? "") })?.first else { return "file" }
        let mime = a.0.lowercased(), uti = a.1.lowercased(), ext = (a.2 as NSString).pathExtension.lowercased()
        if mime.hasPrefix("audio/") || ["caf", "m4a", "mp3", "wav", "aac", "amr"].contains(ext) { return "audio" }
        if mime.hasPrefix("image/") || uti.hasPrefix("public.heic")
            || ["jpg", "jpeg", "png", "heic", "heif", "gif", "tiff", "webp"].contains(ext) { return "image" }
        return "file"
    }

    private func pinLink(_ db: OpaquePointer, message: Int64) -> String? {
        let sql = """
            select a.filename from attachment a join message_attachment_join x on x.attachment_id = a.ROWID
             where x.message_id = ? and (a.uti = 'public.vlocation' or a.filename like '%.loc.vcf') limit 1
            """
        guard let name = Self.rows(db, sql, [message], { $0.text(0) ?? "" })?.first else { return nil }
        guard pins, let card = try? String(contentsOfFile: (name as NSString).expandingTildeInPath, encoding: .utf8),
              let r = card.range(of: #"https?://maps\.apple\.com/[^\s;]+"#, options: .regularExpression) else { return "" }
        return String(card[r]).replacingOccurrences(of: "\\", with: "")
    }

    static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{FFFC}", with: "").replacingOccurrences(of: "\u{FFFD}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private struct Row {
        let s: OpaquePointer?

        func int(_ i: Int32) -> Int64 { sqlite3_column_int64(s, i) }
        func date(_ i: Int32) -> Date { Date(timeIntervalSinceReferenceDate: Double(int(i)) / 1e9) }
        func text(_ i: Int32) -> String? { sqlite3_column_text(s, i).map { String(cString: $0) } }
        func attributed(_ i: Int32) -> String? { attributedString(i)?.string }
        func attributedString(_ i: Int32) -> NSAttributedString? {
            guard let p = sqlite3_column_blob(s, i) else { return nil }
            return NSUnarchiver.unarchiveObject(with: Data(bytes: p, count: Int(sqlite3_column_bytes(s, i)))) as? NSAttributedString
        }
    }

    private static func has(_ db: OpaquePointer, column: String) -> Bool {
        rows(db, "select 1 from pragma_table_info('message') where name = ?", [column]) { _ in true }?.isEmpty == false
    }

    private func rows<T>(_ sql: String, _ args: [Any?] = [], _ map: (Row) -> T) -> [T]? {
        open { Self.rows($0, sql, args, map) } ?? nil
    }

    private static func rows<T>(_ db: OpaquePointer, _ sql: String, _ args: [Any?], _ map: (Row) -> T) -> [T]? {
        var s: OpaquePointer?
        defer { sqlite3_finalize(s) }
        guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK else { return nil }
        for (i, arg) in args.enumerated() {
            let at = Int32(i + 1)
            switch arg {
            case let n as Int64: sqlite3_bind_int64(s, at, n)
            case let n as Int: sqlite3_bind_int64(s, at, Int64(n))
            case let t as String: sqlite3_bind_text(s, at, t, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            default: sqlite3_bind_null(s, at)
            }
        }
        var out: [T] = []
        while sqlite3_step(s) == SQLITE_ROW { out.append(map(Row(s: s))) }
        return out
    }

    private func open<T>(_ body: (OpaquePointer) -> T) -> T? {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db,
              sqlite3_exec(db, "select 1 from message limit 1", nil, nil, nil) == SQLITE_OK else {
            Self.complain()
            return nil
        }
        return body(db)
    }

    private static let complaint = NSLock()
    private static var complainedAt = Date.distantPast
    private static func complain() {
        complaint.lock()
        defer { complaint.unlock() }
        guard Date().timeIntervalSince(complainedAt) > 60 else { return }
        complainedAt = Date()
        log("chat.db unreadable: give Zazu Full Disk Access")
    }
}
