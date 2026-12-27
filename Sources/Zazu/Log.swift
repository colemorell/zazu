import Foundation

private let stamp = ISO8601DateFormatter()

func log(_ s: String) {
    Activity.touch()
    print("\(stamp.string(from: Date())) \(s)")
    fflush(stdout)
}

func millis(since start: DispatchTime) -> Int {
    Int((DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds) / 1_000_000)
}

enum Activity {
    private static let gate = NSCondition()
    private static var last = Date()
    private static var holders: Set<Int> = []
    private static var nextHolder = 0
    private static var restarting = false

    static func touch() { gate.lock(); last = Date(); gate.unlock() }

    static func working<T>(_ work: () throws -> T) rethrows -> T {
        gate.lock()
        while restarting { gate.wait() }
        let mine = nextHolder
        nextHolder += 1
        holders.insert(mine)
        last = Date()
        gate.unlock()
        defer { gate.lock(); holders.remove(mine); last = Date(); gate.unlock() }
        return try work()
    }

    static func alone(afterQuiet seconds: TimeInterval, _ work: () -> Void) -> Bool {
        gate.lock()
        guard holders.isEmpty, !restarting, Date().timeIntervalSince(last) >= seconds else { gate.unlock(); return false }
        restarting = true
        gate.unlock()
        work()
        gate.lock()
        restarting = false
        last = Date()
        gate.broadcast()
        gate.unlock()
        return true
    }
}
