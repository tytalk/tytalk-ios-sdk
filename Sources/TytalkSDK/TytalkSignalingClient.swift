import Foundation

/// Transport abstraction so unit tests and custom HTTP stacks can inject URLSession cleanly.
public protocol TytalkHTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

extension URLSession: TytalkHTTPTransport {}

/// Zero-dependency HTTPS signaling client for tytalk-control APIs.
public final class TytalkSignalingClient: Sendable {
    private let transport: TytalkHTTPTransport
    private let decoder: JSONDecoder
    private let encoder: JSONEncoder

    public init(transport: TytalkHTTPTransport = URLSession.shared) {
        self.transport = transport
        self.decoder = JSONDecoder()
        self.encoder = JSONEncoder()
    }

    public static func extractOfferFingerprint(from sdp: String) -> String {
        for rawLine in sdp.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.lowercased().hasPrefix("a=fingerprint:") else { continue }
            let rest = line.dropFirst("a=fingerprint:".count).trimmingCharacters(in: .whitespaces)
            let parts = rest.split(separator: " ")
            if parts.count == 2 && parts[0].lowercased() == "sha-256" {
                return parts[1].replacingOccurrences(of: ":", with: "").lowercased()
            }
        }
        return ""
    }

    /// Measure parallel HTTPS RTT to global `/api/v1/region/ping` endpoints and return the fastest reachable region.
    public func probeBestRegion(
        endpoints: [String: URL],
        timeoutSec: TimeInterval = 1.5
    ) async -> TytalkRegionProbeResult {
        let items: [TytalkRegionProbeItem] = await withTaskGroup(of: TytalkRegionProbeItem.self) { group in
            for (regionCode, baseURL) in endpoints {
                group.addTask { [transport] in
                    let pingURL = baseURL.appendingPathComponent("api/v1/region/ping")
                    var req = URLRequest(url: pingURL)
                    req.httpMethod = "GET"
                    req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
                    req.timeoutInterval = max(0.2, timeoutSec)
                    let t0 = Date()
                    do {
                        let (data, resp) = try await transport.data(for: req)
                        let rtt = max(0, Int((Date().timeIntervalSince(t0) * 1000.0).rounded()))
                        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                            return TytalkRegionProbeItem(
                                region: regionCode, endpoint: baseURL.absoluteString, ok: false, rttMs: nil, error: "HTTP \(code)"
                            )
                        }
                        var detectedRegion = regionCode
                        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                           let r = obj["region"] as? String, !r.isEmpty {
                            detectedRegion = r
                        }
                        return TytalkRegionProbeItem(
                            region: detectedRegion, endpoint: baseURL.absoluteString, ok: true, rttMs: rtt, error: nil
                        )
                    } catch {
                        return TytalkRegionProbeItem(
                            region: regionCode, endpoint: baseURL.absoluteString, ok: false, rttMs: nil, error: error.localizedDescription
                        )
                    }
                }
            }
            var out: [TytalkRegionProbeItem] = []
            for await item in group {
                out.append(item)
            }
            return out
        }

        let okSorted = items.filter { $0.ok && $0.rttMs != nil }.sorted { ($0.rttMs ?? Int.max) < ($1.rttMs ?? Int.max) }
        let failed = items.filter { !$0.ok }
        let combined = okSorted + failed
        return TytalkRegionProbeResult(
            bestRegion: okSorted.first?.region ?? "",
            rttMs: okSorted.first?.rttMs,
            results: combined
        )
    }

    public func negotiateListen(
        baseURL: URL,
        roomToken: String,
        offerSDP: String,
        preferredRegion: String?
    ) async throws -> TytalkListenResponse {
        var body: [String: Any] = ["offer_sdp": offerSDP]
        if let reg = preferredRegion, !reg.isEmpty {
            body["preferred_region"] = reg
        }
        return try await postJSON(baseURL: baseURL, path: "api/v1/media/listen", token: roomToken, body: body)
    }

    public func negotiatePublish(
        baseURL: URL,
        roomToken: String,
        offerSDP: String,
        sourceKind: String = "mic",
        force: Bool = false,
        preferredRegion: String?
    ) async throws -> TytalkPublishResponse {
        var body: [String: Any] = [
            "offer_sdp": offerSDP,
            "source_kind": sourceKind,
        ]
        if force {
            body["force"] = true
        }
        if let reg = preferredRegion, !reg.isEmpty {
            body["preferred_region"] = reg
        }
        return try await postJSON(baseURL: baseURL, path: "api/v1/media/publish", token: roomToken, body: body)
    }

    public func unpublish(baseURL: URL, roomToken: String, sourceKind: String = "mic") async throws {
        let _: EmptyResponse = try await postJSON(
            baseURL: baseURL,
            path: "api/v1/media/unpublish",
            token: roomToken,
            body: ["source_kind": sourceKind]
        )
    }

    public func sendChat(baseURL: URL, roomToken: String, text: String) async throws -> TytalkChatMessage {
        struct ChatResp: Codable { let message: TytalkChatMessage }
        let resp: ChatResp = try await postJSON(
            baseURL: baseURL,
            path: "api/v1/media/chat",
            token: roomToken,
            body: ["text": text]
        )
        return resp.message
    }

    public func setHandRaised(baseURL: URL, roomToken: String, raised: Bool) async throws -> [TytalkHandRaise] {
        struct HandResp: Codable { let hands: [TytalkHandRaise]? }
        let resp: HandResp = try await postJSON(
            baseURL: baseURL,
            path: "api/v1/media/hand",
            token: roomToken,
            body: ["raised": raised]
        )
        return resp.hands ?? []
    }

    private struct EmptyResponse: Codable {}

    private func postJSON<T: Decodable>(
        baseURL: URL,
        path: String,
        token: String,
        body: [String: Any]
    ) async throws -> T {
        let url = baseURL.appendingPathComponent(path)
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 10.0
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, resp) = try await transport.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw TytalkError.signalingFailed("non-HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            var msg = "HTTP \(http.statusCode)"
            if let errObj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let e = errObj["error"] as? String {
                msg = e
            }
            throw TytalkError.httpError(statusCode: http.statusCode, message: msg)
        }
        if T.self == EmptyResponse.self {
            return EmptyResponse() as! T
        }
        return try decoder.decode(T.self, from: data)
    }
}
