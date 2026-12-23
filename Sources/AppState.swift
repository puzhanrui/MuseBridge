import Foundation
import SwiftUI
import UIKit

enum ConnectionState {
    case disconnected
    case connecting
    case connected

    var label: String {
        switch self {
        case .disconnected: return "已断开"
        case .connecting: return "连接中"
        case .connected: return "中继已连接"
        }
    }

    var dotColor: Color {
        switch self {
        case .disconnected: return .gray
        case .connecting: return .orange
        case .connected: return .green
        }
    }
}

@MainActor
final class AppState: ObservableObject {
    @Published private(set) var isPaired: Bool
    @Published private(set) var messages: [RelayMessage] = []
    @Published private(set) var connectionState: ConnectionState = .disconnected
    @Published private(set) var relayBaseURL: String
    @Published var notice: String?
    /// 后台提醒开关（静音保活 + 本地通知），默认关，持久化，冷启动恢复。
    @Published private(set) var backgroundReminderEnabled: Bool

    private var deviceToken: String?
    private var pollTask: Task<Void, Never>?
    private var pollGeneration = 0
    private var nextTempId = -1
    private var didBootstrap = false

    /// 已下载图片的内存缓存（附件 id → 数据），避免气泡重建时反复读盘/下载。
    private var imageDataCache: [String: Data] = [:]

    private static let relayURLKey = "relayBaseURL"
    private static let backgroundReminderKey = "backgroundReminderEnabled"
    private static let cacheKey = "cachedMessagesV1"
    private static let maxCachedMessages = 200
    static let maxAttachmentBytes = 20 * 1024 * 1024   // 中继上限 20MB

    init() {
        let savedURL = UserDefaults.standard.string(forKey: AppState.relayURLKey)
        relayBaseURL = savedURL ?? RelayClient.defaultBaseURL
        backgroundReminderEnabled = UserDefaults.standard.bool(
            forKey: AppState.backgroundReminderKey)
        deviceToken = KeychainStore.loadToken()
        isPaired = deviceToken != nil
        messages = AppState.loadCache()
    }

    private var client: RelayClient { RelayClient(baseURLString: relayBaseURL) }

    /// 远程日志（发到中继，Muse 可查）：只记事件和状态，不记消息正文/令牌。
    /// 未配对或发送失败都静默，绝不影响聊天。
    func log(_ event: String, _ message: String = "", level: String = "info") {
        guard let token = deviceToken else { return }
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        let bounds = UIScreen.main.bounds
        let insets = (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.windows.first?.safeAreaInsets ?? .zero
        let detail = "v\(version)+\(build) iOS \(UIDevice.current.systemVersion) "
            + "屏\(Int(bounds.width))x\(Int(bounds.height))pt "
            + "安全区上\(Int(insets.top))下\(Int(insets.bottom)) \(message)"
        Task { try? await client.sendLog(
            token: token, level: level, event: event, message: detail) }
    }

    // MARK: - 生命周期

    func bootstrap() async {
        guard !didBootstrap else { return }
        didBootstrap = true
        BackgroundReminder.shared.onEvent = { [weak self] event in
            self?.log(event)
        }
        guard isPaired else { return }
        log("app_launch", "后台提醒=\(backgroundReminderEnabled ? "开" : "关")")
        if backgroundReminderEnabled {
            BackgroundReminder.shared.startKeepAlive()
        }
        await startChatSession()
    }

    func handleForeground() {
        guard isPaired else { return }
        Task { await startChatSession() }
    }

    func handleBackground() {
        if backgroundReminderEnabled, isPaired {
            // 后台提醒开着：保活 + 长轮询继续跑，新消息弹本地通知。
            BackgroundReminder.shared.startKeepAlive()
            log("background_keepalive")
            return
        }
        pollGeneration += 1
        pollTask?.cancel()
        pollTask = nil
        if isPaired { connectionState = .disconnected }
    }

    /// 设置页开关：开启先要通知权限，拒了就保持关并说明；
    /// 开启立即启动保活，关闭立即停保活（前台长轮询照常）。
    func setBackgroundReminder(_ enabled: Bool) {
        guard enabled != backgroundReminderEnabled else { return }
        if enabled {
            BackgroundReminder.shared.requestNotificationAuthorization { [weak self] granted in
                guard let self = self else { return }
                guard granted else {
                    self.notice = "通知权限没开，后台提醒开不了。去「设置 → Muse → 通知」允许后再开。"
                    self.log("background_reminder_denied", level: "error")
                    return
                }
                self.backgroundReminderEnabled = true
                UserDefaults.standard.set(true, forKey: AppState.backgroundReminderKey)
                BackgroundReminder.shared.startKeepAlive()
                self.log("background_reminder_on")
            }
        } else {
            backgroundReminderEnabled = false
            UserDefaults.standard.set(false, forKey: AppState.backgroundReminderKey)
            BackgroundReminder.shared.stopKeepAlive()
            log("background_reminder_off")
            // 若此刻在后台且轮询还挂着，下次回前台会照常重连；前台不受影响。
        }
    }

    /// 语音录音结束会关音频会话；保活还开着就恢复静音循环。
    func resumeKeepAliveAfterVoice() {
        BackgroundReminder.shared.resumeKeepAliveIfNeeded(
            enabled: backgroundReminderEnabled && isPaired)
    }

    /// 打开 App / 回前台 / 配对成功后：心跳 + 拉历史 + 开始长轮询。
    private func startChatSession() async {
        guard let token = deviceToken else { return }
        if pollTask != nil {
            // 后台保活期间轮询一直在跑，回前台只补心跳，不重复拉历史。
            Task { try? await client.heartbeat(token: token) }
            connectionState = .connected
            return
        }
        connectionState = .connecting
        Task { try? await client.heartbeat(token: token) }
        await loadHistory()
        startPolling()
    }

    // MARK: - 配对

    func completePairing(deviceToken token: String) {
        KeychainStore.saveToken(token)
        deviceToken = token
        isPaired = true
        notice = nil
        if backgroundReminderEnabled {
            BackgroundReminder.shared.startKeepAlive()
        }
        Task { await startChatSession() }
    }

    func unbind() {
        BackgroundReminder.shared.stopKeepAlive()
        pollGeneration += 1
        pollTask?.cancel()
        pollTask = nil
        KeychainStore.deleteToken()
        deviceToken = nil
        isPaired = false
        messages = []
        connectionState = .disconnected
        UserDefaults.standard.removeObject(forKey: AppState.cacheKey)
        // 附件缓存和待发送文件一并清掉，不留上一配对的文件。
        imageDataCache.removeAll()
        try? FileManager.default.removeItem(at: AppState.attachmentsDirectory)
        try? FileManager.default.removeItem(at: AppState.pendingDirectory)
    }

    private func handleUnauthorized() {
        unbind()
        notice = "配对已失效（可能被撤销），请重新配对。"
    }

    func updateRelayBaseURL(_ raw: String) {
        let normalized = RelayClient.normalizedBaseURL(raw)
        relayBaseURL = normalized
        UserDefaults.standard.set(normalized, forKey: AppState.relayURLKey)
        if isPaired {
            pollGeneration += 1
            pollTask?.cancel()
            pollTask = nil
            Task { await startChatSession() }
        }
    }

    // MARK: - 历史与长轮询

    private var latestServerId: Int {
        messages.map { $0.id }.filter { $0 > 0 }.max() ?? 0
    }

    private func loadHistory() async {
        guard let token = deviceToken else { return }
        do {
            // 从头分页拉到最新，只保留最近一段，避免历史很长时一次拉不全。
            var afterId = 0
            var collected: [RelayMessage] = []
            for _ in 0..<20 {
                let page = try await client.fetchMessages(token: token, afterId: afterId, limit: 200)
                collected.append(contentsOf: page.messages)
                guard let last = page.messages.last, last.id < page.latestId else { break }
                afterId = last.id
            }
            merge(collected)
            connectionState = .connected
        } catch let error as RelayError where error.isUnauthorized {
            handleUnauthorized()
        } catch is CancellationError {
            // 忽略
        } catch {
            log("history_fail", "\(error)", level: "error")
            connectionState = .disconnected
        }
    }

    private func startPolling() {
        guard pollTask == nil, deviceToken != nil else { return }
        pollGeneration += 1
        let generation = pollGeneration
        pollTask = Task { [weak self] in
            await self?.pollLoop(generation: generation)
        }
    }

    private func pollLoop(generation: Int) async {
        var backoffSeconds: UInt64 = 2
        while !Task.isCancelled {
            guard let token = deviceToken else { break }
            do {
                let result = try await client.poll(token: token, afterId: latestServerId, timeout: 25)
                if Task.isCancelled { break }
                if !result.messages.isEmpty {
                    merge(result.messages, notifyNewAssistant: true)
                }
                connectionState = .connected
                backoffSeconds = 2
                await syncRecentStatuses()
            } catch let error as RelayError where error.isUnauthorized {
                handleUnauthorized()
                break
            } catch is CancellationError {
                break
            } catch {
                if Task.isCancelled { break }
                connectionState = .disconnected
                try? await Task.sleep(nanoseconds: backoffSeconds * 1_000_000_000)
                backoffSeconds = min(backoffSeconds * 2, 30)
                if !Task.isCancelled { connectionState = .connecting }
            }
        }
        if generation == pollGeneration {
            pollTask = nil
        }
    }

    /// 状态变化（已送达→处理中→已回复）发生在旧消息上，
    /// 长轮询只带新消息时靠这里补拉最近一段合并状态。
    private func syncRecentStatuses() async {
        guard let token = deviceToken else { return }
        let hasPendingUserMessage = messages.contains {
            $0.isUser && ($0.status == "delivered" || $0.status == "processing")
        }
        guard hasPendingUserMessage else { return }
        let afterId = max(0, latestServerId - 50)
        if let page = try? await client.fetchMessages(token: token, afterId: afterId, limit: 100) {
            merge(page.messages)
        }
    }

    // MARK: - 发送文字

    func send(text rawText: String) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, deviceToken != nil else { return }
        let clientId = UUID().uuidString
        let now = Date().timeIntervalSince1970
        let temp = RelayMessage(
            id: nextTempId, clientId: clientId, role: "user", type: "text",
            text: text, status: "sending", inReplyTo: nil,
            createdAt: now, updatedAt: now)
        nextTempId -= 1
        messages.append(temp)
        sortMessages()
        Task { await deliver(temp) }
    }

    private func deliver(_ temp: RelayMessage) async {
        guard let token = deviceToken, let clientId = temp.clientId else { return }
        do {
            let saved = try await client.sendMessage(token: token, clientId: clientId, text: temp.text)
            log("send_text_ok", "len=\(temp.text.count)")
            merge([saved])
            connectionState = .connected
        } catch let error as RelayError where error.isUnauthorized {
            handleUnauthorized()
        } catch {
            log("send_text_fail", "\(error)", level: "error")
            markFailed(clientId: clientId)
            connectionState = .disconnected
        }
    }

    // MARK: - 发送附件（图片/文件）

    /// 点发送时调用（附件先在输入区预览、可带 caption 说明）：
    /// 一条消息最多带 4 个附件（中继上限），先存 pending 目录、乐观上屏
    /// （图片可本地预览），后台逐个上传 → 一条消息发出 → 合并服务端版本。
    /// 失败保留本地文件，点按重试复用。type 按是否全是图片自动判断。
    /// 返回是否已排队发送；校验没过返回 false，界面保留已选附件不清空。
    @discardableResult
    func sendAttachments(
        items: [(data: Data, filename: String, mime: String)],
        caption: String = ""
    ) -> Bool {
        guard deviceToken != nil, !items.isEmpty else { return false }
        guard items.count <= 4 else {
            notice = "一次最多发 4 个附件，多出来的请下一条再发。"
            return false
        }
        for item in items {
            guard !item.data.isEmpty else {
                notice = "有文件是空的，发不了。"
                return false
            }
            guard item.data.count <= AppState.maxAttachmentBytes else {
                notice = "文件太大了（\(RelayAttachment.formatBytes(item.data.count))），最大支持 20MB，换个小一点的再发。"
                return false
            }
        }

        let clientId = UUID().uuidString
        var placeholders: [RelayAttachment] = []
        var localPaths: [String] = []
        do {
            try FileManager.default.createDirectory(
                at: AppState.pendingDirectory, withIntermediateDirectories: true)
            for (index, item) in items.enumerated() {
                let safeName = AppState.sanitizedFilename(item.filename)
                let pendingURL = AppState.pendingDirectory
                    .appendingPathComponent("\(clientId)-\(index)-\(safeName)")
                try item.data.write(to: pendingURL, options: .atomic)
                placeholders.append(RelayAttachment(
                    id: "local-\(clientId)-\(index)", filename: item.filename,
                    mime: item.mime, size: item.data.count, sha256: nil))
                localPaths.append(pendingURL.path)
            }
        } catch {
            notice = "文件保存失败，请再选一次。"
            return false
        }

        let allImages = items.allSatisfy { $0.mime.lowercased().hasPrefix("image/") }
        let now = Date().timeIntervalSince1970
        let temp = RelayMessage(
            id: nextTempId, clientId: clientId, role: "user",
            type: allImages ? "image" : "file",
            text: caption.trimmingCharacters(in: .whitespacesAndNewlines),
            status: "sending", inReplyTo: nil,
            createdAt: now, updatedAt: now,
            attachments: placeholders,
            localAttachmentPath: localPaths.first,
            localAttachmentPaths: localPaths)
        nextTempId -= 1
        messages.append(temp)
        sortMessages()
        Task { await deliverAttachment(temp) }
        return true
    }

    private func deliverAttachment(_ temp: RelayMessage) async {
        guard let token = deviceToken, let clientId = temp.clientId else { return }
        let localPaths = temp.localAttachmentPaths.isEmpty
            ? [temp.localAttachmentPath].compactMap { $0 }
            : temp.localAttachmentPaths
        guard localPaths.count == temp.attachments.count, !localPaths.isEmpty else {
            markFailed(clientId: clientId)
            notice = "本地文件已不在了，请重新选择发送。"
            return
        }
        do {
            var uploadedIds: [String] = []
            for (index, placeholder) in temp.attachments.enumerated() {
                guard let data = try? Data(
                    contentsOf: URL(fileURLWithPath: localPaths[index])) else {
                    markFailed(clientId: clientId)
                    notice = "本地文件已不在了，请重新选择发送。"
                    return
                }
                let uploaded = try await client.uploadAttachment(
                    token: token, data: data,
                    filename: placeholder.filename, mime: placeholder.mime)
                // 把刚上传的文件直接放进附件缓存，服务端气泡不用再下载一遍自己的图。
                cacheDownloaded(data: data, for: uploaded)
                uploadedIds.append(uploaded.id)
            }
            let saved = try await client.sendMessage(
                token: token, clientId: clientId, text: temp.text,
                type: temp.type, attachmentIds: uploadedIds)
            log("send_attachments_ok", "count=\(uploadedIds.count)")
            merge([saved])
            connectionState = .connected
            for path in localPaths {
                try? FileManager.default.removeItem(atPath: path)
            }
        } catch let error as RelayError where error.isUnauthorized {
            handleUnauthorized()
        } catch {
            log("send_attachment_fail", "\(error)", level: "error")
            // 保留 pending 文件，状态置失败，点按重试复用本地文件重新上传。
            markFailed(clientId: clientId)
            connectionState = .disconnected
        }
    }

    func retry(message: RelayMessage) {
        // 以列表里的最新版本为准（带 localAttachmentPath），不用界面传来的旧拷贝。
        guard let current = messages.first(where: { $0.id == message.id }),
              current.isLocalOnly, current.status == "failed" else { return }
        if let index = messages.firstIndex(where: { $0.id == current.id }) {
            messages[index].status = "sending"
        }
        if !current.localAttachmentPaths.isEmpty || current.localAttachmentPath != nil || current.type == "image" || current.type == "file" {
            Task { await deliverAttachment(current) }
        } else {
            Task { await deliver(current) }
        }
    }

    private func markFailed(clientId: String) {
        if let index = messages.firstIndex(where: { $0.clientId == clientId && $0.isLocalOnly }) {
            messages[index].status = "failed"
        }
    }

    // MARK: - 附件下载与缓存

    /// 把附件下载缓存到 Documents/attachments/<id>-<filename> 并返回本地 URL，
    /// 已缓存直接返回。文件点按预览（QuickLook）用这个。
    func downloadAttachment(for attachment: RelayAttachment) async throws -> URL {
        let url = AppState.cachedAttachmentURL(for: attachment)
        if FileManager.default.fileExists(atPath: url.path) {
            return url
        }
        _ = try await attachmentData(for: attachment)
        return url
    }

    /// 附件数据：内存缓存 → 磁盘缓存 → 下载（下载后写磁盘，图片再进内存缓存）。
    /// 图片气泡预览用这个。
    func attachmentData(for attachment: RelayAttachment) async throws -> Data {
        if let cached = imageDataCache[attachment.id] {
            return cached
        }
        let url = AppState.cachedAttachmentURL(for: attachment)
        if let data = try? Data(contentsOf: url), !data.isEmpty {
            rememberImageData(data, for: attachment)
            return data
        }
        guard !attachment.isLocalPlaceholder else {
            throw RelayError.network("本地附件尚未上传完成")
        }
        guard let token = deviceToken else {
            throw RelayError.http(status: 401, message: "尚未配对")
        }
        let data = try await client.downloadAttachment(token: token, id: attachment.id)
        cacheDownloaded(data: data, for: attachment)
        return data
    }

    private func cacheDownloaded(data: Data, for attachment: RelayAttachment) {
        let url = AppState.cachedAttachmentURL(for: attachment)
        try? FileManager.default.createDirectory(
            at: AppState.attachmentsDirectory, withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        rememberImageData(data, for: attachment)
    }

    private func rememberImageData(_ data: Data, for attachment: RelayAttachment) {
        guard attachment.isImage else { return }
        if imageDataCache.count >= 20 {
            imageDataCache.removeAll()
        }
        imageDataCache[attachment.id] = data
    }

    // MARK: - 附件目录

    private static var documentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
    }

    private static var pendingDirectory: URL {
        documentsDirectory.appendingPathComponent("pending", isDirectory: true)
    }

    private static var attachmentsDirectory: URL {
        documentsDirectory.appendingPathComponent("attachments", isDirectory: true)
    }

    private static func cachedAttachmentURL(for attachment: RelayAttachment) -> URL {
        let name = "\(sanitizedFilename(attachment.id))-\(sanitizedFilename(attachment.filename))"
        return attachmentsDirectory.appendingPathComponent(name)
    }

    /// 文件名进本地路径前去掉路径分隔符，防止 ../ 之类把文件写到目录外。
    private static func sanitizedFilename(_ raw: String) -> String {
        var name = raw
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\0", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty || name == "." || name == ".." {
            name = "file"
        }
        return name
    }

    // MARK: - 合并与缓存

    /// 按服务端 id 合并；乐观消息按 client_id 被服务端版本替换，去重。
    private func merge(_ incoming: [RelayMessage], notifyNewAssistant: Bool = false) {
        guard !incoming.isEmpty else { return }
        if notifyNewAssistant {
            notifyIfBackgrounded(incoming)
        }
        var byId: [Int: RelayMessage] = [:]
        for message in messages where !message.isLocalOnly {
            byId[message.id] = message
        }
        let incomingClientIds = Set(incoming.compactMap { $0.clientId })
        var locals = messages.filter {
            $0.isLocalOnly && !incomingClientIds.contains($0.clientId ?? "")
        }
        for message in incoming {
            byId[message.id] = message
        }
        // 只保留最近一段服务端消息，本地未发出的始终保留。
        var serverMessages = byId.values.sorted { $0.id < $1.id }
        if serverMessages.count > AppState.maxCachedMessages {
            serverMessages = Array(serverMessages.suffix(AppState.maxCachedMessages))
        }
        locals.sort { $0.createdAt < $1.createdAt }
        messages = serverMessages + locals
        saveCache(serverMessages)
    }

    /// 后台提醒开着且 App 不在前台时，新到的 Muse 消息弹本地通知。
    /// 只认以前没见过的服务端 id，历史补拉/状态同步不弹。
    private func notifyIfBackgrounded(_ incoming: [RelayMessage]) {
        guard backgroundReminderEnabled,
              UIApplication.shared.applicationState != .active else { return }
        let knownIds = Set(messages.filter { !$0.isLocalOnly }.map { $0.id })
        let fresh = incoming.filter {
            !$0.isUser && !$0.isProgress && !$0.isLocalOnly && !knownIds.contains($0.id)
        }
        for message in fresh.prefix(3) {
            let summary: String
            if !message.text.isEmpty {
                summary = String(message.text.prefix(80))
            } else if message.hasAttachments {
                summary = message.type == "image" ? "发来一张图片" : "发来一个文件"
            } else {
                summary = "有新消息"
            }
            BackgroundReminder.shared.notify(messageId: message.id, summary: summary)
        }
    }

    private func sortMessages() {
        let server = messages.filter { !$0.isLocalOnly }.sorted { $0.id < $1.id }
        let locals = messages.filter { $0.isLocalOnly }.sorted { $0.createdAt < $1.createdAt }
        messages = server + locals
    }

    private func saveCache(_ serverMessages: [RelayMessage]) {
        if let data = try? JSONEncoder().encode(serverMessages) {
            UserDefaults.standard.set(data, forKey: AppState.cacheKey)
        }
    }

    private static func loadCache() -> [RelayMessage] {
        guard let data = UserDefaults.standard.data(forKey: cacheKey),
              let decoded = try? JSONDecoder().decode([RelayMessage].self, from: data) else {
            return []
        }
        return decoded
    }
}
