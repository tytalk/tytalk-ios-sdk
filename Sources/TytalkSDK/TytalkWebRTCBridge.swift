import Foundation

/// Per-track audio level snapshot collected from WebRTC `getStats()` (RFC 6464 / decoded PCM energy).
public struct TytalkAudioLevelsSnapshot: Sendable {
    /// Local microphone normalized level (0.0 .. 1.0).
    public let localMicLevel: Double
    /// Remote slot index -> normalized audio level (0.0 .. 1.0).
    public let remoteSlotLevels: [Int: Double]

    public init(localMicLevel: Double = 0.0, remoteSlotLevels: [Int: Double] = [:]) {
        self.localMicLevel = localMicLevel
        self.remoteSlotLevels = remoteSlotLevels
    }
}

public protocol TytalkPeerConnection: AnyObject {
    var onConnectionStateChange: ((TytalkConnectionState) -> Void)? { get set }
    var onDataChannelOpen: (() -> Void)? { get set }
    var onDataChannelMessage: ((String) -> Void)? { get set }

    func createListenOffer(slotCount: Int) async throws -> String
    func createPublishOffer(stereoMusic: Bool) async throws -> String
    func setRemoteAnswer(_ sdp: String) async throws
    func setAudioSendBitrate(_ maxBitrateBps: Int)
    func setLocalMicEnabled(_ enabled: Bool)
    func setRemoteAudioEnabled(_ enabled: Bool)
    func sendDataChannelText(_ text: String) -> Bool
    func fetchAudioLevels() async -> TytalkAudioLevelsSnapshot
    func close()
}

public protocol TytalkWebRTCFactory: AnyObject {
    func makePeerConnection(iceServers: [TytalkICEServer]) throws -> TytalkPeerConnection
}

#if canImport(WebRTC)
import WebRTC

/// Production Google WebRTC (`WebRTC.xcframework`) adapter compiled automatically
/// whenever `WebRTC` is linked into the host iOS Xcode project.
public final class TytalkGoogleWebRTCFactory: TytalkWebRTCFactory {
    private let factory: RTCPeerConnectionFactory

    public init() {
        RTCInitializeSSL()
        let encoderFactory = RTCDefaultVideoEncoderFactory()
        let decoderFactory = RTCDefaultVideoDecoderFactory()
        self.factory = RTCPeerConnectionFactory(encoderFactory: encoderFactory, decoderFactory: decoderFactory)
    }

    public func makePeerConnection(iceServers: [TytalkICEServer]) throws -> TytalkPeerConnection {
        return try TytalkGooglePeerConnection(factory: factory, iceServers: iceServers)
    }
}

final class TytalkGooglePeerConnection: NSObject, TytalkPeerConnection, RTCPeerConnectionDelegate, RTCDataChannelDelegate {
    var onConnectionStateChange: ((TytalkConnectionState) -> Void)?
    var onDataChannelOpen: (() -> Void)?
    var onDataChannelMessage: ((String) -> Void)?

    private let factory: RTCPeerConnectionFactory
    private let pc: RTCPeerConnection
    private var eventsDC: RTCDataChannel?
    private var localAudioTrack: RTCAudioTrack?
    private var localSender: RTCRtpSender?
    private var remoteAudioTracks: [Int: RTCAudioTrack] = [:]
    private var remoteMuted: Bool = false
    private var iceGatherContinuation: CheckedContinuation<Void, Never>?

    init(factory: RTCPeerConnectionFactory, iceServers: [TytalkICEServer]) throws {
        self.factory = factory
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.bundlePolicy = .maxBundle
        config.continualGatheringPolicy = .gatherOnce
        config.iceServers = iceServers.map {
            RTCIceServer(urlStrings: $0.urls, username: $0.username, credential: $0.credential)
        }
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let conn = factory.peerConnection(with: config, constraints: constraints, delegate: nil) else {
            throw TytalkError.signalingFailed("failed to create RTCPeerConnection")
        }
        self.pc = conn
        super.init()
        self.pc.delegate = self
    }

    func createListenOffer(slotCount: Int) async throws -> String {
        let dcConfig = RTCDataChannelConfiguration()
        dcConfig.isOrdered = true
        if let dc = pc.dataChannel(forLabel: "events", configuration: dcConfig) {
            dc.delegate = self
            self.eventsDC = dc
        }
        let initCfg = RTCRtpTransceiverInit()
        initCfg.direction = .recvOnly
        for _ in 0..<slotCount {
            pc.addTransceiver(of: .audio, init: initCfg)
        }
        return try await createOfferAndGather()
    }

    func createPublishOffer(stereoMusic: Bool) async throws -> String {
        let constraints = RTCMediaConstraints(
            mandatoryConstraints: stereoMusic
                ? ["googEchoCancellation": "false", "googAutoGainControl": "false", "googNoiseSuppression": "false"]
                : ["googEchoCancellation": "true", "googAutoGainControl": "true", "googNoiseSuppression": "true"],
            optionalConstraints: nil
        )
        let source = factory.audioSource(with: constraints)
        let track = factory.audioTrack(with: source, trackId: stereoMusic ? "music" : "mic")
        self.localAudioTrack = track
        self.localSender = pc.add(track, streamIds: ["tytalk_pub"])
        return try await createOfferAndGather()
    }

    private func createOfferAndGather() async throws -> String {
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let offer: RTCSessionDescription = try await withCheckedThrowingContinuation { cont in
            pc.offer(for: constraints) { sdp, err in
                if let err = err { cont.resume(throwing: err); return }
                guard let sdp = sdp else { cont.resume(throwing: TytalkError.signalingFailed("empty offer")); return }
                cont.resume(returning: sdp)
            }
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setLocalDescription(offer) { err in
                if let err = err { cont.resume(throwing: err) } else { cont.resume() }
            }
        }
        await waitICEGathering(timeoutSec: 1.8)
        guard let localSDP = pc.localDescription?.sdp else {
            throw TytalkError.signalingFailed("missing localDescription")
        }
        return localSDP
    }

    private func waitICEGathering(timeoutSec: TimeInterval) async {
        if pc.iceGatheringState == .complete { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            self.iceGatherContinuation = cont
            DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSec) { [weak self] in
                self?.finishICEGather()
            }
        }
    }

    private func finishICEGather() {
        if let cont = iceGatherContinuation {
            iceGatherContinuation = nil
            cont.resume()
        }
    }

    func setRemoteAnswer(_ sdp: String) async throws {
        let desc = RTCSessionDescription(type: .answer, sdp: sdp)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setRemoteDescription(desc) { err in
                if let err = err { cont.resume(throwing: err) } else { cont.resume() }
            }
        }
    }

    func setAudioSendBitrate(_ maxBitrateBps: Int) {
        guard let sender = localSender, maxBitrateBps > 0 else { return }
        let params = sender.parameters
        if let first = params.encodings.first {
            first.maxBitrateBps = NSNumber(value: maxBitrateBps)
            sender.parameters = params
        }
    }

    func setLocalMicEnabled(_ enabled: Bool) {
        localAudioTrack?.isEnabled = enabled
    }

    func setRemoteAudioEnabled(_ enabled: Bool) {
        remoteMuted = !enabled
        for (_, track) in remoteAudioTracks {
            track.isEnabled = enabled
        }
    }

    func sendDataChannelText(_ text: String) -> Bool {
        guard let dc = eventsDC, dc.readyState == .open,
              let data = text.data(using: .utf8) else { return false }
        return dc.sendData(RTCDataBuffer(data: data, isBinary: false))
    }

    func fetchAudioLevels() async -> TytalkAudioLevelsSnapshot {
        await withCheckedContinuation { cont in
            pc.statistics { report in
                var localLevel = 0.0
                var remoteLevels: [Int: Double] = [:]
                for (_, stat) in report.statistics {
                    if stat.type == "media-source",
                       let kind = stat.values["kind"] as? String, kind == "audio",
                       let lvl = stat.values["audioLevel"] as? NSNumber {
                        localLevel = max(localLevel, lvl.doubleValue)
                    } else if stat.type == "inbound-rtp",
                              let kind = stat.values["kind"] as? String, kind == "audio",
                              let lvl = stat.values["audioLevel"] as? NSNumber {
                        let tid = (stat.values["trackIdentifier"] as? String) ?? ""
                        if tid.hasPrefix("slot_"), let idx = Int(tid.dropFirst("slot_".count)) {
                            remoteLevels[idx] = lvl.doubleValue
                        }
                    }
                }
                cont.resume(returning: TytalkAudioLevelsSnapshot(localMicLevel: localLevel, remoteSlotLevels: remoteLevels))
            }
        }
    }

    func close() {
        finishICEGather()
        eventsDC?.close()
        eventsDC = nil
        localAudioTrack = nil
        localSender = nil
        remoteAudioTracks.removeAll()
        pc.close()
    }

    // MARK: RTCPeerConnectionDelegate
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        if newState == .complete { finishICEGather() }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams mediaStreams: [RTCMediaStream]) {
        if let track = rtpReceiver.track as? RTCAudioTrack {
            track.isEnabled = !remoteMuted
            let tid = track.trackId
            let slot = tid.hasPrefix("slot_") ? (Int(tid.dropFirst("slot_".count)) ?? remoteAudioTracks.count) : remoteAudioTracks.count
            remoteAudioTracks[slot] = track
        }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        let mapped: TytalkConnectionState
        switch newState {
        case .new, .connecting: mapped = .connecting
        case .connected: mapped = .connected
        case .disconnected: mapped = .disconnected
        case .failed: mapped = .failed
        case .closed: mapped = .idle
        @unknown default: mapped = .disconnected
        }
        onConnectionStateChange?(mapped)
    }

    // MARK: RTCDataChannelDelegate
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        if dataChannel.readyState == .open { onDataChannelOpen?() }
    }
    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        if let txt = String(data: buffer.data, encoding: .utf8) {
            // A room-end handler can close this channel. Leave WebRTC's callback
            // stack first, preserving message order on a serial queue.
            DispatchQueue.main.async { [weak self] in self?.onDataChannelMessage?(txt) }
        }
    }
}
#endif
