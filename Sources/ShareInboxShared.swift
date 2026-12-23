import Foundation

// 分享扩展与主 App 共用的收件箱（同一文件编进两个 target）。
// 扩展把分享内容写进 App Group 共享容器的 ShareInbox/：
// inbox.json 是条目数组，图片单独存文件、条目里记文件名。
// 主 App 启动/回前台检查并导入发送，成功后删条目，失败保留可重试。
//
// 注意：巨魔未签名安装下 App Group 容器是否可用未经真机验证。
// containerURL 为 nil 时扩展降级为 URL scheme 传文字/链接，
// 主 App 这边 load() 返回空即可，不崩溃。

struct ShareInboxItem: Codable, Identifiable, Equatable {
    var id: String
    var createdAt: Double
    var text: String?
    var url: String?
    var imageFilename: String?
    var imageMime: String?

    enum CodingKeys: String, CodingKey {
        case id
        case createdAt = "created_at"
        case text
        case url
        case imageFilename = "image_filename"
        case imageMime = "image_mime"
    }

    /// 要发给 Muse 的文字：正文 + 链接（去重、去空行）。
    var combinedText: String {
        var parts: [String] = []
        if let text = text?.trimmingCharacters(in: .whitespacesAndNewlines),
           !text.isEmpty {
            parts.append(text)
        }
        if let url = url?.trimmingCharacters(in: .whitespacesAndNewlines),
           !url.isEmpty, !parts.contains(url) {
            parts.append(url)
        }
        return parts.joined(separator: "\n")
    }
}

enum ShareInboxStore {
    static let appGroupId = "group.com.dong.musebridge"
    static let urlScheme = "musebridge"

    /// 共享容器目录；不可用（未签名/App Group 没生效）时为 nil。
    static var containerURL: URL? {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupId)
    }

    static var isContainerAvailable: Bool { containerURL != nil }

    private static var inboxDirectory: URL? {
        containerURL?.appendingPathComponent("ShareInbox", isDirectory: true)
    }

    private static var inboxFileURL: URL? {
        inboxDirectory?.appendingPathComponent("inbox.json")
    }

    // MARK: - 扩展侧写入

    /// 追加一条分享内容。图片字节单独写文件。成功返回 true；
    /// 容器不可用或写失败返回 false，调用方走 URL scheme 降级。
    @discardableResult
    static func append(
        text: String?,
        url: String?,
        imageData: Data?,
        imageFilename: String?,
        imageMime: String?
    ) -> Bool {
        guard let directory = inboxDirectory, let fileURL = inboxFileURL else {
            return false
        }
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            let itemId = UUID().uuidString
            var storedImageName: String?
            if let imageData = imageData, !imageData.isEmpty {
                let safeName = sanitizedFilename(imageFilename ?? "shared.jpg")
                let storedName = "\(itemId)-\(safeName)"
                try imageData.write(
                    to: directory.appendingPathComponent(storedName),
                    options: .atomic)
                storedImageName = storedName
            }
            let item = ShareInboxItem(
                id: itemId,
                createdAt: Date().timeIntervalSince1970,
                text: text,
                url: url,
                imageFilename: storedImageName,
                imageMime: imageMime)
            var items = load()
            items.append(item)
            let data = try JSONEncoder().encode(items)
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    // MARK: - 主 App 侧读取/清理

    static func load() -> [ShareInboxItem] {
        guard let fileURL = inboxFileURL,
              let data = try? Data(contentsOf: fileURL),
              let items = try? JSONDecoder().decode(
                [ShareInboxItem].self, from: data) else {
            return []
        }
        return items.sorted { $0.createdAt < $1.createdAt }
    }

    static func pendingCount() -> Int { load().count }

    static func imageData(for item: ShareInboxItem) -> Data? {
        guard let directory = inboxDirectory,
              let filename = item.imageFilename else {
            return nil
        }
        // 文件名只取最后一段，防止条目里的路径穿越到收件箱外。
        let safeName = (filename as NSString).lastPathComponent
        return try? Data(contentsOf: directory.appendingPathComponent(safeName))
    }

    /// 发送成功后删掉这些条目和对应图片文件；失败的条目不在集合里、保留重试。
    static func remove(itemIds: Set<String>) {
        guard !itemIds.isEmpty, let fileURL = inboxFileURL else { return }
        let items = load()
        let remaining = items.filter { !itemIds.contains($0.id) }
        if let directory = inboxDirectory {
            for item in items where itemIds.contains(item.id) {
                if let filename = item.imageFilename {
                    let safeName = (filename as NSString).lastPathComponent
                    try? FileManager.default.removeItem(
                        at: directory.appendingPathComponent(safeName))
                }
            }
        }
        if remaining.isEmpty {
            try? FileManager.default.removeItem(at: fileURL)
        } else if let data = try? JSONEncoder().encode(remaining) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    private static func sanitizedFilename(_ raw: String) -> String {
        var name = (raw as NSString).lastPathComponent
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty || name == "." || name == ".." {
            name = "shared.jpg"
        }
        return name
    }
}
