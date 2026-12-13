import Foundation
#if os(iOS)
import AVFoundation
#endif

/// Platform-agnostic audio session controller contract so both iOS AVAudioSession and
/// headless macOS unit tests exercise identical sound_type, route, and phone-call interruption logic.
public protocol TytalkAudioSessionControlling: AnyObject {
    var soundType: TytalkSoundType { get }
    var preferredRoute: TytalkAudioRoute { get }
    var activeRoute: TytalkAudioRoute { get }
    var isActive: Bool { get }

    var onRouteChanged: ((TytalkAudioRoute) -> Void)? { get set }
    var onInterruption: ((TytalkInterruptionPhase, Bool) -> Void)? { get set }

    func activate(soundType: TytalkSoundType, route: TytalkAudioRoute) throws
    func setSoundType(_ soundType: TytalkSoundType) throws
    func setAudioRoute(_ route: TytalkAudioRoute) throws
    func deactivate()
}

#if os(iOS)
/// Native iOS AVAudioSession controller implementing:
/// - `sound_type = 0` (communication / `.voiceChat`) vs `sound_type = 1` (media / `.default`)
/// - Speakerphone / Earpiece / Bluetooth HFP+A2DP / Wired Headset hot-switching
/// - Phone call & Siri interruption pause + automatic AVAudioSession re-activation & route restoration
/// - `mediaServicesWereResetNotification` crash-safe recovery
public final class TytalkIOSAudioSessionManager: TytalkAudioSessionControlling {
    public private(set) var soundType: TytalkSoundType = .communication
    public private(set) var preferredRoute: TytalkAudioRoute = .auto
    public private(set) var activeRoute: TytalkAudioRoute = .speaker
    public private(set) var isActive: Bool = false

    public var onRouteChanged: ((TytalkAudioRoute) -> Void)?
    public var onInterruption: ((TytalkInterruptionPhase, Bool) -> Void)?

    private let session: AVAudioSession
    private var observers: [NSObjectProtocol] = []

    public init(session: AVAudioSession = .sharedInstance()) {
        self.session = session
    }

    deinit {
        deactivate()
    }

    public func activate(soundType: TytalkSoundType, route: TytalkAudioRoute) throws {
        self.soundType = soundType
        self.preferredRoute = route
        installObserversIfNeeded()
        try applySessionConfiguration()
        try session.setActive(true, options: [])
        isActive = true
        refreshActiveRoute(notify: true)
    }

    public func setSoundType(_ soundType: TytalkSoundType) throws {
        self.soundType = soundType
        guard isActive else { return }
        try applySessionConfiguration()
        refreshActiveRoute(notify: true)
    }

    public func setAudioRoute(_ route: TytalkAudioRoute) throws {
        self.preferredRoute = route
        guard isActive else { return }
        try applySessionConfiguration()
        refreshActiveRoute(notify: true)
    }

    public func deactivate() {
        removeObservers()
        if isActive {
            try? session.overrideOutputAudioPort(.none)
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            isActive = false
        }
    }

    private func applySessionConfiguration() throws {
        var options: AVAudioSession.CategoryOptions = [.allowBluetooth, .allowBluetoothA2DP, .mixWithOthers]
        if preferredRoute == .speaker || (preferredRoute == .auto && !hasExternalHeadsetConnected()) {
            options.insert(.defaultToSpeaker)
        }
        let mode: AVAudioSession.Mode = (soundType == .communication) ? .voiceChat : .default
        try session.setCategory(.playAndRecord, mode: mode, options: options)
        try session.setPreferredSampleRate(48_000)
        try session.setPreferredIOBufferDuration(0.02)

        switch preferredRoute {
        case .speaker:
            try session.overrideOutputAudioPort(.speaker)
        case .earpiece:
            // Clear speaker override and avoid Bluetooth/defaultToSpeaker when forcing earpiece
            var earOpts: AVAudioSession.CategoryOptions = [.mixWithOthers]
            try session.setCategory(.playAndRecord, mode: mode, options: earOpts)
            try session.overrideOutputAudioPort(.none)
        case .bluetooth:
            try session.overrideOutputAudioPort(.none)
            if let btInput = session.availableInputs?.first(where: {
                $0.portType == .bluetoothHFP || $0.portType == .bluetoothLE
            }) {
                try? session.setPreferredInput(btInput)
            }
        case .wiredHeadset, .auto:
            try session.overrideOutputAudioPort(.none)
        }
    }

    private func hasExternalHeadsetConnected() -> Bool {
        let outputs = session.currentRoute.outputs
        return outputs.contains { port in
            port.portType == .bluetoothHFP ||
            port.portType == .bluetoothA2DP ||
            port.portType == .bluetoothLE ||
            port.portType == .headphones ||
            port.portType == .usbAudio
        }
    }

    private func detectCurrentRoute() -> TytalkAudioRoute {
        for out in session.currentRoute.outputs {
            switch out.portType {
            case .bluetoothHFP, .bluetoothA2DP, .bluetoothLE:
                return .bluetooth
            case .headphones, .usbAudio:
                return .wiredHeadset
            case .builtInSpeaker:
                return .speaker
            case .builtInReceiver:
                return .earpiece
            default:
                continue
            }
        }
        return preferredRoute == .earpiece ? .earpiece : .speaker
    }

    private func refreshActiveRoute(notify: Bool) {
        let detected = detectCurrentRoute()
        if detected != activeRoute {
            activeRoute = detected
            if notify {
                onRouteChanged?(detected)
            }
        }
    }

    private func installObserversIfNeeded() {
        guard observers.isEmpty else { return }
        let nc = NotificationCenter.default

        observers.append(nc.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
        ) { [weak self] note in
            self?.handleInterruptionNotification(note)
        })

        observers.append(nc.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            guard let self = self, self.isActive else { return }
            // Re-enforce speaker preference if a headset was unplugged while in .auto/.speaker
            if self.preferredRoute == .speaker || (self.preferredRoute == .auto && !self.hasExternalHeadsetConnected()) {
                try? self.session.overrideOutputAudioPort(.speaker)
            }
            self.refreshActiveRoute(notify: true)
        })

        observers.append(nc.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            guard let self = self, self.isActive else { return }
            try? self.applySessionConfiguration()
            try? self.session.setActive(true, options: [])
            self.refreshActiveRoute(notify: true)
        })
    }

    private func removeObservers() {
        let nc = NotificationCenter.default
        for obs in observers {
            nc.removeObserver(obs)
        }
        observers.removeAll()
    }

    private func handleInterruptionNotification(_ note: Notification) {
        guard let info = note.userInfo,
              let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else {
            return
        }
        switch type {
        case .began:
            onInterruption?(.began, false)
        case .ended:
            let optsRaw = info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            let opts = AVAudioSession.InterruptionOptions(rawValue: optsRaw)
            let shouldResume = opts.contains(.shouldResume)
            if isActive {
                try? applySessionConfiguration()
                try? session.setActive(true, options: [])
                refreshActiveRoute(notify: true)
            }
            onInterruption?(.ended, shouldResume)
        @unknown default:
            break
        }
    }
}
#endif

/// Cross-platform fallback audio session controller (used on macOS tests or headless environments).
public final class TytalkStubAudioSessionController: TytalkAudioSessionControlling {
    public private(set) var soundType: TytalkSoundType = .communication
    public private(set) var preferredRoute: TytalkAudioRoute = .auto
    public private(set) var activeRoute: TytalkAudioRoute = .speaker
    public private(set) var isActive: Bool = false

    public var onRouteChanged: ((TytalkAudioRoute) -> Void)?
    public var onInterruption: ((TytalkInterruptionPhase, Bool) -> Void)?

    public init() {}

    public func activate(soundType: TytalkSoundType, route: TytalkAudioRoute) throws {
        self.soundType = soundType
        self.preferredRoute = route
        self.isActive = true
        self.activeRoute = (route == .auto) ? .speaker : route
    }

    public func setSoundType(_ soundType: TytalkSoundType) throws {
        self.soundType = soundType
    }

    public func setAudioRoute(_ route: TytalkAudioRoute) throws {
        self.preferredRoute = route
        let next: TytalkAudioRoute = (route == .auto) ? .speaker : route
        if next != activeRoute {
            activeRoute = next
            onRouteChanged?(next)
        }
    }

    public func deactivate() {
        isActive = false
    }

    /// Test helper to simulate an incoming cellular/VoIP phone call interruption.
    public func simulateInterruption(phase: TytalkInterruptionPhase, shouldResume: Bool = true) {
        onInterruption?(phase, shouldResume)
    }

    /// Test helper to simulate plugging/unplugging Bluetooth or wired headset.
    public func simulateHardwareRouteChange(to route: TytalkAudioRoute) {
        activeRoute = route
        onRouteChanged?(route)
    }
}
