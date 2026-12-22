import Foundation

// 中继 HTTP 客户端。所有端点与参数严格按 API 契约 v1。
struct RelayClient {
    let baseURLString: String

    static let defaultBaseURL = "https://logs.susu888.us.ci/relay"

    static func normalizedBaseURL(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while value.hasSuffix("/") { value.removeLast() }
        return value
    }

    static func isValidBaseURL(_ raw: String) -> Bool {
        let value = normalizedBaseURL(raw)
        guard let url = URL(string: value),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              url.host != nil else {
            return false
        }
        return true
    }

    // MARK: - 配对（免鉴权）

    func pairStart(deviceName: String) async throws -> PairStartResponse {
        let body: [String: Any] = ["device_name": deviceName]
        return try await request(path: "/pair/start", method: "POST", token: nil, jsonBody: body)
    }

    func pairStatus(pairId: String, claimSecret: String) async throws -> PairStatusResponse {
        let query = [
            URLQueryItem(name: "pair_id", value: pairId),
            URLQueryItem(name: "claim_secret", value: claimSecret)
        ]
        return try await request(path: "/pair/status", method: "GET", token: nil, query: query)
    }

    // MARK: - 设备端点（Bearer device_token）

    func sendMessage(token: String, clientId: String, text: String) async throws -> RelayMessage {
        let body: [String: Any] = ["client_id": clientId, "text": text, "type": "text"]
        let response: MessageResponse = try await request(
            path: "/messages", method: "POST", token: token, jsonBody: body)
        return response.message
    }

    func fetchMessages(token: String, afterId: Int, limit: Int = 200) async throws -> MessageListResponse {
        let query = [
            URLQueryItem(name: "after_id", value: String(afterId)),
            URLQueryItem(name: "limit", value: String(limit))
        ]
        return try await request(path: "/messages", method: "GET", token: token, query: query)
    }

    func poll(token: String, afterId: Int, timeout: Int = 25) async throws -> MessageListResponse {
        let query = [
            URLQueryItem(name: "after_id", value: String(afterId)),
            URLQueryItem(name: "timeout", value: String(timeout))
        ]
        // 请求超时要比长轮询等待时间长，留 10 秒余量。
        return try await request(
            path: "/poll", method: "GET", token: token, query: query,
            timeoutInterval: TimeInterval(timeout + 10))
    }

    func heartbeat(token: String) async throws {
        let _: HeartbeatResponse = try await request(
            path: "/heartbeat", method: "POST", token: token, jsonBody: [String: Any]())
    }

    // MARK: - 基础请求

    private struct HeartbeatResponse: Decodable {
        var ok: Bool?
        var ts: Double?
    }

    private func request<T: Decodable>(
        path: String,
        method: String,
        token: String?,
        query: [URLQueryItem] = [],
        jsonBody: [String: Any]? = nil,
        timeoutInterval: TimeInterval = 20
    ) async throws -> T {
        let base = RelayClient.normalizedBaseURL(baseURLString)
        guard RelayClient.isValidBaseURL(base),
              var components = URLComponents(string: base + path) else {
            throw RelayError.badBaseURL
        }
        if !query.isEmpty {
            components.queryItems = query
        }
        guard let url = components.url else {
            throw RelayError.badBaseURL
        }

        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = method
        urlRequest.timeoutInterval = timeoutInterval
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token = token {
            urlRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let jsonBody = jsonBody {
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            urlRequest.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: urlRequest)
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw RelayError.network(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw RelayError.network("没有收到 HTTP 响应")
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = try? JSONDecoder().decode(RelayErrorBody.self, from: data)
            throw RelayError.http(status: http.statusCode, message: body?.message ?? "")
        }
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw RelayError.decode(String(describing: error))
        }
    }
}
