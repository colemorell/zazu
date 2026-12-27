import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
let arguments = Set(CommandLine.arguments.dropFirst())

if arguments.contains("--version") {
    print(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev")
    exit(0)
}
if arguments.contains("--set-token") {
    guard let line = readLine(strippingNewline: true), line.count >= 16 else {
        print("paste a token of 16 or more characters")
        exit(1)
    }
    print(Token.save(line) ? "saved" : "not saved")
    exit(0)
}
if arguments.contains("--new-token") {
    let made = Token.create()
    print(made ?? "not saved")
    exit(made == nil ? 1 : 0)
}
if arguments.contains("--allow-voice") {
    print(VoiceNotes.authorize() ? "allowed" : "not allowed")
    exit(0)
}

let config: Config
do { config = try Config.load() } catch {
    log("config.json: \(error)")
    exit(1)
}
if arguments.contains("--doctor") { exit(Doctor.report(config) ? 0 : 1) }

let token = Token.read()
guard let token else {
    log("no server token: run ./zazu new-token")
    exit(1)
}

let store = ChatStore(path: messagesDir.appendingPathComponent("chat.db").path, pins: config.location)
let watcher = ChangeWatcher(directory: messagesDir.path, files: ["chat.db", "chat.db-wal"])
let server = Server(base: config.server, token: token)
let helper = MessagesHelper(dylib: Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/ZazuHelper.dylib"),
                            wanted: config.helper && !config.dryRun, location: config.location)
let contacts = config.contacts && !config.dryRun ? Contacts() : nil
contacts?.requestAccess()

let chat = Chat(config: config, store: store, helper: helper, contacts: contacts)
let sender = Sender(config: config, store: store, helper: helper)
let location = LocationReader(config: config, store: store, helper: helper, chat: chat)
let jobs = Jobs(config: config, server: server, sender: sender, chat: chat, location: location)
let voice = config.voice ? VoiceNotes { watcher.poke() } : nil

var inbox: Inbox?
while inbox == nil {
    inbox = Inbox(config: config, store: store, server: server, voice: voice, onMessage: { chat.opened(by: $0) }, onJobs: { jobs.accept($0) })
    if inbox == nil { sleep(5) }
}
let sharing = Sharing(config: config, store: store, server: server, helper: helper) { jobs.accept($0) }

log("started location=\(config.location ? "on" : "off") helper=\(config.helper ? "on" : "off") dry_run=\(config.dryRun)")
jobs.poll()
var rearmed = Date()
var helperChecked = Date.distantPast

while true {
    sender.settle()
    inbox?.pass()
    sharing.pass()
    if Date().timeIntervalSince(helperChecked) >= 5 {
        helperChecked = Date()
        helper.maintain { chat.ui.quiet && !Pace.shared.replying }
    }
    if Date().timeIntervalSince(rearmed) > 60 {
        rearmed = Date()
        watcher.refresh()
        if !config.dryRun { Sender.sweepMedia() }
    }
    _ = watcher.wait(timeout: 1)
}
