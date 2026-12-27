import Foundation
import Messages
import CoreLocation
public enum CompositeAppViewState {
    case _unused
    public struct TranscriptInfo {
        public enum Kind { case _unused }
    }
}
public struct MessagePayload {
    public init?(from message: MSMessage) { fatalError() }
    public init(id: String, kind: CompositeAppViewState.TranscriptInfo.Kind, timestamp: Date?, initialLocation: CLLocation?) { fatalError() }
    public var id: String { fatalError() }
    public var kind: CompositeAppViewState.TranscriptInfo.Kind { fatalError() }
    public var timestamp: Date? { fatalError() }
    public func createMSMessage() -> MSMessage { fatalError() }
}
