import Foundation
public enum ClientOrigin { case findMyApp, messagesApp, other }
public struct Handle: Hashable {
    public init(withID: String, serverID: String?, pushIdentifiers: [String], expiresByGroupId: [String: Double],
                siblingIdentifiers: [String]) { fatalError() }
    public var identifier: String { fatalError() }
    public var serverID: String? { fatalError() }
    public var siblingIdentifiers: [String] { fatalError() }
    public static func == (a: Handle, b: Handle) -> Bool { fatalError() }
    public func hash(into hasher: inout Hasher) { fatalError() }
}
public struct FriendshipRequestResult {
    public var requestIds: [Handle: String] { fatalError() }
}
public struct Friend { public var handle: Handle { fatalError() } }
public struct FriendContainer { public var following: [Friend] { fatalError() } }
public struct Location {
    public var latitude: Double { fatalError() }
    public var longitude: Double { fatalError() }
    public var horizontalAccuracy: Double { fatalError() }
    public var date: Date { fatalError() }
}
public enum LocatePriority { case shallow, backgroundProactive, live, backgroundAppRefresh }
public enum LocationStreamChange { case updated(Location, Handle), removed(Handle) }
public final class Session {
    public func startRefreshingLocation(forHandles: [Handle], priority: LocatePriority) async throws -> AsyncStream<LocationStreamChange> { fatalError() }
    public func stopRefreshingLocation(forHandles: [Handle], priority: LocatePriority) async throws { fatalError() }
    public func allFriends() async throws -> FriendContainer { fatalError() }
    public static func sharedSession(origin: ClientOrigin) -> Session { fatalError() }
    public func sendFriendshipInvite(to: Handle, from: Handle?, isFromGroup: Bool) async throws -> FriendshipRequestResult { fatalError() }
}
