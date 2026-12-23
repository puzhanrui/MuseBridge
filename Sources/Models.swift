import Foundation

// 与中继 API 契约对应（见仓库外 API-CONTRACT.md）。
// type: text / progress / image / file；未知 type 在界面上显示占位气泡，不崩溃。
// 附件：POST /attachments 上传后拿到 RelayAttachment，
// 发消息时带 attachment_ids，消息里带 attachments 数组。

struct RelayAttachment: Codable, Identifiable, Equatable {
    var id: String              // 服务端附件 id（字符串）；本地乐观附件用 "local-<clientId>"
    var filename: String
    var mime: String
    var size: Int               // 字节
    var sha256: String?         // 只有上传响应带，消息里的 attachments 没有这一项

    var isImage: Bool { mime.lowercased().hasPrefix("image/") }
    var isLocalPlaceholder: Bool { id.hasPrefix("local-") }
    var sizeText: String { RelayAttachment.formatBytes(size) }

    static func formatBytes(_ bytes: Int) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        let kb = Double(bytes) / 1024
        if kb < 1024 { return String(format: "%.0f KB", kb) }
        let mb = kb / 1024
        if mb < 1024 { return String(format: "%.1f MB", mb) }
        return String(format: "%.2f GB", mb / 1024)
    }
}

struct RelayMessage: Codable, Identifiable, Equatable {
    var id: Int                 // 服务端 id；本地乐观消息用负数临时 id
    var clientId: String?
    var role: String            // "user" | "assistant"
    var type: String            // "text" | "progress" | "image" | "file" | 未知类型占位
    var text: String
    var status: String          // delivered/processing/replied/sent；本地另有 sending/failed
    var inReplyTo: Int?
    var createdAt: Double       // Unix 秒
    var updatedAt: Double
    var attachments: [RelayAttachment]

    // 本地乐观附件消息的待发送文件路径（Documents/pending 下），重试时复用。
    // 不进 CodingKeys：不参与编解码，服务端消息和旧缓存解码后为 nil。
    var localAttachmentPath: String?
    // 多附件乐观消息：与 attachments 一一对应的本地待发送文件路径。
    var localAttachmentPaths: [String] = []

    /// 第 index 个附件的本地路径（多附件优先，兼容旧单附件字段）。
    func localPath(at index: Int) -> String? {
        if index < localAttachmentPaths.count { return localAttachmentPaths[index] }
        return index == 0 ? localAttachmentPath : nil
    }

    enum CodingKeys: String, CodingKey {
        case id
        case clientId = "client_id"
        case role
        case type
        case text
        case status
        case inReplyTo = "in_reply_to"
        case createdAt = "created_at"
        case updatedAt = "updated_at"
        case attachments
    }

    init(
        id: Int,
        clientId: String?,
        role: String,
        type: String,
        text: String,
        status: String,
        inReplyTo: Int?,
        createdAt: Double,
        updatedAt: Double,
        attachments: [RelayAttachment] = [],
        localAttachmentPath: String? = nil,
        localAttachmentPaths: [String] = []
    ) {
        self.id = id
        self.clientId = clientId
        self.role = role
        self.type = type
        self.text = text
        self.status = status
        self.inReplyTo = inReplyTo
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.attachments = attachments
        self.localAttachmentPath = localAttachmentPath
        self.localAttachmentPaths = localAttachmentPaths
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(Int.self, forKey: .id)
        clientId = try container.decodeIfPresent(String.self, forKey: .clientId)
        role = try container.decode(String.self, forKey: .role)
        type = try container.decode(String.self, forKey: .type)
        text = try container.decode(String.self, forKey: .text)
        status = try container.decode(String.self, forKey: .status)
        inReplyTo = try container.decodeIfPresent(Int.self, forKey: .inReplyTo)
        createdAt = try container.decode(Double.self, forKey: .createdAt)
        updatedAt = try container.decode(Double.self, forKey: .updatedAt)
        // 旧缓存（v1.0.2 及以前）没有 attachments 字段，必须兼容，不能解码失败丢历史。
        attachments = try container.decodeIfPresent([RelayAttachment].self, forKey: .attachments) ?? []
        localAttachmentPath = nil
        localAttachmentPaths = []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(clientId, forKey: .clientId)
        try container.encode(role, forKey: .role)
        try container.encode(type, forKey: .type)
        try container.encode(text, forKey: .text)
        try container.encode(status, forKey: .status)
        try container.encodeIfPresent(inReplyTo, forKey: .inReplyTo)
        try container.encode(createdAt, forKey: .createdAt)
        try container.encode(updatedAt, forKey: .updatedAt)
        try container.encode(attachments, forKey: .attachments)
        // localAttachmentPath 是本地字段，不编码。
    }

    var isUser: Bool { role == "user" }
    var isProgress: Bool { type == "progress" }
    var isLocalOnly: Bool { id < 0 }
    var hasAttachments: Bool { !attachments.isEmpty }
    var createdDate: Date { Date(timeIntervalSince1970: createdAt) }

    var statusText: String {
        switch status {
        case "sending": return "发送中…"
        case "failed": return "发送失败，点按重试"
        case "delivered": return "已送达"
        case "processing": return "Muse 处理中…"
        case "replied": return "已回复"
        default: return ""
        }
    }
}

struct PairStartResponse: Decodable {
    var pairId: String
    var code: String
    var claimSecret: String
    var expiresAt: Double

    enum CodingKeys: String, CodingKey {
        case pairId = "pair_id"
        case code
        case claimSecret = "claim_secret"
        case expiresAt = "expires_at"
    }
}

struct PairStatusResponse: Decodable {
    var status: String          // pending | approved | expired
    var deviceToken: String?
    var deviceId: Int?    // 中继返回整数 id（v1.0.1 误写 String 导致批准响应解码失败）

    enum CodingKeys: String, CodingKey {
        case status
        case deviceToken = "device_token"
        case deviceId = "device_id"
    }
}

struct MessageResponse: Decodable {
    var message: RelayMessage
}

struct MessageListResponse: Decodable {
    var messages: [RelayMessage]
    var latestId: Int

    enum CodingKeys: String, CodingKey {
        case messages
        case latestId = "latest_id"
    }
}

struct AttachmentUploadResponse: Decodable {
    var attachment: RelayAttachment
}

struct RelayErrorBody: Decodable {
    var error: String?
    var message: String?
}

enum RelayError: LocalizedError {
    case badBaseURL
    case http(status: Int, message: String)
    case network(String)
    case decode(String)

    var isUnauthorized: Bool {
        if case .http(let status, _) = self { return status == 401 }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .badBaseURL:
            return "中继地址不正确，请检查设置里的地址。"
        case .http(let status, let message):
            return message.isEmpty ? "中继返回错误（\(status)）" : message
        case .network(let detail):
            return "连不上中继：\(detail)"
        case .decode:
            return "中继返回的数据看不懂，请稍后再试。"
        }
    }
}
