import AVFoundation
import Foundation
import Speech

final class VoiceNotes {
    struct Result {
        let transcript: String?
        let durationMs: Int?
        let reason: String?
        let waitMs: Int
        let workMs: Int
        var source = "device"
    }

    static let workers = 1
    static let fileWait: TimeInterval = 20
    static let appleWait: TimeInterval = 1
    static func limit(durationMs: Int?) -> TimeInterval { max(10, Double(durationMs ?? 0) / 2000) }

    private let lock = NSLock()
    private var jobs: [Int64: Result?] = [:]
    private let pool = DispatchQueue(label: "zazu.voice", qos: .utility, attributes: .concurrent)
    private let slots = DispatchSemaphore(value: VoiceNotes.workers)
    private let recognizerQueue: OperationQueue = {
        let q = OperationQueue()
        q.name = "zazu.voice.recognizer"
        return q
    }()
    private let onDone: () -> Void

    init(onDone: @escaping () -> Void) {
        self.onDone = onDone
    }

    static var authorized: Bool { SFSpeechRecognizer.authorizationStatus() == .authorized }

    func start(row: Int64, file: @escaping () -> String?, apple: @escaping () -> String? = { nil }) {
        lock.lock()
        defer { lock.unlock() }
        guard jobs[row] == nil else { return }
        jobs[row] = .some(nil)
        let arrived = DispatchTime.now()
        pool.async { [self] in
            let r = transcribe(arrived: arrived, file: file, apple: apple)
            lock.lock()
            jobs[row] = r
            lock.unlock()
            log("voice row done ok=\(r.transcript != nil) source=\(r.source) len=\(r.transcript?.count ?? 0) "
                + "reason=\(r.reason ?? "-") duration_ms=\(r.durationMs ?? -1) wait_ms=\(r.waitMs) work_ms=\(r.workMs)")
            onDone()
        }
    }

    func peek(row: Int64) -> Result? {
        lock.lock()
        defer { lock.unlock() }
        return jobs[row] ?? nil
    }

    func forget(row: Int64) {
        lock.lock()
        jobs[row] = nil
        lock.unlock()
    }

    private func transcribe(arrived: DispatchTime, file: () -> String?, apple: () -> String?) -> Result {
        let appleBy = Date().addingTimeInterval(Self.appleWait)
        var said = apple()
        while said == nil, Date() < appleBy {
            Thread.sleep(forTimeInterval: 0.2)
            said = apple()
        }
        if let said {
            var r = Result(transcript: said, durationMs: file().flatMap { Self.duration(URL(fileURLWithPath: $0)) }, reason: nil,
                           waitMs: millis(since: arrived), workMs: 0)
            r.source = "apple"
            return r
        }
        let deadline = Date().addingTimeInterval(Self.fileWait)
        var path = file()
        while path == nil, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.25)
            path = file()
        }
        guard let path else { return Result(transcript: nil, durationMs: nil, reason: "no_file", waitMs: millis(since: arrived), workMs: 0) }
        slots.wait()
        defer { slots.signal() }
        let waitMs = millis(since: arrived)
        let t = DispatchTime.now()
        let (text, durationMs, reason) = Self.recognize(URL(fileURLWithPath: path), queue: recognizerQueue)
        return Result(transcript: text, durationMs: durationMs, reason: reason, waitMs: waitMs, workMs: millis(since: t))
    }

    static func duration(_ url: URL) -> Int? {
        guard let f = try? AVAudioFile(forReading: url), f.processingFormat.sampleRate > 0 else { return nil }
        return Int(Double(f.length) / f.processingFormat.sampleRate * 1000)
    }

    static func recognize(_ url: URL, queue: OperationQueue) -> (String?, Int?, String?) {
        let durationMs = duration(url)
        guard authorized else { return (nil, durationMs, "unauthorized") }
        guard let rec = SFSpeechRecognizer(locale: Locale(identifier: "en-US")), rec.isAvailable,
              rec.supportsOnDeviceRecognition else { return (nil, durationMs, "unavailable") }
        rec.queue = queue
        let req = SFSpeechURLRecognitionRequest(url: url)
        req.requiresOnDeviceRecognition = true
        req.shouldReportPartialResults = false
        req.addsPunctuation = true
        let done = DispatchSemaphore(value: 0)
        let box = NSLock()
        var text: String?
        var failed = false
        let task = rec.recognitionTask(with: req) { result, error in
            box.lock()
            defer { box.unlock() }
            if let result, result.isFinal {
                text = result.bestTranscription.formattedString
                done.signal()
            } else if error != nil {
                failed = true
                done.signal()
            }
        }
        if done.wait(timeout: .now() + limit(durationMs: durationMs)) == .timedOut {
            task.cancel()
            _ = done.wait(timeout: .now() + 5)
            return (nil, durationMs, "timeout")
        }
        box.lock()
        defer { box.unlock() }
        let words = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let words, !words.isEmpty { return (words, durationMs, nil) }
        return (nil, durationMs, failed ? "failed" : "empty")
    }

    static func authorize() -> Bool {
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            let done = DispatchSemaphore(value: 0)
            SFSpeechRecognizer.requestAuthorization { _ in done.signal() }
            _ = done.wait(timeout: .now() + 600)
        }
        return authorized
    }
}
