// Sources/MomusCLI/MomusHTTPClient.swift
import Foundation
import MomusManagement
import MomusShared

// MARK: - API Response Envelopes

struct CreateTaskAPIResponse: Codable, Sendable {
    var ok: Bool?
    var task: TaskRecord
    var reviewUrl: String?
}

struct AdvanceRoundAPIResponse: Codable, Sendable {
    var ok: Bool?
    var task: TaskRecord
    var reviewUrl: String?
}

struct CreateArtifactAPIResponse: Codable, Sendable {
    var ok: Bool?
    var artifact: ArtifactRecord
}

struct ListTasksAPIResponse: Codable, Sendable {
    var ok: Bool?
    var tasks: [TaskRecord]
}

struct ListTargetsAPIResponse: Codable, Sendable {
    var ok: Bool?
    var targets: [LiveTargetInfo]
}

struct FeedbackListAPIResponse: Codable, Sendable {
    var ok: Bool?
    var feedback: [FeedbackRecord]
    var latestPayload: FeedbackDeliveryPayload?
}

struct WaitFeedbackEnvelope: Codable, Sendable {
    var ok: Bool?
    var payload: FeedbackDeliveryPayload?
    var error: String?
}

// MARK: - Streaming HTTP & SSE Client

final class MomusHTTPClient: @unchecked Sendable {
    let baseURL: String
    let authToken: String?
    private let session: URLSession
    private let decoder = JSONDecoder()
    private let encoder = JSONEncoder()

    init(baseURL: String, authToken: String? = nil, timeoutSeconds: TimeInterval = 30) {
        var trimmed = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        self.baseURL = trimmed
        self.authToken = authToken

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeoutSeconds
        config.timeoutIntervalForResource = max(timeoutSeconds * 4, 300)
        // Bypass system proxies for localhost/LAN daemon connections so Surge/HTTP proxies never intercept 127.0.0.1.
        config.connectionProxyDictionary = [:]
        config.httpShouldSetCookies = false
        config.urlCache = nil
        self.session = URLSession(configuration: config)
    }

    deinit {
        session.invalidateAndCancel()
    }

    // MARK: - Endpoints

    func health(timeoutSeconds: TimeInterval = 5) async throws -> HealthResponse {
        let req = try makeRequest(path: "/api/health", method: "GET", timeout: timeoutSeconds)
        return try await sendJSON(req, as: HealthResponse.self)
    }

    func listTargets() async throws -> [LiveTargetInfo] {
        let req = try makeRequest(path: "/api/targets", method: "GET", timeout: 20)
        let resp = try await sendJSON(req, as: ListTargetsAPIResponse.self)
        return resp.targets
    }

    func createTask(_ payload: CreateTaskRequest) async throws -> CreateTaskAPIResponse {
        var req = try makeRequest(path: "/api/tasks", method: "POST")
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try encoder.encode(payload)
        return try await sendJSON(req, as: CreateTaskAPIResponse.self)
    }

    func advanceRound(taskId: String, payload: NewRoundRequest) async throws -> AdvanceRoundAPIResponse {
        let encodedId = encodePathSegment(taskId)
        var req = try makeRequest(path: "/api/tasks/\(encodedId)/rounds", method: "POST")
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try encoder.encode(payload)
        return try await sendJSON(req, as: AdvanceRoundAPIResponse.self)
    }

    func createArtifact(taskId: String, payload: CreateArtifactRequest) async throws -> ArtifactRecord {
        let encodedId = encodePathSegment(taskId)
        var req = try makeRequest(path: "/api/tasks/\(encodedId)/artifacts", method: "POST")
        req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.httpBody = try encoder.encode(payload)
        let resp = try await sendJSON(req, as: CreateArtifactAPIResponse.self)
        return resp.artifact
    }

    /// Streams a local file directly from disk to `POST /api/tasks/:taskId/upload` with zero whole-file RAM buffering.
    func uploadFile(
        taskId: String,
        fileURL: URL,
        title: String? = nil,
        kind: ArtifactKind? = nil,
        round: Int? = nil
    ) async throws -> ArtifactRecord {
        let filename = fileURL.lastPathComponent
        let mime = MomusConstants.mimeType(forPath: fileURL.path)
        let inferredKind = kind ?? MomusConstants.inferArtifactKind(forPath: fileURL.path, mimeType: mime)

        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "source", value: ArtifactSource.agent.rawValue),
            URLQueryItem(name: "filename", value: filename),
            URLQueryItem(name: "kind", value: inferredKind.rawValue),
        ]
        if let title, !title.isEmpty {
            queryItems.append(URLQueryItem(name: "title", value: title))
        }
        if let round {
            queryItems.append(URLQueryItem(name: "round", value: String(round)))
        }

        let encodedId = encodePathSegment(taskId)
        var req = try makeRequest(
            path: "/api/tasks/\(encodedId)/upload",
            queryItems: queryItems,
            method: "POST",
            timeout: 3600
        )
        req.setValue(mime, forHTTPHeaderField: "Content-Type")
        if let encodedHeaderName = filename.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            req.setValue(encodedHeaderName, forHTTPHeaderField: "X-Momus-Filename")
        }
        if let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value {
            req.setValue(String(size), forHTTPHeaderField: "Content-Length")
        }

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.upload(for: req, fromFile: fileURL)
        } catch {
            throw translateTransportError(error)
        }
        return try decodeResponse(data: data, response: response, as: CreateArtifactAPIResponse.self).artifact
    }

    func listTasks(
        status: TaskStatus? = nil,
        project: String? = nil,
        agent: String? = nil,
        query: String? = nil
    ) async throws -> [TaskRecord] {
        var queryItems: [URLQueryItem] = []
        if let status { queryItems.append(URLQueryItem(name: "status", value: status.rawValue)) }
        if let project { queryItems.append(URLQueryItem(name: "project", value: project)) }
        if let agent { queryItems.append(URLQueryItem(name: "agent", value: agent)) }
        if let query { queryItems.append(URLQueryItem(name: "q", value: query)) }
        let req = try makeRequest(path: "/api/tasks", queryItems: queryItems, method: "GET")
        let resp = try await sendJSON(req, as: ListTasksAPIResponse.self)
        return resp.tasks
    }

    func getTaskDetail(taskId: String, acknowledgeFeedback: Bool = false) async throws -> TaskDetailResponse {
        let encodedId = encodePathSegment(taskId)
        let query: [URLQueryItem] = acknowledgeFeedback ? [URLQueryItem(name: "ack", value: "1")] : []
        let req = try makeRequest(path: "/api/tasks/\(encodedId)", queryItems: query, method: "GET")
        return try await sendJSON(req, as: TaskDetailResponse.self)
    }

    func getFeedback(taskId: String) async throws -> FeedbackListAPIResponse {
        let encodedId = encodePathSegment(taskId)
        let req = try makeRequest(
            path: "/api/tasks/\(encodedId)/feedback",
            queryItems: [URLQueryItem(name: "ack", value: "1")],
            method: "GET"
        )
        return try await sendJSON(req, as: FeedbackListAPIResponse.self)
    }

    /// Connects to `GET /api/tasks/:taskId/wait` SSE stream and blocks cleanly until feedback arrives or timeout expires.
    func waitForFeedback(
        taskId: String,
        afterRound: Int? = nil,
        timeoutSeconds: Int? = nil
    ) async throws -> FeedbackDeliveryPayload {
        var queryItems: [URLQueryItem] = []
        if let afterRound {
            queryItems.append(URLQueryItem(name: "afterRound", value: String(afterRound)))
        }
        if let timeoutSeconds {
            queryItems.append(URLQueryItem(name: "timeout", value: String(timeoutSeconds)))
        }

        let effectiveTimeout = TimeInterval(timeoutSeconds.map { $0 + 30 } ?? 86_400)
        let encodedId = encodePathSegment(taskId)
        var req = try makeRequest(
            path: "/api/tasks/\(encodedId)/wait",
            queryItems: queryItems,
            method: "GET",
            timeout: effectiveTimeout
        )
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")

        // Use a dedicated session with extended resource timeout for long wait streams.
        let waitConfig = URLSessionConfiguration.ephemeral
        waitConfig.timeoutIntervalForRequest = effectiveTimeout
        waitConfig.timeoutIntervalForResource = effectiveTimeout
        waitConfig.connectionProxyDictionary = [:]
        waitConfig.httpShouldSetCookies = false
        waitConfig.urlCache = nil
        let waitSession = URLSession(configuration: waitConfig)
        defer { waitSession.invalidateAndCancel() }

        let (bytes, response): (URLSession.AsyncBytes, URLResponse)
        do {
            (bytes, response) = try await waitSession.bytes(for: req)
        } catch {
            throw translateTransportError(error)
        }

        guard let http = response as? HTTPURLResponse else {
            throw CLIError(code: "ERR_HTTP", message: "收到无效的 HTTP 响应。")
        }

        let contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()

        // Non-2xx or direct JSON response: collect full body and decode.
        if !(200...299).contains(http.statusCode) || contentType.contains("application/json") {
            var body = Data()
            for try await byte in bytes {
                body.append(byte)
            }
            if !(200...299).contains(http.statusCode) {
                throw decodeHTTPError(statusCode: http.statusCode, data: body)
            }
            if let direct = try? decoder.decode(FeedbackDeliveryPayload.self, from: body) {
                return direct
            }
            if let wrapped = try? decoder.decode(WaitFeedbackEnvelope.self, from: body),
               let payload = wrapped.payload {
                return payload
            }
            throw CLIError(code: "ERR_DECODE", message: "无法解析服务端返回的验收反馈 JSON。")
        }

        // Parse Server-Sent Events manually without dropping empty lines (blank line = event dispatch boundary).
        var lineBuffer = Data()
        var currentEvent = ""
        var dataLines: [String] = []

        func processEventIfReady() throws -> FeedbackDeliveryPayload? {
            defer {
                currentEvent = ""
                dataLines.removeAll(keepingCapacity: true)
            }
            guard !dataLines.isEmpty else { return nil }
            let joined = dataLines.joined(separator: "\n")
            let dataBytes = Data(joined.utf8)

            switch currentEvent {
            case "timeout":
                throw CLIError(
                    code: "ERR_WAIT_TIMEOUT",
                    message: "等待任务 \(taskId) 的验收反馈已超时。",
                    exitCode: .runtimeError
                )
            case "error":
                if let err = try? decoder.decode(ErrorResponse.self, from: dataBytes) {
                    throw CLIError(code: err.code, message: err.error)
                }
                throw CLIError(code: "ERR_WAIT", message: joined.isEmpty ? "等待验收反馈时服务端返回错误。" : joined)
            case "connected", "ping", "keepalive":
                return nil
            default:
                // Handles "feedback" or default unnamed event
                if let payload = try? decoder.decode(FeedbackDeliveryPayload.self, from: dataBytes) {
                    return payload
                }
                if let wrapped = try? decoder.decode(WaitFeedbackEnvelope.self, from: dataBytes),
                   let payload = wrapped.payload {
                    return payload
                }
                if currentEvent == "feedback" {
                    throw CLIError(code: "ERR_DECODE", message: "收到 feedback 事件，但无法解析 JSON 载荷。")
                }
                return nil
            }
        }

        do {
            for try await byte in bytes {
                if byte == 0x0A { // '\n'
                    if lineBuffer.last == 0x0D { // strip '\r'
                        lineBuffer.removeLast()
                    }
                    let line = String(decoding: lineBuffer, as: UTF8.self)
                    lineBuffer.removeAll(keepingCapacity: true)

                    if line.isEmpty {
                        if let payload = try processEventIfReady() {
                            return payload
                        }
                    } else if line.hasPrefix(":") {
                        // SSE keepalive comment
                        continue
                    } else if line.hasPrefix("event:") {
                        currentEvent = line.dropFirst("event:".count).trimmingCharacters(in: .whitespaces)
                    } else if line.hasPrefix("data:") {
                        var value = String(line.dropFirst("data:".count))
                        if value.hasPrefix(" ") {
                            value.removeFirst()
                        }
                        dataLines.append(value)
                    }
                } else {
                    lineBuffer.append(byte)
                }
            }
            // Flush trailing event if connection closed cleanly after data without final blank line
            if !lineBuffer.isEmpty {
                let line = String(decoding: lineBuffer, as: UTF8.self)
                if line.hasPrefix("data:") {
                    var value = String(line.dropFirst("data:".count))
                    if value.hasPrefix(" ") { value.removeFirst() }
                    dataLines.append(value)
                }
            }
            if let payload = try processEventIfReady() {
                return payload
            }
        } catch let error as CLIError {
            throw error
        } catch {
            throw translateTransportError(error)
        }

        throw CLIError(
            code: "ERR_WAIT_CLOSED",
            message: "与 Momus 服务的等待连接已结束，未收到验收反馈（可能已超时或服务重启）。"
        )
    }

    // MARK: - Helpers

    private func makeRequest(
        path: String,
        queryItems: [URLQueryItem] = [],
        method: String,
        timeout: TimeInterval = 30
    ) throws -> URLRequest {
        guard var components = URLComponents(string: baseURL + path) else {
            throw CLIError.usage("无法构造请求地址：\(baseURL)\(path)")
        }
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url else {
            throw CLIError.usage("无效的请求 URL：\(baseURL)\(path)")
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("cli", forHTTPHeaderField: "X-Momus-Client")
        if let authToken, !authToken.isEmpty {
            request.setValue("Bearer \(authToken)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func sendJSON<T: Decodable>(_ request: URLRequest, as type: T.Type) async throws -> T {
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw translateTransportError(error)
        }
        return try decodeResponse(data: data, response: response, as: type)
    }

    private func decodeResponse<T: Decodable>(data: Data, response: URLResponse, as type: T.Type) throws -> T {
        guard let http = response as? HTTPURLResponse else {
            throw CLIError(code: "ERR_HTTP", message: "收到无效的 HTTP 响应。")
        }
        guard (200...299).contains(http.statusCode) else {
            throw decodeHTTPError(statusCode: http.statusCode, data: data)
        }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            let preview = String(decoding: data.prefix(240), as: UTF8.self)
            throw CLIError(
                code: "ERR_DECODE",
                message: "解析服务端返回数据失败（HTTP \(http.statusCode)）：\(error.localizedDescription)（片段：\(preview)）"
            )
        }
    }

    private func decodeHTTPError(statusCode: Int, data: Data) -> CLIError {
        if let apiError = try? decoder.decode(ErrorResponse.self, from: data) {
            return CLIError(
                code: apiError.code,
                message: "\(apiError.error)（HTTP \(statusCode)）"
            )
        }
        let bodyText = String(decoding: data.prefix(300), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = bodyText.isEmpty ? "" : "：\(bodyText)"
        return CLIError(code: "ERR_HTTP_\(statusCode)", message: "服务端返回错误 HTTP \(statusCode)\(suffix)")
    }

    private func translateTransportError(_ error: Error) -> CLIError {
        if let cliError = error as? CLIError {
            return cliError
        }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain {
            switch nsError.code {
            case NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorNetworkConnectionLost:
                return CLIError(
                    code: "ERR_DAEMON_OFFLINE",
                    message: "无法连接到 Momus 服务（\(baseURL)）。请运行 `momus service start`、`momus serve` 或 `momus doctor` 检查服务状态。"
                )
            case NSURLErrorTimedOut:
                return CLIError(
                    code: "ERR_TIMEOUT",
                    message: "请求 Momus 服务（\(baseURL)）超时。"
                )
            default:
                break
            }
        }
        return CLIError(
            code: "ERR_NETWORK",
            message: "与 Momus 服务（\(baseURL)）通信失败：\(error.localizedDescription)"
        )
    }

    private func encodePathSegment(_ raw: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove("/")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
    }
}
