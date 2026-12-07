import Foundation
import GlanceCore

public struct RexOriginJumper: RexOriginJumperProtocol {
    public init() {}

    public func jump(server: String?, sessionID: String?, blockID: String) async -> PaneJumpResult {
        let destination = [server, sessionID, blockID].compactMap { $0 }.joined(separator: " · ")
        return .failed(destination: destination, reason: "Pane jump not yet implemented")
    }
}
