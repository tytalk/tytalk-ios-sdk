# tytalk Native iOS SDK (`TytalkSDK`)

Official native Swift (iOS 13+ / ObjC-compatible) WebRTC voice & audio SDK for **tytalk**, engineered as a drop-in replacement for Tencent GME / Agora in mobile voice & werewolf apps.

## Core Mobile Capabilities
- **`sound_type` Volume Mode**: `.communication` (`0`, `AVAudioSession.Mode.voiceChat` + hardware AEC) ↔ `.media` (`1`, `AVAudioSession.Mode.default`, hardware volume keys adjust media volume).
- **Audio Route Management**: Automatic & manual switching between `.speaker`, `.earpiece`, `.bluetooth` (HFP/A2DP/BLE), and `.wiredHeadset` with `routeChangeNotification` updates.
- **Phone Call / Siri Interruption Recovery**: Automatically pauses mic on `.began`, re-activates `AVAudioSession`, restores `soundType` + `audioRoute` + mic state on `.ended`, and handles `mediaServicesWereResetNotification`.
- **Speaking Volume Callbacks (`400ms`, `0..100`)**: Correlates WebRTC `getStats()` `audioLevel` across virtual `slot_N` tracks to participant `uid` (`TytalkUserVolume`), matching GME `USER_VOLUMES`.
- **Glitch-Free Sub-Room Switching**: `room.switchRoom(newRoomToken:)` switches between main room and werewolf night sub-room without tearing down `AVAudioSession`.
- **Global Multi-Region Probe & Private Mute**: `TytalkRoom.probeBestRegion(endpoints:)` + private L-node `room.setMutedPeers(["bob"])`.

## Integration (SwiftPM or CocoaPods)

1. Add `sdk/ios` as a local/git Swift Package dependency (or via `TytalkSDK.podspec`).
2. Link Google `WebRTC.xcframework` (`GoogleWebRTC` / `stasel/WebRTC` SPM) — `TytalkGoogleWebRTCFactory` compiles automatically via `#if canImport(WebRTC)`.
3. Ensure `Info.plist` includes `NSMicrophoneUsageDescription` and `UIBackgroundModes: ["audio"]`.

```swift
import TytalkSDK

let probe = await TytalkRoom.probeBestRegion(endpoints: [
    "ap-hongkong": URL(string: "https://hk.tytalk.cc")!,
    "ap-singapore": URL(string: "https://api.tytalk.cc")!,
])

let room = TytalkRoom(config: TytalkRoomConfig(
    baseURL: URL(string: "https://api.tytalk.cc")!,
    roomToken: roomToken,
    uid: myUid,
    slotCount: 12,
    preferredRegion: probe.bestRegion,
    soundType: .communication, // 0 = communication, 1 = media
    audioRoute: .auto
))
room.delegate = self

try await room.join()
try await room.startSpeaking()
try room.setSoundType(.media)
try room.setAudioRoute(.bluetooth)

// Night werewolf sub-room switch (zero-leak separate room, keeps AVAudioSession warm)
try await room.switchRoom(newRoomToken: wolfNightRoomToken)
```

## Running Verification Tests (macOS Swift 5.9+, no Xcode required)

```bash
cd sdk/ios && swift run TytalkSDKSmoke
# Or inside Xcode:
cd sdk/ios && swift test
```
