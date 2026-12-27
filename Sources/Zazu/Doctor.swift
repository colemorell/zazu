import AppKit
import Foundation

enum Doctor {
    static func systemIntegrityProtection() -> Bool? {
        guard let said = run("/usr/bin/csrutil", ["status"]) else { return nil }
        if said.contains("status: enabled") { return true }
        return said.contains("status: disabled") ? false : nil
    }

    static func libraryValidationOff() -> Bool {
        let file = "/Library/Preferences/com.apple.security.libraryvalidation.plist"
        guard let d = FileManager.default.contents(atPath: file),
              let o = try? PropertyListSerialization.propertyList(from: d, format: nil) as? [String: Any] else { return false }
        return o["DisableLibraryValidation"] as? Bool == true
    }

    static func messagesSignedIn() -> Bool? {
        let domain = "com.apple.imservice.ids.iMessage" as CFString
        CFPreferencesAppSynchronize(domain)
        guard let active = CFPreferencesCopyAppValue("ActiveAccounts" as CFString, domain) as? [Any] else { return nil }
        return !active.isEmpty
    }

    static func report(_ config: Config) -> Bool {
        var good = true
        let line = { (name: String, ok: Bool?, note: String, needed: Bool) in
            if ok != true && needed { good = false }
            print("\(ok == true ? "ok  " : needed ? "MISS" : "off ") \(name)\(note.isEmpty ? "" : ": \(note)")")
        }
        let store = ChatStore(path: messagesDir.appendingPathComponent("chat.db").path)
        line("Full Disk Access", store.readable, store.readable ? "" : "chat.db cannot be read", true)
        line("Messages signed in", messagesSignedIn(), "", !config.dryRun)
        line("Messages running", MessagesHelper.messagesPid() != nil, "", !config.dryRun)
        line("Accessibility", MessagesUI.trusted, MessagesUI.trusted ? "" : "typing, reactions and location need it",
             !config.dryRun && (config.location || config.helper))
        line("Contacts", Contacts.authorized, "", config.contacts)
        if config.helper {
            let sip = systemIntegrityProtection()
            line("System Integrity Protection off", sip.map { !$0 }, sip == true ? "the helper cannot load" : "", true)
            line("Library validation off", libraryValidationOff(), "", true)
        }
        let server = Server(base: config.server, token: Token.read())
        let reply = server.get("jobs")
        line("Server \(config.server.absoluteString)", reply?.ok, reply.map { "status \($0.status)" } ?? "no answer", true)
        print("     location \(config.location ? "on: only people who share with this account" : "off")")
        print("     answers \(config.allow.isEmpty ? "everyone who writes" : "\(config.allow.count) allowed")\(config.dryRun ? ", dry run" : "")")
        return good
    }

    private static func run(_ path: String, _ args: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let said = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(data: said, encoding: .utf8)
    }
}
