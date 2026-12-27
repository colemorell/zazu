import Foundation

enum Tapback {
    static let classic = ["heart": 2000, "thumbsUp": 2001, "thumbsDown": 2002, "haha": 2003, "exclamation": 2004, "question": 2005]
    static let glyphs = ["❤": "heart", "👍": "thumbsUp", "👎": "thumbsDown", "‼": "exclamation", "❓": "question"]
    static let custom = 2006

    static func bare(_ emoji: String) -> String {
        emoji.unicodeScalars.filter { $0.value != 0xFE0F }.map(String.init).joined()
    }

    static func normalized(_ emoji: String) -> String {
        classic[emoji] != nil ? emoji : glyphs[bare(emoji)] ?? bare(emoji)
    }

    static func type(_ name: String) -> Int { classic[name] ?? custom }

    static func name(_ type: Int, emoji: String?) -> String? {
        type == custom ? emoji : classic.first { $0.value == type }?.key
    }

    static func matches(_ got: (type: Int, emoji: String?), _ wanted: String) -> Bool {
        got.type == type(wanted) && (got.type != custom || got.emoji.map(bare) == bare(wanted))
    }
}
