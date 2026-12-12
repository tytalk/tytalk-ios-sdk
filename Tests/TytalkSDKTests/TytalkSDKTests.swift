#if canImport(XCTest)
import XCTest
@testable import TytalkSDK

final class TytalkSDKTests: XCTestCase {
    func testOfferFingerprintExtraction() {
        let sdp = "v=0\r\na=fingerprint:sha-256 AA:BB:11:22\r\n"
        XCTAssertEqual(TytalkSignalingClient.extractOfferFingerprint(from: sdp), "aabb1122")
    }

    func testSoundTypeRawValuesMatchGME() {
        XCTAssertEqual(TytalkSoundType.communication.rawValue, 0)
        XCTAssertEqual(TytalkSoundType.media.rawValue, 1)
    }
}
#endif
