import Foundation

enum PhoneLocation {
    private static let folder = support.appendingPathComponent("phone")
    private static let wait: TimeInterval = 70

    static func point(_ job: [String: Any]) -> String? {
        if job["clear"] as? Bool == true { return "clear" }
        guard let lat = (job["lat"] as? NSNumber)?.doubleValue, let lng = (job["lng"] as? NSNumber)?.doubleValue,
              lat.isFinite, lng.isFinite, abs(lat) <= 90, abs(lng) <= 180 else { return nil }
        return String(format: "%.6f %.6f", lat, lng)
    }

    static func move(to point: String) -> JobResult {
        guard fresh(state()) else { return .failed("phone_holder_off") }
        let request = UUID().uuidString
        guard (try? Data("\(point) \(request)\n".utf8).write(to: folder.appendingPathComponent("target"), options: .atomic)) != nil else {
            return .failed("phone_not_set")
        }
        let until = Date().addingTimeInterval(wait)
        while Date() < until {
            let now = state()
            if now["request"] as? String == request, fresh(now) {
                if now["state"] as? String == "held" { return .done() }
                if now["state"] as? String == "failed" { return .failed("phone_unreachable") }
            }
            usleep(250_000)
        }
        return .failed("phone_unreachable")
    }

    private static func state() -> [String: Any] {
        guard let d = try? Data(contentsOf: folder.appendingPathComponent("state.json")) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:]
    }

    private static func fresh(_ state: [String: Any]) -> Bool {
        guard let at = (state["at"] as? NSNumber)?.doubleValue else { return false }
        return abs(Date().timeIntervalSince1970 - at) < 15
    }
}
