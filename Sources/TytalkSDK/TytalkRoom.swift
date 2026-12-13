import Foundation

/// High-level native iOS room client for tytalk with full GME/Agora voice feature parity:
/// - `sound_type` switching (`.communication` vs `.media`)
/// - Audio output route control (Speaker / Earpiece / Bluetooth / Wired Headset)
/// - Automatic phone-call & Siri interruption pause + audio session & WebRTC recovery
/// - Real-time `onUserVolumes` callback (400ms, 0..100 scale mapped to participant UID)
/// - Glitch-free `switchRoom(roomToken:)` (e.g., Werewolf main room <-> night wolf sub-room)
/// - Private per-listener `setMutedPeers(uids:)` on L-node (zero broadcast)
/// - Multi-region RTT probe (`probeBestRegion`) and automatic S/L failover reconnection
public final class TytalkRoom {
    public weak var delegate: TytalkRoomDelegate?

    public private(set) var config: TytalkRoomConfig
    public private(set) var isJoined: Bool = false
    public private(set) var isSpeaking: Bool = false
    public private(set) var isMicMuted: Bool = false
    public private(set) var isSpeakerMuted: Bool = false
    public private(set) var listenNodeId: String = ""
    public private(set) var publishNodeId: String = ""
    public private(set) var listenRegion: String = ""
    public private(set) var publishRegion: String = ""
    public private(set) var homeRegion: String = ""
    public private(set) var mySlot: Int = -1
    public private(set) var publishBitrateBps: Int = 32_000
    public private(set) var roomEpoch: UInt64 = 0
    public private(set) var grants: [TytalkSlotGrant] = []
    public private(set) var mutedPeers: [String] = []
    public private(set) var hands: [TytalkHandRaise] = []

    public var soundType: TytalkSoundType { audioSession.soundType }
    public var activeAudioRoute: TytalkAudioRoute { audioSession.activeRoute }

    private let signaling: TytalkSignalingClient
    private let webrtcFactory: TytalkWebRTCFactory?
    private let audioSession: TytalkAudioSessionControlling

    private var listenPC: TytalkPeerConnection?
    private var publishPC: TytalkPeerConnection?
    private var musicPC: TytalkPeerConnection?
    private var volumeTask: Task<Void, Never>?
    private var roomGeneration: UInt64 = 0
    private var isLeaving: Bool = false
    private var isEnded: Bool = false
    private var isReconnectingListen: Bool = false
    private var isReconnectingPublish: Bool = false

    // Saved states across phone-call interruptions
    private var interruptedWhileSpeaking: Bool = false
    private var preInterruptionMicMuted: Bool = false

    public init(
        config: TytalkRoomConfig,
        signaling: TytalkSignalingClient = TytalkSignalingClient(),
        webrtcFactory: TytalkWebRTCFactory? = nil,
        audioSession: TytalkAudioSessionControlling? = nil
    ) {
        self.config = config
        self.signaling = signaling
        if let wf = webrtcFactory {
            self.webrtcFactory = wf
        } else {
            #if canImport(WebRTC)
            self.webrtcFactory = TytalkGoogleWebRTCFactory()
            #else
            self.webrtcFactory = nil
            #endif
        }
        if let sess = audioSession {
            self.audioSession = sess
        } else {
            #if os(iOS)
            self.audioSession = TytalkIOSAudioSessionManager()
            #else
            self.audioSession = TytalkStubAudioSessionController()
            #endif
        }
        bindAudioSessionCallbacks()
    }

    deinit {
        volumeTask?.cancel()
        listenPC?.close()
        publishPC?.close()
        musicPC?.close()
    }

    // MARK: - Global Region Discovery

    public static func probeBestRegion(
        endpoints: [String: URL],
        timeoutSec: TimeInterval = 1.5,
        transport: TytalkHTTPTransport = URLSession.shared
    ) async -> TytalkRegionProbeResult {
        let client = TytalkSignalingClient(transport: transport)
        return await client.probeBestRegion(endpoints: endpoints, timeoutSec: timeoutSec)
    }

    // MARK: - Room Lifecycle

    @discardableResult
    public func join() async throws -> TytalkListenResponse {
        if isJoined { throw TytalkError.alreadyJoined }
        isLeaving = false
        isEnded = false
        try audioSession.activate(soundType: config.soundType, route: config.audioRoute)
        let resp = try await connectListen()
        isJoined = true
        startVolumeMonitor()
        delegate?.tytalkRoom(self, didJoin: listenNodeId, region: listenRegion, homeRegion: homeRegion)
        delegate?.tytalkRoom(self, didUpdateSlots: grants, roomEpoch: roomEpoch)
        return resp
    }

    /// Seamlessly switches to another room (e.g. Werewolf main room <-> night wolf sub-room)
    /// without deactivating the OS audio session, avoiding speaker click/re-init glitches.
    @discardableResult
    public func switchRoom(newRoomToken: String, slotCount: Int? = nil) async throws -> TytalkListenResponse {
        let wasSpeakerMuted = isSpeakerMuted
        teardownMediaSessionsOnly()
        config.roomToken = newRoomToken
        if let sc = slotCount {
            config.slotCount = max(1, min(20, sc))
        }
        isLeaving = false
        isEnded = false
        if !audioSession.isActive {
            try audioSession.activate(soundType: config.soundType, route: config.audioRoute)
        }
        let resp = try await connectListen()
        isJoined = true
        if wasSpeakerMuted {
            setSpeakerMuted(true)
        }
        startVolumeMonitor()
        delegate?.tytalkRoom(self, didJoin: listenNodeId, region: listenRegion, homeRegion: homeRegion)
        delegate?.tytalkRoom(self, didUpdateSlots: grants, roomEpoch: roomEpoch)
        return resp
    }

    public func leave() async { closeRoomMedia() }

    private func closeRoomMedia() {
        isLeaving = true
        teardownMediaSessionsOnly()
        audioSession.deactivate()
        delegate?.tytalkRoom(self, didChangeConnectionState: .disconnected, side: "listen")
    }

    // MARK: - Speaking / Mic / Speaker / Music

    @discardableResult
    public func startSpeaking() async throws -> TytalkPublishResponse {
        guard isJoined else { throw TytalkError.notJoined }
        let resp = try await connectPublish(sourceKind: "mic", force: false)
        isSpeaking = true
        isMicMuted = false
        return resp
    }

    public func stopSpeaking() async {
        publishPC?.close()
        publishPC = nil
        isSpeaking = false
        mySlot = -1
        publishNodeId = ""
        publishRegion = ""
        try? await signaling.unpublish(baseURL: config.baseURL, roomToken: config.roomToken, sourceKind: "mic")
    }

    public func setMicMuted(_ muted: Bool) {
        isMicMuted = muted
        publishPC?.setLocalMicEnabled(!muted)
    }

    /// Mute or unmute all remote audio playback (matches GME `EnableSpeaker(false/true)`).
    public func setSpeakerMuted(_ muted: Bool) {
        isSpeakerMuted = muted
        listenPC?.setRemoteAudioEnabled(!muted)
    }

    /// Privately mute specific remote publisher UIDs on L-node (zero broadcast, zero downlink bandwidth).
    @discardableResult
    public func setMutedPeers(_ uids: [String]) -> [String] {
        var seen = Set<String>()
        var clean: [String] = []
        for raw in uids {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && seen.insert(trimmed).inserted {
                clean.append(trimmed)
                if clean.count >= 64 { break }
            }
        }
        mutedPeers = clean
        sendMutedPeersOverDC()
        return clean
    }

    @discardableResult
    public func startMusic(force: Bool = false) async throws -> TytalkPublishResponse {
        guard isJoined else { throw TytalkError.notJoined }
        return try await connectPublish(sourceKind: "music", force: force)
    }

    public func stopMusic() async {
        musicPC?.close()
        musicPC = nil
        try? await signaling.unpublish(baseURL: config.baseURL, roomToken: config.roomToken, sourceKind: "music")
    }

    // MARK: - Native Mobile Audio Controls (sound_type & Route)

    /// Switch between Communication (0, in-call AEC) and Media (1, media volume) modes dynamically.
    public func setSoundType(_ soundType: TytalkSoundType) throws {
        config.soundType = soundType
        try audioSession.setSoundType(soundType)
        delegate?.tytalkRoom(self, didChangeSoundType: soundType)
    }

    /// Switch audio output between Speaker, Earpiece, Bluetooth, or Auto.
    public func setAudioRoute(_ route: TytalkAudioRoute) throws {
        config.audioRoute = route
        try audioSession.setAudioRoute(route)
    }

    // MARK: - Room Interactions

    public func sendChat(_ text: String) async throws -> TytalkChatMessage {
        try await signaling.sendChat(baseURL: config.baseURL, roomToken: config.roomToken, text: text)
    }

    public func setHandRaised(_ raised: Bool) async throws -> [TytalkHandRaise] {
        let updated = try await signaling.setHandRaised(baseURL: config.baseURL, roomToken: config.roomToken, raised: raised)
        hands = updated
        delegate?.tytalkRoom(self, didUpdateHands: updated)
        return updated
    }

    // MARK: - Internal Media Plumbing

    private func connectListen() async throws -> TytalkListenResponse {
        guard let factory = webrtcFactory else { throw TytalkError.webrtcNotLinked }
        listenPC?.close()
        let pc = try factory.makePeerConnection(iceServers: config.iceServers)
        listenPC = pc
        pc.setRemoteAudioEnabled(!isSpeakerMuted)

        pc.onDataChannelOpen = { [weak self, weak pc] in
            guard let self, let pc, self.listenPC === pc else { return }
            self.sendMutedPeersOverDC()
        }
        pc.onDataChannelMessage = { [weak self, weak pc] text in
            guard let self, let pc, self.listenPC === pc, !self.isLeaving, !self.isEnded else { return }
            self.handleDataChannelMessage(text)
        }
        pc.onConnectionStateChange = { [weak self, weak pc] state in
            guard let self = self, let pc = pc, self.listenPC === pc else { return }
            self.delegate?.tytalkRoom(self, didChangeConnectionState: state, side: "listen")
            if state == .failed && self.config.autoReconnect && !self.isLeaving && !self.isEnded {
                let generation = self.roomGeneration
                Task { await self.reconnectListen(generation: generation) }
            }
        }

        let offerSDP = try await pc.createListenOffer(slotCount: config.slotCount)
        guard listenPC === pc else { throw CancellationError() }
        let resp = try await signaling.negotiateListen(
            baseURL: config.baseURL,
            roomToken: config.roomToken,
            offerSDP: offerSDP,
            preferredRegion: config.preferredRegion
        )
        guard listenPC === pc else { throw CancellationError() }
        try await pc.setRemoteAnswer(resp.answerSDP)
        guard listenPC === pc else { throw CancellationError() }
        if let ice = resp.iceServers, !ice.isEmpty {
            config.iceServers = ice
        }
        listenNodeId = resp.nodeId
        listenRegion = resp.nodeRegion ?? ""
        homeRegion = resp.homeRegion ?? ""
        roomEpoch = resp.roomEpoch
        grants = resp.grants ?? []
        return resp
    }

    private func connectPublish(sourceKind: String, force: Bool) async throws -> TytalkPublishResponse {
        guard let factory = webrtcFactory else { throw TytalkError.webrtcNotLinked }
        let isMusic = (sourceKind == "music")
        let pc = try factory.makePeerConnection(iceServers: config.iceServers)
        if isMusic {
            musicPC?.close()
            musicPC = pc
        } else {
            publishPC?.close()
            publishPC = pc
            pc.onConnectionStateChange = { [weak self, weak pc] state in
                guard let self = self, let pc = pc, self.publishPC === pc else { return }
                self.delegate?.tytalkRoom(self, didChangeConnectionState: state, side: "publish")
                if state == .failed && self.isSpeaking && self.config.autoReconnect && !self.isLeaving && !self.isEnded {
                    let generation = self.roomGeneration
                    Task { await self.reconnectPublish(generation: generation) }
                }
            }
        }

        let offerSDP = try await pc.createPublishOffer(stereoMusic: isMusic)
        guard (isMusic ? musicPC : publishPC) === pc else { throw CancellationError() }
        let resp = try await signaling.negotiatePublish(
            baseURL: config.baseURL,
            roomToken: config.roomToken,
            offerSDP: offerSDP,
            sourceKind: sourceKind,
            force: force,
            preferredRegion: config.preferredRegion
        )
        guard (isMusic ? musicPC : publishPC) === pc else { throw CancellationError() }
        try await pc.setRemoteAnswer(resp.answerSDP)
        guard (isMusic ? musicPC : publishPC) === pc else { throw CancellationError() }
        let bitrate = resp.bitrateBps ?? (isMusic ? 96_000 : 32_000)
        pc.setAudioSendBitrate(bitrate)
        if !isMusic {
            publishBitrateBps = bitrate
            publishNodeId = resp.nodeId
            publishRegion = resp.nodeRegion ?? ""
            mySlot = resp.slot
            if isMicMuted {
                pc.setLocalMicEnabled(false)
            }
        }
        if let g = resp.grants {
            grants = g
            delegate?.tytalkRoom(self, didUpdateSlots: grants, roomEpoch: roomEpoch)
        }
        return resp
    }

    private func reconnectListen(generation: UInt64) async {
        guard generation == roomGeneration, !isReconnectingListen, !isLeaving, !isEnded else { return }
        isReconnectingListen = true
        defer { isReconnectingListen = false }
        delegate?.tytalkRoom(self, didChangeConnectionState: .reconnecting, side: "listen")
        let delaysNs: [UInt64] = [200_000_000, 500_000_000, 1_000_000_000, 2_000_000_000]
        for delay in delaysNs {
            if generation != roomGeneration || isLeaving || isEnded { return }
            if (try? await connectListen()) != nil {
                delegate?.tytalkRoom(self, didChangeConnectionState: .connected, side: "listen")
                return
            }
            try? await Task.sleep(nanoseconds: delay)
        }
    }

    private func reconnectPublish(generation: UInt64) async {
        guard generation == roomGeneration, !isReconnectingPublish, isSpeaking, !isLeaving, !isEnded else { return }
        isReconnectingPublish = true
        defer { isReconnectingPublish = false }
        delegate?.tytalkRoom(self, didChangeConnectionState: .reconnecting, side: "publish")
        let delaysNs: [UInt64] = [200_000_000, 600_000_000, 1_200_000_000, 2_000_000_000]
        for delay in delaysNs {
            if generation != roomGeneration || !isSpeaking || isLeaving || isEnded { return }
            do {
                _ = try await connectPublish(sourceKind: "mic", force: false)
                delegate?.tytalkRoom(self, didChangeConnectionState: .connected, side: "publish")
                return
            } catch let err as TytalkError {
                guard generation == roomGeneration else { return }
                if case .httpError(let code, _) = err, (code == 401 || code == 403) {
                    isSpeaking = false
                    mySlot = -1
                    publishNodeId = ""
                    publishRegion = ""
                    publishPC?.close()
                    publishPC = nil
                    delegate?.tytalkRoom(self, didEncounterError: err)
                    delegate?.tytalkRoom(self, didChangeConnectionState: .disconnected, side: "publish")
                    return
                }
            } catch {
                // Transient network/ICE error; fall through to backoff retry
            }
            try? await Task.sleep(nanoseconds: delay)
        }
    }

    private func sendMutedPeersOverDC() {
        guard let pc = listenPC else { return }
        let payload: [String: Any] = ["type": "mute_peers", "uids": mutedPeers]
        if let data = try? JSONSerialization.data(withJSONObject: payload),
           let text = String(data: data, encoding: .utf8) {
            _ = pc.sendDataChannelText(text)
        }
    }

    private func handleDataChannelMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = obj["type"] as? String else {
            return
        }
        let decoder = JSONDecoder()
        switch type {
        case "slots":
            if let rawGrants = obj["grants"],
               let gData = try? JSONSerialization.data(withJSONObject: rawGrants),
               let parsed = try? decoder.decode([TytalkSlotGrant].self, from: gData) {
                grants = parsed
                if let ep = obj["room_epoch"] as? UInt64 { roomEpoch = ep }
                delegate?.tytalkRoom(self, didUpdateSlots: grants, roomEpoch: roomEpoch)
            }
        case "chat":
            if let rawChat = obj["chat"],
               let cData = try? JSONSerialization.data(withJSONObject: rawChat),
               let msg = try? decoder.decode(TytalkChatMessage.self, from: cData) {
                delegate?.tytalkRoom(self, didReceiveChat: msg)
            }
        case "hands":
            if let rawHands = obj["hands"],
               let hData = try? JSONSerialization.data(withJSONObject: rawHands),
               let parsed = try? decoder.decode([TytalkHandRaise].self, from: hData) {
                hands = parsed
                delegate?.tytalkRoom(self, didUpdateHands: hands)
            }
        case "publish_grant_revoked":
            guard let targetUid = obj["target_uid"] as? String, !targetUid.isEmpty, targetUid == config.uid else { return }
            if let music = musicPC {
                musicPC = nil
                music.close()
                delegate?.tytalkRoom(self, didChangeConnectionState: .disconnected, side: "music")
            }
            if publishPC != nil {
                isSpeaking = false
                mySlot = -1
                publishNodeId = ""
                publishRegion = ""
                publishPC?.close()
                publishPC = nil
                delegate?.tytalkRoom(self, didChangeConnectionState: .disconnected, side: "publish")
            }
        case "republish":
            if isSpeaking && config.autoReconnect && !isLeaving && !isEnded {
                let generation = self.roomGeneration
                Task { await self.reconnectPublish(generation: generation) }
            }
        case "ended":
            isEnded = true
            let reason = (obj["reason"] as? String) ?? "ended"
            closeRoomMedia()
            delegate?.tytalkRoom(self, didEndWithReason: reason)
        default:
            break
        }
    }

    // MARK: - Audio Session & Phone-Call Interruption Recovery

    private func bindAudioSessionCallbacks() {
        audioSession.onRouteChanged = { [weak self] route in
            guard let self = self else { return }
            self.delegate?.tytalkRoom(self, didChangeAudioRoute: route)
        }
        audioSession.onInterruption = { [weak self] phase, shouldResume in
            guard let self = self else { return }
            switch phase {
            case .began:
                self.interruptedWhileSpeaking = self.isSpeaking
                self.preInterruptionMicMuted = self.isMicMuted
                if self.isSpeaking {
                    self.publishPC?.setLocalMicEnabled(false)
                }
                self.delegate?.tytalkRoom(self, didExperienceAudioInterruption: .began, shouldResume: false)
            case .ended:
                if self.isJoined {
                    try? self.audioSession.setSoundType(self.config.soundType)
                    try? self.audioSession.setAudioRoute(self.config.audioRoute)
                    self.listenPC?.setRemoteAudioEnabled(!self.isSpeakerMuted)
                    if self.interruptedWhileSpeaking && self.isSpeaking && !self.preInterruptionMicMuted {
                        self.publishPC?.setLocalMicEnabled(true)
                    }
                }
                self.interruptedWhileSpeaking = false
                self.delegate?.tytalkRoom(self, didExperienceAudioInterruption: .ended, shouldResume: shouldResume)
            }
        }
    }

    // MARK: - Real-time Speaking Volume Correlator (slot -> UID, 0..100)

    private func startVolumeMonitor() {
        volumeTask?.cancel()
        let intervalNs = UInt64(config.volumeIntervalMs) * 1_000_000
        volumeTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: intervalNs)
                guard let self = self, self.isJoined else { return }
                let volumes = await self.pollUserVolumesOnce()
                if !Task.isCancelled && self.isJoined && !volumes.isEmpty {
                    self.delegate?.tytalkRoom(self, didUpdateUserVolumes: volumes)
                }
            }
        }
    }

    /// Collects current local + remote audio levels and maps each active virtual slot to its publisher UID.
    public func pollUserVolumesOnce() async -> [TytalkUserVolume] {
        var result: [TytalkUserVolume] = []
        let threshold = config.speakingThreshold

        if isSpeaking && !isMicMuted, let pub = publishPC {
            let snap = await pub.fetchAudioLevels()
            let vol = Int((max(0.0, min(1.0, snap.localMicLevel)) * 100.0).rounded())
            if !config.uid.isEmpty {
                result.append(TytalkUserVolume(
                    uid: config.uid,
                    slot: mySlot,
                    volume: vol,
                    isLocal: true,
                    isSpeaking: vol >= threshold
                ))
            }
        }

        if !isSpeakerMuted, let lis = listenPC {
            let snap = await lis.fetchAudioLevels()
            var uidBySlot: [Int: String] = [:]
            for g in grants where g.sourceKind == "mic" || g.sourceKind == "music" {
                uidBySlot[g.slot] = g.uid
            }
            for (slot, level) in snap.remoteSlotLevels.sorted(by: { $0.key < $1.key }) {
                guard let uid = uidBySlot[slot], uid != config.uid else { continue }
                let vol = Int((max(0.0, min(1.0, level)) * 100.0).rounded())
                result.append(TytalkUserVolume(
                    uid: uid,
                    slot: slot,
                    volume: vol,
                    isLocal: false,
                    isSpeaking: vol >= threshold
                ))
            }
        }
        return result
    }

    private func teardownMediaSessionsOnly() {
        volumeTask?.cancel()
        volumeTask = nil
        roomGeneration &+= 1
        interruptedWhileSpeaking = false
        roomEpoch = 0
        let oldListen = listenPC
        listenPC = nil
        isJoined = false
        publishPC?.close()
        publishPC = nil
        musicPC?.close()
        musicPC = nil
        oldListen?.close()
        isSpeaking = false
        isMicMuted = false
        mySlot = -1
        listenNodeId = ""
        publishNodeId = ""
        listenRegion = ""
        publishRegion = ""
        homeRegion = ""
        grants = []
        hands = []
    }
}
