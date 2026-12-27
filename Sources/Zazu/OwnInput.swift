import CoreGraphics
import Foundation

enum OwnInput {
    private static let lock = NSLock()
    private static var ours = Date.distantPast
    private static var person = Date()
    private static let slop: TimeInterval = 0.2

    private static func rawIdle() -> TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    static func willPost() {
        let last = Date().addingTimeInterval(-rawIdle())
        lock.lock()
        if last > ours.addingTimeInterval(slop) { person = max(person, last) }
        lock.unlock()
    }

    static func mark() { lock.lock(); ours = Date(); lock.unlock() }

    static func personIdle(_ idle: TimeInterval) -> TimeInterval {
        let last = Date().addingTimeInterval(-idle)
        lock.lock(); defer { lock.unlock() }
        guard last <= ours.addingTimeInterval(slop) else { return idle }
        return min(Date().timeIntervalSince(person), Date().timeIntervalSince(ours) + 3600)
    }
}
