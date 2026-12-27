import CoreGraphics
import Foundation

enum ScreenLock {
    private static let lock = NSLock()
    private static var last: Bool?

    static func isLocked() -> Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let locked = (session?["CGSSessionScreenIsLocked"] as? Bool) ?? ((session?["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue ?? false)
        lock.lock()
        let changed = last != locked
        last = locked
        lock.unlock()
        if changed { log(locked ? "screen locked: location reads, requests, read receipts and typing go through the helper only" : "screen unlocked") }
        return locked
    }
}
