import Foundation

/// Platform-neutral interruption transport policy shared with the iOS
/// AVAudioSession coordinator and covered by macOS unit tests.
enum AudioSessionInterruptionPolicy {
    enum Action: Equatable {
        case pause
        case resume
        case none
    }

    static func isActive(_ state: PlayerState) -> Bool {
        switch state {
        case .playing, .buffering:
            return true
        default:
            return false
        }
    }

    static func began(
        isActive: Bool,
        autoPause: Bool,
        wasActiveBeforeInterruption: inout Bool
    ) -> Action {
        wasActiveBeforeInterruption = isActive
        return autoPause && isActive ? .pause : .none
    }

    static func ended(
        shouldResumeFromSystem: Bool,
        autoResume: Bool,
        wasActiveBeforeInterruption: inout Bool
    ) -> Action {
        let wasActive = wasActiveBeforeInterruption
        wasActiveBeforeInterruption = false
        return autoResume && shouldResumeFromSystem && wasActive ? .resume : .none
    }
}
