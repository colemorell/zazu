import Foundation

final class SendGate {
    static let shared = SendGate()
    static let sendWaitMax: TimeInterval = 8
    static let pickerWaitMax: TimeInterval = 12
    static let textFirst: TimeInterval = 1

    private let cond = NSCondition()
    private var sends = 0
    private var picker = false
    private var lastSendEnd = Date.distantPast

    func beginSend() {
        let start = Date()
        cond.lock()
        let until = start.addingTimeInterval(Self.sendWaitMax)
        while picker && cond.wait(until: until) {}
        let timedOut = picker
        sends += 1
        cond.unlock()
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        if ms >= 50 || timedOut { log("send waited for picker ms=\(ms)\(timedOut ? " timed_out=true" : "")") }
    }

    func endSend() {
        cond.lock()
        sends -= 1
        lastSendEnd = Date()
        cond.broadcast()
        cond.unlock()
    }

    func beginPicker(claimedAt: Date) -> Int? {
        let start = Date()
        let first = claimedAt.addingTimeInterval(Self.textFirst)
        if first > Date() { Thread.sleep(until: first) }
        cond.lock()
        let until = start.addingTimeInterval(Self.pickerWaitMax)
        while Date() < until {
            if sends > 0 { _ = cond.wait(until: until); continue }
            let quietAt = lastSendEnd.addingTimeInterval(0.3)
            if quietAt <= Date() { break }
            _ = cond.wait(until: min(quietAt, until))
        }
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        guard sends == 0 else { cond.unlock(); log("tapback picker gave up: a send still running ms=\(ms)"); return nil }
        picker = true
        cond.unlock()
        return ms
    }

    func endPicker() {
        cond.lock()
        picker = false
        cond.broadcast()
        cond.unlock()
    }
}
