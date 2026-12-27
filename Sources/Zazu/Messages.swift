import Foundation

enum Sent { case ok, refused, unsure }

enum Messages {
    private static let sendText = """
    on run argv
      tell application "Messages"
        set s to 1st account whose service type = iMessage
        send (item 2 of argv) to participant (item 1 of argv) of s
      end tell
    end run
    """
    private static let sendFile = """
    on run argv
      tell application "Messages"
        set s to 1st account whose service type = iMessage
        send (POSIX file (item 2 of argv)) to participant (item 1 of argv) of s
      end tell
    end run
    """

    static func send(_ text: String, to handle: String) -> Sent { gated { osascript(sendText, [handle, text]) } }

    static func send(file path: String, to handle: String) -> Sent { gated { osascript(sendFile, [handle, path]) } }

    private static func gated(_ body: () -> Sent) -> Sent {
        SendGate.shared.beginSend()
        defer { SendGate.shared.endSend() }
        return Activity.working { body() }
    }

    static func restart() {
        _ = osascript("tell application \"Messages\" to quit", [])
        sleep(3)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-g", "-a", "Messages"]
        try? p.run()
        p.waitUntilExit()
        sleep(5)
    }

    private static func osascript(_ script: String, _ args: [String]) -> Sent {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", script, "--"] + args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in finished.signal() }
        do { try p.run() } catch { return .refused }
        if finished.wait(timeout: .now() + 20) == .timedOut { p.terminate(); return .unsure }
        return p.terminationStatus == 0 ? .ok : .refused
    }
}
