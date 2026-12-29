import Foundation

// 中继 HTTP 客户端。所有端点与参数严格按 API 契约。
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

    /// type: "text" | "image" | "file"；image/file 时 text 可为空字符串，
    /// attachmentIds 至少带 1 个（先 uploadAttachment 拿到 id）。
    func sendMessage(
        token: String,
        clientId: String,
        text: String,
        type: String = "text",
        attachmentIds: [String] = [],
        topicId: Int = 1
    ) async throws -> RelayMessage {
        let body: [String: Any] = [
            "client_id": clientId,
            "text": text,
            "type": type,
            "attachment_ids": attachmentIds,
            "topic_id": topicId
        ]
        let response: MessageResponse = try await request(
            path: "/messages", method: "POST", token: token, jsonBody: body)
        return response.message
    }

    func fetchMessages(
        token: String, topicId: Int = 1, afterId: Int, limit: Int = 200
    ) async throws -> MessageListResponse {
        let query = [
            URLQueryItem(name: "topic_id", value: String(topicId)),
            URLQueryItem(name: "after_id", value: String(afterId)),
            URLQueryItem(name: "limit", value: String(limit))
        ]
        return try await request(path: "/messages", method: "GET", token: token, query: query)
    }

    /// topicId 为 nil 时轮询全部话题（后台提醒靠它，别的的话题来消息也弹通知）。
    func poll(
        token: String, topicId: Int? = nil, afterId: Int, timeout: Int = 25
    ) async throws -> MessageListResponse {
        var query = [
            URLQueryItem(name: "after_id", value: String(afterId)),
            URLQueryItem(name: "timeout", value: String(timeout))
        ]
        if let topicId = topicId {
            query.append(URLQueryItem(name: "topic_id", value: String(topicId)))
        }
        // 请求超时要比长轮询等待时间长，留 10 秒余量。
        return try await request(
            path: "/poll", method: "GET", token: token, query: query,
            timeoutInterval: TimeInterval(timeout + 10))
    }

    /// 远程日志：只发事件名和简短说明（不含消息正文/令牌），失败静默。
    func sendLog(token: String, level: String, event: String, message: String) async throws {
        let body: [String: Any] = ["level": level, "event": event, "message": message]
        let _: HeartbeatResponse = try await request(
            path: "/logs", method: "POST", token: token, jsonBody: body,
            timeoutInterval: 10)
    }

    func heartbeat(token: String) async throws {
        let _: HeartbeatResponse = try await request(
            path: "/heartbeat", method: "POST", token: token, jsonBody: [String: Any]())
    }

    // MARK: - 话题 / 搜索 / 设备状态（v1.0.14）

    func fetchTopics(token: String) async throws -> [RelayTopic] {
        let response: TopicListResponse = try await request(
            path: "/topics", method: "GET", token: token)
        return response.topics
    }

    func createTopic(token: String, name: String) async throws -> RelayTopic {
        let response: TopicResponse = try await request(
            path: "/topics", method: "POST", token: token,
            jsonBody: ["name": name])
        return response.topic
    }

    func renameTopic(token: String, topicId: Int, name: String) async throws -> RelayTopic {
        let response: TopicResponse = try await request(
            path: "/topics/\(topicId)", method: "PATCH", token: token,
            jsonBody: ["name": name])
        return response.topic
    }

    /// 主对话（id=1）不可删，中继会回 400。
    func deleteTopic(token: String, topicId: Int) async throws {
        let _: OkResponse = try await request(
            path: "/topics/\(topicId)", method: "DELETE", token: token)
    }

    /// 任务看板全量（进行中/等确认在前，已完成按最近更新）。
    func fetchTasks(token: String) async throws -> [RelayTask] {
        let response: TaskListResponse = try await request(
            path: "/tasks", method: "GET", token: token,
            timeoutInterval: 10)
        return response.tasks
    }

    /// 清理已完成任务卡（只删 done，进行中/等确认保留）。
    /// 调用前必须已在界面二次确认。
    func cleanupDoneTasks(token: String) async throws -> TaskCleanupResponse {
        try await request(
            path: "/tasks/cleanup-done", method: "POST", token: token,
            jsonBody: ["confirm": true], timeoutInterval: 15)
    }

    /// 左滑删除单张任务卡（任何状态可删，只删指定一张）。
    func deleteTask(token: String, taskId: Int) async throws {
        let _: OkResponse = try await request(
            path: "/tasks/\(taskId)", method: "DELETE", token: token,
            timeoutInterval: 15)
    }

    /// 用量快照（Muse 同步到中继的真实数字）；还没同步过时为 nil。
    func fetchUsage(token: String) async throws -> UsageInfo? {
        let response: UsageResponse = try await request(
            path: "/usage", method: "GET", token: token,
            timeoutInterval: 10)
        return response.usage
    }

    /// 全文搜索（所有话题，倒序）。关键词只发给中继，不记远程日志。
    func search(token: String, query: String) async throws -> [RelayMessage] {
        let items = [URLQueryItem(name: "q", value: query)]
        let response: SearchResponse = try await request(
            path: "/search", method: "GET", token: token, query: items)
        return response.messages
    }

    /// 状态页用：超时设短（5 秒），不卡界面。
    func deviceStatus(token: String) async throws -> DeviceStatus {
        try await request(
            path: "/device/status", method: "GET", token: token,
            timeoutInterval: 5)
    }

    /// 状态页附件占用（超时 5 秒）。
    func deviceStorage(token: String) async throws -> DeviceStorage {
        try await request(
            path: "/device/storage", method: "GET", token: token,
            timeoutInterval: 5)
    }

    /// 清理 VPS 上 days 天前的附件文件（消息保留）。删除可能稍慢，超时放宽。
    func cleanupStorage(token: String, days: Int = 30) async throws -> StorageCleanupResult {
        try await request(
            path: "/device/storage/cleanup", method: "POST", token: token,
            jsonBody: ["days": days], timeoutInterval: 30)
    }

    /// 主动清理 VPS 上全部附件文件（含刚发的，消息保留）。
    /// 调用前必须已在界面二次确认。
    func cleanupAllStorage(token: String) async throws -> StorageCleanupResult {
        try await request(
            path: "/device/storage/cleanup", method: "POST", token: token,
            jsonBody: ["all": true], timeoutInterval: 30)
    }

    // MARK: - 附件（Bearer device_token，上限 20MB）

    /// POST /attachments：raw body 是文件字节，X-Filename 为 percent-encoded UTF-8 文件名，
    /// Content-Type 为 mime。返回 {attachment:{id,filename,mime,size,sha256}}。
    func uploadAttachment(
        token: String,
        data: Data,
        filename: String,
        mime: String
    ) async throws -> RelayAttachment {
        var urlRequest = try makeRequest(
            path: "/attachments", method: "POST", token: token, timeoutInterval: 120)
        urlRequest.setValue(mime, forHTTPHeaderField: "Content-Type")
        urlRequest.setValue(
            RelayClient.percentEncodedFilename(filename),
            forHTTPHeaderField: "X-Filename")
        urlRequest.httpBody = data

        let responseData = try await perform(urlRequest)
        do {
            return try JSONDecoder().decode(AttachmentUploadResponse.self, from: responseData).attachment
        } catch {
            throw RelayError.decode(String(describing: error))
        }
    }

    /// GET /attachments/{id}：返回文件字节。
    func downloadAttachment(token: String, id: String) async throws -> Data {
        // 附件 id 进 URL 路径前做百分号编码，防止 id 里出现特殊字符时拼错地址。
        let encodedId = id.addingPercentEncoding(
            withAllowedCharacters: RelayClient.pathSegmentAllowed) ?? id
        let urlRequest = try makeRequest(
            path: "/attachments/\(encodedId)", method: "GET", token: token,
            timeoutInterval: 120)
        return try await perform(urlRequest)
    }

    /// X-Filename 只允许 ASCII：除字母数字与 -._~ 外全部百分号编码（中文文件名也安全）。
    static func percentEncodedFilename(_ filename: String) -> String {
        filename.addingPercentEncoding(withAllowedCharacters: pathSegmentAllowed) ?? "file"
    }

    private static let pathSegmentAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics
        set.insert(charactersIn: "-._~")
        return set
    }()

    // MARK: - 基础请求

    private struct HeartbeatResponse: Decodable {
        var ok: Bool?
        var ts: Double?
    }

    private func makeRequest(
        path: String,
        method: String,
        token: String?,
        query: [URLQueryItem] = [],
        timeoutInterval: TimeInterval = 20
    ) throws -> URLRequest {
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
        // 看板/话题/用量要最新数据，禁止走 URL 缓存（v1.0.27 修刷新像没用）。
        urlRequest.cachePolicy = .reloadIgnoringLocalCacheData
        urlRequest.httpMethod = method
        urlRequest.timeoutInterval = timeoutInterval
        urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
        if let token = token {
            urlRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return urlRequest
    }

    /// 发请求并校验 HTTP 状态，返回响应体字节。非 2xx 抛 RelayError.http。
    private func perform(_ urlRequest: URLRequest) async throws -> Data {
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
        return data
    }

    private func request<T: Decodable>(
        path: String,
        method: String,
        token: String?,
        query: [URLQueryItem] = [],
        jsonBody: [String: Any]? = nil,
        timeoutInterval: TimeInterval = 20
    ) async throws -> T {
        var urlRequest = try makeRequest(
            path: path, method: method, token: token,
            query: query, timeoutInterval: timeoutInterval)
        if let jsonBody = jsonBody {
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            urlRequest.httpBody = try JSONSerialization.data(withJSONObject: jsonBody)
        }

        let data = try await perform(urlRequest)
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw RelayError.decode(String(describing: error))
        }
    }
}
