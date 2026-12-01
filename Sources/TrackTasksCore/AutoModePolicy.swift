import Foundation

/// Permission mode of one launch of a queue job. Auto mode is Claude's classifier, not a sandbox.
public enum AutoModePolicy {
    public struct Facts: Sendable {
        public var enabled: Bool
        public var agentHasAutoMode: Bool
        public var codeLane: Bool
        public var ownWorktree: Bool
        public var planning: Bool
        public var review: Bool
        /// Text from outside: `source:`, `foreignSource`, `foreignLog`.
        public var foreign: Bool
        /// Container or server: the run doesn't get the mode there.
        public var elsewhere: Bool
        public var fullAccess: Bool

        public init(enabled: Bool, agentHasAutoMode: Bool, codeLane: Bool, ownWorktree: Bool, planning: Bool = false,
                    review: Bool = false, foreign: Bool = false, elsewhere: Bool = false, fullAccess: Bool = false) {
            self.enabled = enabled
            self.agentHasAutoMode = agentHasAutoMode
            self.codeLane = codeLane
            self.ownWorktree = ownWorktree
            self.planning = planning
            self.review = review
            self.foreign = foreign
            self.elsewhere = elsewhere
            self.fullAccess = fullAccess
        }
    }

    public static func mode(_ f: Facts) -> AgentPermissionMode {
        if f.fullAccess { return .bypass }
        let auto = f.enabled && f.agentHasAutoMode && f.codeLane && f.ownWorktree && !f.planning && !f.review && !f.foreign && !f.elsewhere
        return auto ? .auto : .ask
    }
}
