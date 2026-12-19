#if os(iOS)
import AVFAudio
import Foundation

private final class NotificationObserverStore: @unchecked Sendable {
    private let lock = NSLock()
    private var observers: [NSObjectProtocol] = []

    func replace(with newObservers: [NSObjectProtocol]) {
        lock.lock()
        let old = observers
        observers = newObservers
        lock.unlock()
        for observer in old {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func removeAll() {
        lock.lock()
        let old = observers
        observers = []
        lock.unlock()
        for observer in old {
            NotificationCenter.default.removeObserver(observer)
        }
    }
}

/// Optional iOS-only helper that observes `AVAudioSession` interruption and
/// route-change notifications and maps them to recommended transport actions.
///
/// The host still owns the audio-session category, mode, policy, Now Playing
/// integration, and final product decisions. This coordinator only observes
/// the shared session and optionally pauses/resumes the attached player.
@MainActor
public final class DabAudioSessionCoordinator {
    /// Phase of an audio-session interruption.
    public enum InterruptionPhase: Sendable, Equatable {
        /// The system interrupted audio playback.
        case began
        /// The interruption ended; `shouldResume` reflects the system hint
        /// (`AVAudioSession.InterruptionOptions.shouldResume`).
        case ended(shouldResume: Bool)
    }

    /// Simplified route-change category mapped from
    /// `AVAudioSession.RouteChangeReason`.
    public enum RouteChangeKind: Sendable, Equatable {
        /// A new output route became available.
        case newDeviceAvailable
        /// The previous output route became unavailable.
        case oldDeviceUnavailable
        /// The audio session category changed.
        case categoryChange
        /// The existing route's configuration changed.
        case routeConfigurationChange
        /// An explicit output override changed.
        case override
        /// Any other or unrecognized route-change reason.
        case unknown
    }

    /// The player whose transport the coordinator may pause/resume.
    public let player: DabPlayer

    /// Pause active playback when an interruption begins. Defaults to true.
    public var autoPauseOnInterruption: Bool

    /// Resume after an interruption only when the system sets `shouldResume`
    /// and the player was active before the interruption. Defaults to false;
    /// hosts may prefer to decide this themselves in `onInterruption`.
    public var autoResumeAfterInterruption: Bool

    /// Pause active playback when the previous output route becomes
    /// unavailable (for example headphones are unplugged). Defaults to false.
    public var pauseOnOldDeviceUnavailable: Bool

    /// Called on the main actor after the coordinator handles an interruption
    /// phase (including optional pause/resume).
    public var onInterruption: ((InterruptionPhase) -> Void)?

    /// Called on the main actor after the coordinator handles a route change
    /// (including optional pause on an unavailable old device).
    public var onRouteChange: ((RouteChangeKind) -> Void)?

    private let observerStore = NotificationObserverStore()
    private var isObserving = false
    private var wasActiveBeforeInterruption = false

    /// Creates a coordinator attached to `player`. The host remains responsible
    /// for configuring and activating `AVAudioSession`, route selection UI, and
    /// deciding whether the supplied transport policy is appropriate.
    public init(
        player: DabPlayer,
        autoPauseOnInterruption: Bool = true,
        autoResumeAfterInterruption: Bool = false,
        pauseOnOldDeviceUnavailable: Bool = false
    ) {
        self.player = player
        self.autoPauseOnInterruption = autoPauseOnInterruption
        self.autoResumeAfterInterruption = autoResumeAfterInterruption
        self.pauseOnOldDeviceUnavailable = pauseOnOldDeviceUnavailable
    }

    deinit {
        observerStore.removeAll()
    }

    /// Start observing the shared `AVAudioSession`. Idempotent.
    public func startObserving() {
        guard !isObserving else { return }
        isObserving = true
        let center = NotificationCenter.default
        let session = AVAudioSession.sharedInstance()

        let interruptionObserver = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let typeRaw = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? NSNumber)?.uintValue ?? 0
            let optionsRaw = (notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? NSNumber)?.uintValue ?? 0
            Task { @MainActor [weak self] in
                self?.handleInterruption(typeRaw: typeRaw, optionsRaw: optionsRaw)
            }
        }
        let routeObserver = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { [weak self] notification in
            let reasonRaw = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? NSNumber)?.uintValue ?? 0
            Task { @MainActor [weak self] in
                self?.handleRouteChange(reasonRaw: reasonRaw)
            }
        }
        observerStore.replace(with: [interruptionObserver, routeObserver])
    }

    /// Stop observing notifications and clear any recorded pre-interruption
    /// transport state. Idempotent.
    public func stopObserving() {
        guard isObserving else { return }
        isObserving = false
        observerStore.removeAll()
        wasActiveBeforeInterruption = false
    }

    private func handleInterruption(typeRaw: UInt, optionsRaw: UInt) {
        guard let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }
        let isActive = AudioSessionInterruptionPolicy.isActive(player.state)
        switch type {
        case .began:
            let action = AudioSessionInterruptionPolicy.began(
                isActive: isActive,
                autoPause: autoPauseOnInterruption,
                wasActiveBeforeInterruption: &wasActiveBeforeInterruption
            )
            if action == .pause {
                player.pause()
            }
            onInterruption?(.began)
        case .ended:
            let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
            let shouldResume = options.contains(.shouldResume)
            let action = AudioSessionInterruptionPolicy.ended(
                shouldResumeFromSystem: shouldResume,
                autoResume: autoResumeAfterInterruption,
                wasActiveBeforeInterruption: &wasActiveBeforeInterruption
            )
            if action == .resume {
                player.resume()
            }
            onInterruption?(.ended(shouldResume: shouldResume))
        @unknown default:
            break
        }
    }

    private func handleRouteChange(reasonRaw: UInt) {
        let reason = AVAudioSession.RouteChangeReason(rawValue: reasonRaw)
        let kind = Self.routeKind(from: reason)
        if kind == .oldDeviceUnavailable,
           pauseOnOldDeviceUnavailable,
           AudioSessionInterruptionPolicy.isActive(player.state) {
            player.pause()
        }
        onRouteChange?(kind)
    }

    private static func routeKind(
        from reason: AVAudioSession.RouteChangeReason?
    ) -> RouteChangeKind {
        switch reason {
        case .newDeviceAvailable:
            return .newDeviceAvailable
        case .oldDeviceUnavailable:
            return .oldDeviceUnavailable
        case .categoryChange:
            return .categoryChange
        case .routeConfigurationChange:
            return .routeConfigurationChange
        case .override:
            return .override
        default:
            return .unknown
        }
    }
}
#endif
