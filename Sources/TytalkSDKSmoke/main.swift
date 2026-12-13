import Foundation
import TytalkSDK

final class SmokeHTTPTransport: TytalkHTTPTransport, @unchecked Sendable {
    var handler: ((URLRequest) async throws -> (Data, URLResponse))?
    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        guard let h = handler else { fatalError("handler not set") }
        return try await h(request)
    }
}

final class SmokePeerConnection: TytalkPeerConnection {
    var onConnectionStateChange: ((TytalkConnectionState) -> Void)?
    var onDataChannelOpen: (() -> Void)?
    var onDataChannelMessage: ((String) -> Void)?

    var lastBitrateBps: Int = 0
    var localMicEnabled: Bool = true
    var remoteAudioEnabled: Bool = true
    var sentDCTexts: [String] = []
    var closed: Bool = false
    var nextLevels: TytalkAudioLevelsSnapshot = TytalkAudioLevelsSnapshot()

    func createListenOffer(slotCount: Int) async throws -> String {
        return "v=0\r\na=fingerprint:sha-256 AA:BB:CC:DD\r\n"
    }
    func createPublishOffer(stereoMusic: Bool) async throws -> String {
        return "v=0\r\na=fingerprint:sha-256 11:22:33:44\r\n"
    }
    func setRemoteAnswer(_ sdp: String) async throws {}
    func setAudioSendBitrate(_ maxBitrateBps: Int) { lastBitrateBps = maxBitrateBps }
    func setLocalMicEnabled(_ enabled: Bool) { localMicEnabled = enabled }
    func setRemoteAudioEnabled(_ enabled: Bool) { remoteAudioEnabled = enabled }
    func sendDataChannelText(_ text: String) -> Bool {
        sentDCTexts.append(text)
        return true
    }
    func fetchAudioLevels() async -> TytalkAudioLevelsSnapshot { nextLevels }
    func close() { closed = true }
}

final class SmokeWebRTCFactory: TytalkWebRTCFactory {
    var created: [SmokePeerConnection] = []
    func makePeerConnection(iceServers: [TytalkICEServer]) throws -> TytalkPeerConnection {
        let pc = SmokePeerConnection()
        created.append(pc)
        return pc
    }
}

final class SmokeDelegate: TytalkRoomDelegate {
    var endReasons: [String] = []
    func tytalkRoom(_ room: TytalkRoom, didEndWithReason reason: String) {
        assertEq(room.isJoined, false, "media detached before end callback")
        endReasons.append(reason)
    }
    var joinedNodes: [String] = []
    var routes: [TytalkAudioRoute] = []
    var soundTypes: [TytalkSoundType] = []
    var interruptions: [(TytalkInterruptionPhase, Bool)] = []

    func tytalkRoom(_ room: TytalkRoom, didJoin nodeId: String, region: String?, homeRegion: String?) {
        joinedNodes.append(nodeId)
    }
    func tytalkRoom(_ room: TytalkRoom, didChangeAudioRoute route: TytalkAudioRoute) {
        routes.append(route)
    }
    func tytalkRoom(_ room: TytalkRoom, didChangeSoundType soundType: TytalkSoundType) {
        soundTypes.append(soundType)
    }
    func tytalkRoom(_ room: TytalkRoom, didExperienceAudioInterruption phase: TytalkInterruptionPhase, shouldResume: Bool) {
        interruptions.append((phase, shouldResume))
    }
}

func assertEq<T: Equatable>(_ got: T, _ want: T, _ label: String) {
    if got != want {
        fputs("FAIL [\(label)]: got=\(got) want=\(want)\n", stderr)
        exit(1)
    }
}

func jsonResp(url: URL, status: Int = 200, obj: [String: Any]) -> (Data, URLResponse) {
    let data = try! JSONSerialization.data(withJSONObject: obj)
    let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
    return (data, resp)
}

@main
struct TytalkSDKSmokeMain {
    static func main() async throws {
        // 1. Multi-region RTT probe
        let probeTransport = SmokeHTTPTransport()
        probeTransport.handler = { req in
            let url = req.url!
            if url.host == "hk.tytalk.cn" {
                try await Task.sleep(nanoseconds: 10_000_000)
                return jsonResp(url: url, obj: ["ok": true, "region": "ap-hongkong"])
            }
            if url.host == "sg.tytalk.cn" {
                try await Task.sleep(nanoseconds: 45_000_000)
                return jsonResp(url: url, obj: ["ok": true, "region": "ap-singapore"])
            }
            return jsonResp(url: url, status: 503, obj: ["error": "down"])
        }
        let probe = await TytalkRoom.probeBestRegion(
            endpoints: [
                "ap-hongkong": URL(string: "https://hk.tytalk.cn")!,
                "ap-singapore": URL(string: "https://sg.tytalk.cn")!,
                "eu-frankfurt": URL(string: "https://eu.tytalk.cn")!,
            ],
            timeoutSec: 1.0,
            transport: probeTransport
        )
        assertEq(probe.bestRegion, "ap-hongkong", "probeBestRegion")
        assertEq(probe.results.count, 3, "probe results count")
        assertEq(probe.results.last?.ok, false, "unhealthy region sorted last")

        // 2. Full mobile room lifecycle
        let transport = SmokeHTTPTransport()
        transport.handler = { req in
            let url = req.url!
            if url.path.hasSuffix("/api/v1/media/listen") {
                return jsonResp(url: url, obj: [
                    "session_id": "ls-1",
                    "node_id": "hk-l1",
                    "node_region": "ap-hongkong",
                    "home_region": "ap-hongkong",
                    "answer_sdp": "v=0\r\n",
                    "slot_count": 8,
                    "room_epoch": 1,
                    "grants": [
                        ["slot": 1, "uid": "bob", "source_kind": "mic", "epoch": 1, "expires_at": 9999999999]
                    ],
                ])
            }
            if url.path.hasSuffix("/api/v1/media/publish") {
                return jsonResp(url: url, obj: [
                    "session_id": "pb-1",
                    "node_id": "hk-s1",
                    "node_region": "ap-hongkong",
                    "home_region": "ap-hongkong",
                    "slot": 0,
                    "slot_epoch": 1,
                    "bitrate_bps": 24000,
                    "answer_sdp": "v=0\r\n",
                    "room_epoch": 1,
                ])
            }
            return jsonResp(url: url, obj: ["ok": true])
        }

        let factory = SmokeWebRTCFactory()
        let audio = TytalkStubAudioSessionController()
        let spy = SmokeDelegate()
        let room = TytalkRoom(
            config: TytalkRoomConfig(
                baseURL: URL(string: "https://hk.tytalk.cn")!,
                roomToken: "tok-main",
                uid: "alice",
                slotCount: 8,
                preferredRegion: probe.bestRegion,
                soundType: .communication,
                audioRoute: .speaker,
                volumeIntervalMs: 2000
            ),
            signaling: TytalkSignalingClient(transport: transport),
            webrtcFactory: factory,
            audioSession: audio
        )
        room.delegate = spy

        let joinResp = try await room.join()
        assertEq(joinResp.nodeId, "hk-l1", "join nodeId")
        assertEq(audio.isActive, true, "audio active on join")

        let pubResp = try await room.startSpeaking()
        assertEq(pubResp.slot, 0, "publish slot")
        assertEq(room.publishBitrateBps, 24_000, "24kbps server bitrate")
        let listenPC = factory.created[0]
        let pubPC = factory.created[1]
        assertEq(pubPC.lastBitrateBps, 24_000, "PC bitrate enforced")

        // sound_type & route switching
        try room.setSoundType(.media)
        assertEq(room.soundType, .media, "soundType media")
        try room.setAudioRoute(.bluetooth)
        try room.setAudioRoute(.earpiece)
        assertEq(spy.routes, [.bluetooth, .earpiece], "route callbacks")

        // Phone call interruption & automatic mic recovery
        assertEq(pubPC.localMicEnabled, true, "mic enabled before call")
        audio.simulateInterruption(phase: .began)
        assertEq(pubPC.localMicEnabled, false, "mic paused during call")
        audio.simulateInterruption(phase: .ended, shouldResume: true)
        assertEq(pubPC.localMicEnabled, true, "mic restored after call")
        assertEq(spy.interruptions.count, 2, "interruption callbacks")

        // Speaking volume correlation (local alice + slot_1 -> bob)
        pubPC.nextLevels = TytalkAudioLevelsSnapshot(localMicLevel: 0.72)
        listenPC.nextLevels = TytalkAudioLevelsSnapshot(remoteSlotLevels: [1: 0.45])
        let vols = await room.pollUserVolumesOnce()
        assertEq(vols.count, 2, "2 active speakers")
        assertEq(vols[0], TytalkUserVolume(uid: "alice", slot: 0, volume: 72, isLocal: true, isSpeaking: true), "alice volume")
        assertEq(vols[1], TytalkUserVolume(uid: "bob", slot: 1, volume: 45, isLocal: false, isSpeaking: true), "bob volume")

        // Private mute_peers & speaker mute
        room.setMutedPeers(["bob", "bob"])
        assertEq(room.mutedPeers, ["bob"], "deduped mutedPeers")
        assertEq(listenPC.sentDCTexts.count, 1, "mute_peers sent over DC")
        room.setSpeakerMuted(true)
        assertEq(listenPC.remoteAudioEnabled, false, "speaker muted")

        // Werewolf sub-room switch keeps audioSession warm!
        _ = try await room.switchRoom(newRoomToken: "tok-wolf")
        assertEq(audio.isActive, true, "audio stays active across switchRoom")
        assertEq(room.config.roomToken, "tok-wolf", "switched room token")
        assertEq(spy.joinedNodes.count, 2, "joined callback fired for sub-room")

        listenPC.onDataChannelMessage?(#"{"type":"ended","reason":"stale"}"#)
        assertEq(room.isJoined, true, "stale room end ignored")
        let current = factory.created.last!
        _ = try await room.startMusic()
        current.onDataChannelMessage?(#"{"type":"publish_grant_revoked","target_uid":"alice"}"#)
        assertEq(factory.created.last?.closed, true, "music-only revoke")
        _ = try await room.startMusic()
        _ = try await room.startSpeaking()
        current.onDataChannelMessage?(#"{"type":"ended","reason":"closed"}"#)
        current.onDataChannelMessage?(#"{"type":"ended","reason":"duplicate"}"#)
        assertEq(spy.endReasons, ["closed"], "exactly one end callback")
        assertEq(factory.created.allSatisfy { $0.closed }, true, "all media closed")
        assertEq(room.roomEpoch, 0, "epoch reset")
        assertEq(audio.isActive, false, "audio deactivated on ended")
        _ = try await room.join()
        await room.leave()
        assertEq(audio.isActive, false, "audio deactivated on leave")
        print("PASS TytalkSDKSmoke: iOS SDK assertions verified (region probe, 24kbps, sound_type, BT/earpiece route, phone call recovery, user volumes, mute_peers, switchRoom, room end)!")
    }
}
