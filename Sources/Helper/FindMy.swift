import Foundation
import Messages
import FindMyLocate
import FindMyUICore

@_cdecl("zazu_request_stamped")
public func requestStamped(_ card: MSMessage) -> Bool {
    MessagePayload(from: card)?.timestamp != nil
}

@_cdecl("zazu_request_with_id")
public func requestWithID(_ bare: MSMessage, _ id: NSString) -> MSMessage? {
    guard let p = MessagePayload(from: bare) else { return nil }
    return MessagePayload(id: id as String, kind: p.kind, timestamp: Date(), initialLocation: nil).createMSMessage()
}

@_cdecl("zazu_ask_card")
public func askCard(_ handle: NSString, _ from: NSString?, _ bare: MSMessage,
                    _ done: @escaping @convention(block) (MSMessage?, NSString?) -> Void) {
    let finish = { (card: MSMessage?, why: String?) in DispatchQueue.main.async { done(card, why as NSString?) } }
    guard let p = MessagePayload(from: bare) else { finish(nil, "no_payload"); return }
    func fml(_ id: NSString) -> Handle {
        Handle(withID: id as String, serverID: nil, pushIdentifiers: [], expiresByGroupId: [:], siblingIdentifiers: [])
    }
    Task {
        do {
            _ = try await Session.sharedSession(origin: .messagesApp).sendFriendshipInvite(to: fml(handle),
                                                                                    from: from.map(fml),
                                                                                    isFromGroup: false)
            finish(MessagePayload(id: p.id, kind: p.kind, timestamp: Date(), initialLocation: nil).createMSMessage(), nil)
        } catch {
            finish(nil, "ask_failed")
        }
    }
}

@_cdecl("zazu_fml_stream")
public func fmlLive(_ handle: NSString, _ seconds: Double, _ newerThanMs: Int64,
                      _ done: @escaping @convention(block) (NSDictionary) -> Void) {
    let id = handle as String
    var finished = false
    let lock = NSLock()
    let finish = { (d: [String: Any]) in
        lock.lock(); let first = !finished; finished = true; lock.unlock()
        if first { DispatchQueue.main.async { done(d as NSDictionary) } }
    }
    Task {
        let s = Session.sharedSession(origin: .messagesApp)
        var h = Handle(withID: id, serverID: nil, pushIdentifiers: [], expiresByGroupId: [:], siblingIdentifiers: [])
        if let all = try? await s.allFriends(), let f = all.following.first(where: { $0.handle.identifier == id }) {
            h = f.handle
        }
        do {
            let stream = try await s.startRefreshingLocation(forHandles: [h], priority: .live)
            let stopper = Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                try? await s.stopRefreshingLocation(forHandles: [h], priority: .live)
                finish(["why": "no_fix"])
            }
            for await change in stream {
                guard case .updated(let l, let who) = change, who.identifier == id else { continue }
                if Int64(l.date.timeIntervalSince1970 * 1000) <= newerThanMs { continue }
                finish(["found": true, "lat": l.latitude, "lng": l.longitude, "accuracyM": l.horizontalAccuracy,
                        "atMs": Int64(l.date.timeIntervalSince1970 * 1000)])
                break
            }
            stopper.cancel()
            try? await s.stopRefreshingLocation(forHandles: [h], priority: .live)
            finish(["why": "stream_ended"])
        } catch {
            finish(["why": "error"])
        }
    }
}
