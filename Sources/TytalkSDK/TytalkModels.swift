import Foundation

// MARK: - Core Enums (ObjC-compatible for mixed Swift/ObjC apps)

/// Audio session volume mode matching GME `sound_type` semantics:
/// - `communication` (0): Voice chat / in-call volume with aggressive hardware AEC.
/// - `media` (1): Media volume mode so hardware volume keys adjust media volume and music stays clear.
@objc public enum TytalkSoundType: Int, Codable, Sendable {
    case communication = 0
    case media = 1
}

/// Preferred or active audio output route on mobile devices.
@objc public enum TytalkAudioRoute: Int, Codable, Sendable {
    case auto = 0
    case speaker = 1
    case earpiece = 2
    case bluetooth = 3
    case wiredHeadset = 4
}

@objc public enum TytalkConnectionState: Int, Sendable {
    case idle = 0
    case connecting = 1
    case connected = 2
    case reconnecting = 3
    case disconnected = 4
    case failed = 5
}

@objc public enum TytalkInterruptionPhase: Int, Sendable {
    case began = 0
    case ended = 1
}

// MARK: - Wire Models

public struct TytalkICEServer: Codable, Equatable, Sendable {
    public let urls: [String]
    public let username: String?
    public let credential: String?

    public init(urls: [String], username: String? = nil, credential: String? = nil) {
        self.urls = urls
        self.username = username
        self.credential = credential
    }
}

public struct TytalkSlotGrant: Codable, Equatable, Sendable {
    public let slot: Int
    public let uid: String
    public let sourceKind: String
    public let epoch: UInt64
    public let expiresAt: Int64

    enum CodingKeys: String, CodingKey {
        case slot, uid, epoch
        case sourceKind = "source_kind"
        case expiresAt = "expires_at"
    }

    public init(slot: Int, uid: String, sourceKind: String = "mic", epoch: UInt64 = 1, expiresAt: Int64 = 0) {
        self.slot = slot
        self.uid = uid
        self.sourceKind = sourceKind
        self.epoch = epoch
        self.expiresAt = expiresAt
    }
}

public struct TytalkChatMessage: Codable, Equatable, Sendable {
    public let id: String
    public let roomId: String?
    public let uid: String
    public let role: String?
    public let text: String
    public let sentAt: Int64

    enum CodingKeys: String, CodingKey {
        case id, uid, role, text
        case roomId = "room_id"
        case sentAt = "sent_at"
    }
}

public struct TytalkHandRaise: Codable, Equatable, Sendable {
    public let uid: String
    public let raisedAt: Int64

    enum CodingKeys: String, CodingKey {
        case uid
        case raisedAt = "raised_at"
    }
}

/// Real-time speaking volume indicator correlated to a room participant UID (0..100).
public struct TytalkUserVolume: Equatable, Sendable {
    public let uid: String
    public let slot: Int
    /// Normalized speaking volume on 0..100 scale (compatible with GME `USER_VOLUMES`).
    public let volume: Int
    public let isLocal: Bool
    public let isSpeaking: Bool

    public init(uid: String, slot: Int, volume: Int, isLocal: Bool, isSpeaking: Bool) {
        self.uid = uid
        self.slot = slot
        self.volume = max(0, min(100, volume))
        self.isLocal = isLocal
        self.isSpeaking = isSpeaking
    }
}

public struct TytalkRegionProbeItem: Equatable, Sendable {
    public let region: String
    public let endpoint: String
    public let ok: Bool
    public let rttMs: Int?
    public let error: String?
}

public struct TytalkRegionProbeResult: Equatable, Sendable {
    public let bestRegion: String
    public let rttMs: Int?
    public let results: [TytalkRegionProbeItem]
}

public struct TytalkListenResponse: Codable, Sendable {
    public let sessionId: String
    public let nodeId: String
    public let nodeRegion: String?
    public let homeRegion: String?
    public let answerSDP: String
    public let slotCount: Int
    public let roomEpoch: UInt64
    public let expiresAt: Int64?
    public let grants: [TytalkSlotGrant]?
    public let iceServers: [TytalkICEServer]?

    enum CodingKeys: String, CodingKey {
        case grants
        case sessionId = "session_id"
        case nodeId = "node_id"
        case nodeRegion = "node_region"
        case homeRegion = "home_region"
        case answerSDP = "answer_sdp"
        case slotCount = "slot_count"
        case roomEpoch = "room_epoch"
        case expiresAt = "expires_at"
        case iceServers = "ice_servers"
    }
}

public struct TytalkPublishResponse: Codable, Sendable {
    public let sessionId: String
    public let nodeId: String
    public let nodeRegion: String?
    public let homeRegion: String?
    public let slot: Int
    public let slotEpoch: UInt64
    public let bitrateBps: Int?
    public let answerSDP: String
    public let roomEpoch: UInt64
    public let expiresAt: Int64?
    public let grants: [TytalkSlotGrant]?
    public let iceServers: [TytalkICEServer]?

    enum CodingKeys: String, CodingKey {
        case slot, grants
        case sessionId = "session_id"
        case nodeId = "node_id"
        case nodeRegion = "node_region"
        case homeRegion = "home_region"
        case slotEpoch = "slot_epoch"
        case bitrateBps = "bitrate_bps"
        case answerSDP = "answer_sdp"
        case roomEpoch = "room_epoch"
        case expiresAt = "expires_at"
        case iceServers = "ice_servers"
    }
}

// MARK: - Configuration & Errors

public struct TytalkRoomConfig: Sendable {
    public var baseURL: URL
    public var roomToken: String
    public var uid: String
    public var slotCount: Int
    public var preferredRegion: String?
    public var soundType: TytalkSoundType
    public var audioRoute: TytalkAudioRoute
    public var autoReconnect: Bool
    /// Speaking volume callback polling interval in milliseconds (default 400ms, matching GME).
    public var volumeIntervalMs: Int
    /// Threshold (0..100) above which `TytalkUserVolume.isSpeaking` becomes true (default 6).
    public var speakingThreshold: Int
    public var iceServers: [TytalkICEServer]

    public init(
        baseURL: URL,
        roomToken: String,
        uid: String = "",
        slotCount: Int = 8,
        preferredRegion: String? = nil,
        soundType: TytalkSoundType = .communication,
        audioRoute: TytalkAudioRoute = .auto,
        autoReconnect: Bool = true,
        volumeIntervalMs: Int = 400,
        speakingThreshold: Int = 6,
        iceServers: [TytalkICEServer] = []
    ) {
        self.baseURL = baseURL
        self.roomToken = roomToken
        self.uid = uid
        self.slotCount = max(1, min(20, slotCount))
        self.preferredRegion = preferredRegion
        self.soundType = soundType
        self.audioRoute = audioRoute
        self.autoReconnect = autoReconnect
        self.volumeIntervalMs = max(100, volumeIntervalMs)
        self.speakingThreshold = max(1, min(100, speakingThreshold))
        self.iceServers = iceServers
    }
}

public enum TytalkError: Error, LocalizedError, Equatable {
    case notJoined
    case alreadyJoined
    case invalidURL
    case httpError(statusCode: Int, message: String)
    case webrtcNotLinked
    case signalingFailed(String)

    public var errorDescription: String? {
        switch self {
        case .notJoined: return "TytalkRoom: join room first"
        case .alreadyJoined: return "TytalkRoom: already joined"
        case .invalidURL: return "TytalkRoom: invalid baseURL"
        case .httpError(let code, let msg): return "TytalkRoom HTTP \(code): \(msg)"
        case .webrtcNotLinked: return "TytalkRoom: WebRTC framework not linked; link GoogleWebRTC or inject a custom TytalkWebRTCFactory"
        case .signalingFailed(let msg): return "TytalkRoom signaling failed: \(msg)"
        }
    }
}

// MARK: - Delegate

public protocol TytalkRoomDelegate: AnyObject {
    func tytalkRoom(_ room: TytalkRoom, didJoin nodeId: String, region: String?, homeRegion: String?)
    func tytalkRoom(_ room: TytalkRoom, didChangeConnectionState state: TytalkConnectionState, side: String)
    func tytalkRoom(_ room: TytalkRoom, didUpdateSlots grants: [TytalkSlotGrant], roomEpoch: UInt64)
    func tytalkRoom(_ room: TytalkRoom, didUpdateUserVolumes volumes: [TytalkUserVolume])
    func tytalkRoom(_ room: TytalkRoom, didChangeAudioRoute route: TytalkAudioRoute)
    func tytalkRoom(_ room: TytalkRoom, didChangeSoundType soundType: TytalkSoundType)
    func tytalkRoom(_ room: TytalkRoom, didExperienceAudioInterruption phase: TytalkInterruptionPhase, shouldResume: Bool)
    func tytalkRoom(_ room: TytalkRoom, didReceiveChat message: TytalkChatMessage)
    func tytalkRoom(_ room: TytalkRoom, didUpdateHands hands: [TytalkHandRaise])
    func tytalkRoom(_ room: TytalkRoom, didEndWithReason reason: String)
    func tytalkRoom(_ room: TytalkRoom, didEncounterError error: Error)
}

public extension TytalkRoomDelegate {
    func tytalkRoom(_ room: TytalkRoom, didJoin nodeId: String, region: String?, homeRegion: String?) {}
    func tytalkRoom(_ room: TytalkRoom, didChangeConnectionState state: TytalkConnectionState, side: String) {}
    func tytalkRoom(_ room: TytalkRoom, didUpdateSlots grants: [TytalkSlotGrant], roomEpoch: UInt64) {}
    func tytalkRoom(_ room: TytalkRoom, didUpdateUserVolumes volumes: [TytalkUserVolume]) {}
    func tytalkRoom(_ room: TytalkRoom, didChangeAudioRoute route: TytalkAudioRoute) {}
    func tytalkRoom(_ room: TytalkRoom, didChangeSoundType soundType: TytalkSoundType) {}
    func tytalkRoom(_ room: TytalkRoom, didExperienceAudioInterruption phase: TytalkInterruptionPhase, shouldResume: Bool) {}
    func tytalkRoom(_ room: TytalkRoom, didReceiveChat message: TytalkChatMessage) {}
    func tytalkRoom(_ room: TytalkRoom, didUpdateHands hands: [TytalkHandRaise]) {}
    func tytalkRoom(_ room: TytalkRoom, didEndWithReason reason: String) {}
    func tytalkRoom(_ room: TytalkRoom, didEncounterError error: Error) {}
}
