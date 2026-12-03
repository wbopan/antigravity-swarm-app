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

/// The Agentix hub, which carries the runner's API to the machine that runs it and answers from its own
/// copy of the conversations while that machine is off.
@MainActor
struct API {
    nonisolated static var defaultBase: String {
        let configured = ((Bundle.main.object(forInfoDictionaryKey: "SwarmDefaultBase") as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return configured.isEmpty ? "http://127.0.0.1:41120" : configured
    }
    nonisolated static var defaultToken: String {
        (Bundle.main.object(forInfoDictionaryKey: "SwarmDefaultToken") as? String) ?? ""
    }

    nonisolated static var configuredBase: String {
        let saved = UserDefaults.standard.string(forKey: "base")?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (saved?.isEmpty == false ? saved! : defaultBase)
    }

    nonisolated static var configuredToken: String {
        let saved = UserDefaults.standard.string(forKey: "token")?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (saved?.isEmpty == false ? saved! : defaultToken)
    }

    var base: String
    var token: String

    /// Dedicated session for stateless background notification actions (Reply / Mark Read / Presence).
    nonisolated private static let backgroundSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 25
        config.timeoutIntervalForResource = 30
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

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

    /// Every request to the runner (through swarmd) is built here: the app's own calls, and the stateless ones a
    /// notification action makes in the background with the saved address and token.
    nonisolated static func makeRequest(base: String, token: String, _ path: String, method: String = "GET",
                                        body: Data? = nil, timeout: TimeInterval) throws -> URLRequest {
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

    private func request(_ path: String, method: String = "GET", body: Data? = nil, timeout: TimeInterval = 60) throws -> URLRequest {
        try Self.makeRequest(base: base, token: token, path, method: method, body: body, timeout: timeout)
    }

    nonisolated private static func check(_ data: Data, _ response: URLResponse) throws {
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

    /// Every REST call, also into the bug report's ring (`Trace`).
    private func load(_ req: URLRequest) async throws -> (Data, URLResponse) {
        let start = Date()
        let method = req.httpMethod ?? "GET"
        let path = String((req.url.map { $0.path + ($0.query.map { "?" + $0 } ?? "") } ?? "").prefix(160))
        // A request still out after a second goes into the ring too: one in flight when a bug report is
        // taken would otherwise not show at all (app-bugs#4: the new chat's POST waited 9 s, unseen).
        let waiting = Task.detached {
            try await Task.sleep(for: .seconds(1))
            Trace.log("http_wait", ["method": method, "path": path])
        }
        defer { waiting.cancel() }
        do {
            let (data, response) = try await Self.restSession.data(for: req)
            Trace.log("http", ["method": method, "path": path, "status": (response as? HTTPURLResponse)?.statusCode ?? 0,
                               "ms": Date().timeIntervalSince(start) * 1000, "bytes": data.count])
            return (data, response)
        } catch {
            Trace.log("http", ["method": method, "path": path, "ms": Date().timeIntervalSince(start) * 1000,
                               "error": String(describing: error).prefix(200).description])
            throw error
        }
    }

    func get<T: Decodable & Sendable>(_ path: String, as: T.Type = T.self, timeout: TimeInterval = 60) async throws -> T {
        let (data, response) = try await load(request(path, timeout: timeout))
        try Self.check(data, response)
        do {
            return try await Self.decode(T.self, from: data)
        } catch let error as DecodingError {
            Self.reportDecode(error, path: path, data: data, response: response)
            throw error
        }
    }

    /// A body that would not decode: which request, which key and what came back, since
    /// "The data couldn't be read because it isn't in the correct format" alone says nothing.
    nonisolated static func reportDecode(_ error: DecodingError, path: String, data: Data, response: URLResponse) {
        var key = "", why = ""
        switch error {
        case .typeMismatch(_, let c), .valueNotFound(_, let c), .dataCorrupted(let c):
            key = c.codingPath.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".")
            why = c.debugDescription
        case .keyNotFound(let k, let c):
            key = (c.codingPath + [k]).map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".")
            why = c.debugDescription
        @unknown default:
            why = String(describing: error)
        }
        let http = response as? HTTPURLResponse
        let row: [String: Any] = [
            "path": String(path.prefix(160)), "key": key, "why": String(why.prefix(300)),
            "status": http?.statusCode ?? 0, "type": http?.value(forHTTPHeaderField: "Content-Type") ?? "",
            "bytes": data.count, "head": String(decoding: data.prefix(200), as: UTF8.self),
        ]
        Telemetry.log("decode_error", row)
    }

    func data(_ path: String, timeout: TimeInterval = 60) async throws -> Data {
        let (data, response) = try await load(request(path, timeout: timeout))
        try Self.check(data, response)
        return data
    }

    @discardableResult
    func post(_ path: String, _ body: [String: Any] = [:], timeout: TimeInterval = 60) async throws -> Data {
        let payload = try JSONSerialization.data(withJSONObject: body)
        return try await postRaw(path, body: payload, timeout: timeout)
    }

    @discardableResult
    func postRaw(_ path: String, body: Data, timeout: TimeInterval = 60) async throws -> Data {
        let (data, response) = try await load(request(path, method: "POST", body: body, timeout: timeout))
        try Self.check(data, response)
        return data
    }

    @discardableResult
    func delete(_ path: String, timeout: TimeInterval = 30) async throws -> Data {
        let (data, response) = try await load(request(path, method: "DELETE", timeout: timeout))
        try Self.check(data, response)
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
        do {
            return try await Self.decode(SwarmDetail.self, from: raw)
        } catch let error as DecodingError {
            Self.reportDecode(error, path: "/v1/swarms/\(coord)", data: raw, response: URLResponse())
            throw error
        }
    }

    func meta() async throws -> Meta { try await get("/v1/meta") }

    func item(_ session: String, _ id: String) async throws -> Item {
        struct R: Decodable, Sendable { var item: Item }
        return try await get("/v1/sessions/\(session)/items/\(id)", as: R.self).item
    }

    /// `mode`: "chat" or "claude" (a Claude Code conversation).
    func create(text: String, cwd: String?, model: String?, mode: String, attachments: [Attachment]) async throws -> SessionSummary {
        struct R: Decodable, Sendable { var session: SessionSummary }
        var body: [String: Any] = ["text": text]
        if mode == "claude" { body["engine"] = "claude" }
        if let cwd { body["cwd"] = cwd }
        if let model { body["model"] = model }
        if !attachments.isEmpty { body["attachments"] = Self.encode(attachments) }
        let data = try await post("/v1/sessions", body, timeout: 300)
        do {
            return try await Self.decode(R.self, from: data).session
        } catch let error as DecodingError {
            Self.reportDecode(error, path: "POST /v1/sessions", data: data, response: URLResponse())
            throw error
        }
    }

    /// Returns the message as the runner holds it: queued behind the running turn, or handed to the agent.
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

    func answer(_ requestID: String, payload: Data) async throws {
        try await postRaw("/v1/requests/\(requestID)", body: payload)
    }

    func markRead(_ sessionID: String, deviceID: String? = nil) async throws {
        var body: [String: Any] = [:]
        if let deviceID, !deviceID.isEmpty { body["device_id"] = deviceID }
        try await post("/v1/sessions/\(sessionID)/read", body, timeout: 20)
    }

    func updatePresence(deviceID: String, activeSession: String?, active: Bool) async throws {
        var body: [String: Any] = [
            "device_id": deviceID,
            "active": active,
        ]
        body["active_session"] = activeSession ?? NSNull()
        try await post("/v1/presence", body, timeout: 15)
    }

    // MARK: Stateless background HTTP (for lock-screen / background notification actions)

    nonisolated private static func backgroundRequest(
        _ path: String,
        method: String = "GET",
        body: Data? = nil,
        timeout: TimeInterval = 25
    ) throws -> URLRequest {
        try makeRequest(base: configuredBase, token: configuredToken, path, method: method, body: body, timeout: timeout)
    }

    nonisolated private static func postBackground(_ path: String, _ body: [String: Any], timeout: TimeInterval = 25) async throws {
        let payload = try JSONSerialization.data(withJSONObject: body)
        let req = try backgroundRequest(path, method: "POST", body: payload, timeout: timeout)
        let (data, response) = try await backgroundSession.data(for: req)
        try check(data, response)
    }

    nonisolated static func sendBackgroundMessage(_ sessionID: String, text: String) async throws {
        try await postBackground("/v1/sessions/\(sessionID)/messages", ["text": text], timeout: 25)
    }

    nonisolated static func markBackgroundRead(_ sessionID: String, deviceID: String? = nil) async throws {
        var body: [String: Any] = [:]
        if let deviceID, !deviceID.isEmpty { body["device_id"] = deviceID }
        try await postBackground("/v1/sessions/\(sessionID)/read", body, timeout: 15)
    }

    nonisolated static func updateBackgroundPresence(deviceID: String, activeSession: String?, active: Bool) async throws {
        var body: [String: Any] = [
            "device_id": deviceID,
            "active": active,
        ]
        body["active_session"] = activeSession ?? NSNull()
        try await postBackground("/v1/presence", body, timeout: 12)
    }

    /// Submits a free-text notification reply to a pending `ask_question` / elicitation request.
    /// Fetches the current question schema when available to target the exact `other` / `key` field.
    nonisolated static func answerBackgroundQuestion(
        _ requestID: String,
        sessionID: String?,
        text: String,
        answerKey: String? = nil
    ) async throws {
        var body: [String: Any]
        if let answerKey, !answerKey.isEmpty {
            body = ["answers": [answerKey: text]]
        } else if let sessionID, !sessionID.isEmpty,
                  let question = await fetchBackgroundQuestion(sessionID: sessionID),
                  question.id == requestID {
            body = buildQuestionPayload(question: question, text: text)
        } else {
            body = ["answers": ["q1_other": text, "q1": text]]
        }
        try await postBackground("/v1/requests/\(requestID)", body, timeout: 20)
    }

    nonisolated private static func fetchBackgroundQuestion(sessionID: String) async -> Question? {
        guard let req = try? backgroundRequest(
            "/v1/sessions/\(sessionID)?slim=1&limit=1&include_swarm=0",
            method: "GET",
            timeout: 8
        ) else { return nil }
        guard let (data, response) = try? await backgroundSession.data(for: req),
              (try? check(data, response)) != nil,
              let decoded = try? makeDecoder().decode(DetailResponse.self, from: data) else {
            return nil
        }
        return decoded.detail.state.question
    }

    nonisolated private static func buildQuestionPayload(question: Question, text: String) -> [String: Any] {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let qs = question.questions, let first = qs.first {
            if let matched = first.options.first(where: {
                ($0.id?.lowercased() == lower) || ($0.name?.lowercased() == lower)
            }), let value = matched.id ?? matched.name {
                let answerValue: Any = (first.multi == true) ? [value] : value
                return ["answers": [first.key: answerValue]]
            }
            if let other = first.other, !other.isEmpty {
                return ["answers": [other: text]]
            }
            return ["answers": [first.key: text]]
        }
        if !question.options.isEmpty {
            if let matched = question.options.first(where: {
                ($0.id?.lowercased() == lower) || ($0.name?.lowercased() == lower)
            }), let value = matched.id ?? matched.name {
                return ["option": value]
            }
            return ["option": text]
        }
        return ["answers": ["q1_other": text, "q1": text]]
    }

    func turn(_ id: String, step: Int) async throws -> TurnStats {
        try await get("/v1/sessions/\(id)/turn?step=\(step)", timeout: 90)
    }

    func info(_ id: String) async throws -> SessionInfo { try await get("/v1/sessions/\(id)/info", timeout: 200) }

    func usage() async throws -> Usage { try await get("/v1/usage") }

    func config() async throws -> AgyConfig { try await get("/v1/settings") }

    func setConfig(_ key: String, _ value: Any) async throws -> AgyConfig {
        let data = try await post("/v1/settings", [key: value])
        return try await Self.decode(AgyConfig.self, from: data)
    }

    func setPrefs(_ prefs: [String: Any]) async throws {
        try await post("/v1/prefs", prefs, timeout: 15)
    }

    private static func encodeRelPath(_ relPath: String) -> String {
        relPath
            .split(separator: "/", omittingEmptySubsequences: false)
            .map { String($0).addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? String($0) }
            .joined(separator: "/")
    }

    func artifacts(_ sessionID: String) async throws -> [ArtifactSummary] {
        try await get("/v1/sessions/\(sessionID)/artifacts", as: ArtifactListResponse.self).artifacts
    }

    func artifact(_ sessionID: String, relPath: String) async throws -> ArtifactDetailResponse {
        let encoded = Self.encodeRelPath(relPath)
        return try await get("/v1/sessions/\(sessionID)/artifacts/\(encoded)", as: ArtifactDetailResponse.self)
    }

    /// A text file on the work Mac, for a `file://` link in an answer.
    func localFile(_ path: String) async throws -> LocalFile {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=#?")
        let q = path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
        return try await get("/v1/file?path=\(q)", as: LocalFile.self)
    }

    func artifactFeedback(_ sessionID: String, relPath: String, action: String, text: String? = nil) async throws -> ArtifactFeedbackResponse {
        let encoded = Self.encodeRelPath(relPath)
        var body: [String: Any] = ["action": action]
        if let text, !text.isEmpty { body["text"] = text }
        let data = try await post("/v1/sessions/\(sessionID)/artifacts/\(encoded)/feedback", body, timeout: 120)
        return try await Self.decode(ArtifactFeedbackResponse.self, from: data)
    }

    /// The live event stream on its own URLSession and background decoding task.
    /// Sends `v=3`: incremental `swarm_board` appends and `swarm_members_delta` (only the members that
    /// changed) instead of the whole member list on every change (an older runner treats it as `v=2`).
    func events(since: Int, boot: String) -> AsyncThrowingStream<ServerEvent, Error> {
        let req: URLRequest
        do {
            req = try request("/v1/events?v=3&since=\(since)&boot=\(boot)", timeout: 45)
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
                        // the runner pings every 15 s: a longer silence means the link held the bytes back.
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
                            Trace.log("sse", ["type": event.type ?? "", "seq": event.seq ?? -1, "session": event.session ?? "",
                                              "upsert": event.upsert?.count ?? 0, "remove": event.remove?.count ?? 0,
                                              "working": event.state.map { $0.working } ?? NSNull(),
                                              "members": event.members?.map { "\($0.name):\($0.state)" } ?? []])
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
