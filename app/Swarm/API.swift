import Foundation

enum APIError: LocalizedError {
    case status(Int, String)
    case badURL

    var errorDescription: String? {
        switch self {
        case .status(let code, let text): text.isEmpty ? "HTTP \(code)" : "HTTP \(code): \(text)"
        case .badURL: "Bad server address"
        }
    }
}

/// swarmd on the Mac that runs Antigravity CLI. The address and token can be changed in Settings.
@MainActor
struct API {
    static var defaultBase: String {
        let s = (Bundle.main.object(forInfoDictionaryKey: "SwarmDefaultBase") as? String) ?? ""
        return s.isEmpty ? "http://127.0.0.1:41120" : s
    }
    static var defaultToken: String {
        (Bundle.main.object(forInfoDictionaryKey: "SwarmDefaultToken") as? String) ?? ""
    }

    var base: String
    var token: String

    /// Dedicated session for REST calls (GET/POST), isolated from the long-lived SSE stream
    /// so SSE traffic never head-of-line blocks message sends or session loads on the same HTTP/2 connection.
    private static let restSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 300
        config.httpMaximumConnectionsPerHost = 6
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    /// Dedicated session for the long-lived `/v1/events` SSE stream.
    private static let sseSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 900
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    private nonisolated static func makeDecoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }

    /// Decodes JSON off the main actor when payloads are non-trivial, keeping scrolling and typing smooth.
    private nonisolated static func decode<T: Decodable & Sendable>(_ type: T.Type, from data: Data) async throws -> T {
        if data.count >= 8192 {
            return try await Task.detached(priority: .userInitiated) {
                try makeDecoder().decode(type, from: data)
            }.value
        }
        return try makeDecoder().decode(type, from: data)
    }

    private func request(_ path: String, method: String = "GET", body: Data? = nil, timeout: TimeInterval = 60) throws -> URLRequest {
        let trimmed = base.hasSuffix("/") ? String(base.dropLast()) : base
        guard let url = URL(string: trimmed + path) else { throw APIError.badURL }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        if !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    private func check(_ data: Data, _ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else {
            var text = ""
            if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let e = obj["error"] as? String {
                text = e
            } else {
                text = String(decoding: data.prefix(200), as: UTF8.self)
            }
            throw APIError.status(http.statusCode, text)
        }
    }

    func get<T: Decodable & Sendable>(_ path: String, as: T.Type = T.self, timeout: TimeInterval = 60) async throws -> T {
        let (data, response) = try await Self.restSession.data(for: request(path, timeout: timeout))
        try check(data, response)
        return try await Self.decode(T.self, from: data)
    }

    func data(_ path: String, timeout: TimeInterval = 60) async throws -> Data {
        let (data, response) = try await Self.restSession.data(for: request(path, timeout: timeout))
        try check(data, response)
        return data
    }

    @discardableResult
    func post(_ path: String, _ body: [String: Any] = [:], timeout: TimeInterval = 60) async throws -> Data {
        let payload = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await Self.restSession.data(for: request(path, method: "POST", body: payload, timeout: timeout))
        try check(data, response)
        return data
    }

    private static func encode(_ attachments: [Attachment]) -> [[String: String]] {
        attachments.map { ["name": $0.name, "mime": $0.mime, "data": $0.data.base64EncodedString()] }
    }

    // MARK: Calls

    func sessions() async throws -> SessionList { try await get("/v1/sessions") }

    func detail(_ id: String, slim: Bool = true, limit: Int? = 80, before: String? = nil, includeSwarm: Bool? = nil) async throws -> DetailResponse {
        var params: [String] = []
        if slim { params.append("slim=1") }
        if let limit { params.append("limit=\(limit)") }
        if let before, !before.isEmpty {
            let encoded = before.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? before
            params.append("before=\(encoded)")
        }
        if let includeSwarm {
            params.append("include_swarm=\(includeSwarm ? 1 : 0)")
        }
        let query = params.isEmpty ? "" : "?" + params.joined(separator: "&")
        return try await get("/v1/sessions/\(id)\(query)", timeout: 120)
    }

    func swarm(_ coord: String) async throws -> SwarmDetail {
        struct Wrapped: Decodable, Sendable { var swarm: SwarmDetail }
        let raw = try await data("/v1/swarms/\(coord)", timeout: 60)
        if let wrapped = try? await Self.decode(Wrapped.self, from: raw) {
            return wrapped.swarm
        }
        return try await Self.decode(SwarmDetail.self, from: raw)
    }

    func meta() async throws -> Meta { try await get("/v1/meta") }

    func item(_ session: String, _ id: String) async throws -> Item {
        struct R: Decodable, Sendable { var item: Item }
        return try await get("/v1/sessions/\(session)/items/\(id)", as: R.self).item
    }

    func create(text: String, cwd: String?, model: String?, swarm: Bool, attachments: [Attachment]) async throws -> SessionSummary {
        struct R: Decodable, Sendable { var session: SessionSummary }
        var body: [String: Any] = ["text": text, "swarm": swarm]
        if let cwd { body["cwd"] = cwd }
        if let model { body["model"] = model }
        if !attachments.isEmpty { body["attachments"] = Self.encode(attachments) }
        let data = try await post("/v1/sessions", body, timeout: 300)
        return try await Self.decode(R.self, from: data).session
    }

    /// Returns the message as swarmd holds it: queued behind the running turn, or handed to the agent.
    /// `invert`: the other of steer and queue than the Message While Working setting (⌘⏎).
    func send(_ id: String, text: String, attachments: [Attachment], invert: Bool = false) async throws -> Item? {
        struct R: Decodable, Sendable { var item: Item? }
        var body: [String: Any] = ["text": text]
        if invert { body["invert"] = true }
        if !attachments.isEmpty { body["attachments"] = Self.encode(attachments) }
        let data = try await post("/v1/sessions/\(id)/messages", body, timeout: 300)
        return try? await Self.decode(R.self, from: data).item
    }

    func cancel(_ id: String) async throws { try await post("/v1/sessions/\(id)/cancel") }

    func setModel(_ id: String, model: String) async throws {
        try await post("/v1/sessions/\(id)/model", ["model": model], timeout: 200)
    }

    func organize(_ id: String, _ change: [String: Any]) async throws {
        try await post("/v1/sessions/\(id)/organize", change)
    }

    func setSections(_ names: [String]) async throws { try await post("/v1/sections", ["sections": names]) }

    func renameSection(_ old: String, to new: String) async throws {
        try await post("/v1/sections", ["rename": old, "to": new])
    }

    func answer(_ requestID: String, option: String) async throws {
        try await post("/v1/requests/\(requestID)", ["option": option])
    }

    func info(_ id: String) async throws -> SessionInfo { try await get("/v1/sessions/\(id)/info", timeout: 200) }

    func usage() async throws -> Usage { try await get("/v1/usage") }

    func config() async throws -> AgyConfig { try await get("/v1/settings") }

    func setConfig(_ key: String, _ value: Any) async throws -> AgyConfig {
        let data = try await post("/v1/settings", [key: value])
        return try await Self.decode(AgyConfig.self, from: data)
    }

    func setPlugin(_ name: String, enabled: Bool) async throws -> AgyConfig {
        let path = "/v1/plugins/" + (name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? name)
        let data = try await post(path, ["enabled": enabled], timeout: 60)
        return try await Self.decode(AgyConfig.self, from: data)
    }

    /// The live event stream on its own URLSession and background decoding task.
    /// Sends `v=2` for incremental `swarm_members`/`swarm_board` deltas (legacy swarmd ignores `v=2` safely).
    func events(since: Int, boot: String) -> AsyncThrowingStream<ServerEvent, Error> {
        let req: URLRequest
        do {
            req = try request("/v1/events?v=2&since=\(since)&boot=\(boot)", timeout: 45)
        } catch {
            return AsyncThrowingStream { $0.finish(throwing: error) }
        }
        let session = Self.sseSession
        return AsyncThrowingStream { continuation in
            let task = Task.detached(priority: .utility) {
                let decoder = Self.makeDecoder()
                let start = Date()
                var last = start
                var maxGap = 0.0
                var events = 0
                var connected = false
                func finish(_ how: String, _ error: Error?) {
                    var data: [String: Any] = ["ended": how, "events": events, "connected": connected,
                                               "max_gap_ms": (maxGap * 1000).rounded()]
                    if let error {
                        data["error"] = String(describing: error).prefix(300).description
                        if let u = error as? URLError { data["code"] = u.code.rawValue }
                    }
                    Telemetry.log("sse_end", ms: Date().timeIntervalSince(start) * 1000, data)
                }
                do {
                    let (bytes, response) = try await session.bytes(for: req)
                    if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                        throw APIError.status(http.statusCode, "")
                    }
                    connected = true
                    Telemetry.log("sse_connect", ms: Date().timeIntervalSince(start) * 1000)
                    last = Date()
                    var eventName: String?
                    for try await line in bytes.lines {
                        let gap = Date().timeIntervalSince(last)
                        last = Date()
                        maxGap = max(maxGap, gap)
                        // swarmd pings every 15 s: a longer silence means the link held the bytes back.
                        if gap > 25 { Telemetry.log("sse_stall", ms: gap * 1000) }
                        if line.isEmpty {
                            eventName = nil
                            continue
                        }
                        if line.hasPrefix("event:") {
                            eventName = line.dropFirst(6).trimmingCharacters(in: .whitespaces)
                            continue
                        }
                        guard line.hasPrefix("data:") else { continue }
                        let json = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        if var event = try? decoder.decode(ServerEvent.self, from: Data(json.utf8)) {
                            if event.type == nil || event.type?.isEmpty == true {
                                event.type = eventName
                            }
                            eventName = nil
                            events += 1
                            continuation.yield(event)
                        }
                    }
                    finish("closed", nil)
                    continuation.finish()
                } catch {
                    finish(error is CancellationError || Task.isCancelled ? "cancelled" : "error", error)
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
