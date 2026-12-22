import Foundation

// 与中继 API 契约 v1 对应（见仓库外 API-CONTRACT.md）。
// type 预留 image/file/voice：未知 type 在界面上显示占位气泡，不崩溃。

struct RelayMessage: Codable, Identifiable, Equatable {
    var id: Int                 // 服务端 id；本地乐观消息用负数临时 id
    var clientId: String?
    var role: String            // "user" | "assistant"
    var type: String            // "text" | "progress" | 预留 image/file/voice
    var text: String
    var status: String          // delivered/processing/replied/sent；本地另有 sending/failed
    var inReplyTo: Int?
    var createdAt: Double       // Unix 秒
    var updatedAt: Double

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
    }

    var isUser: Bool { role == "user" }
    var isProgress: Bool { type == "progress" }
    var isLocalOnly: Bool { id < 0 }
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
