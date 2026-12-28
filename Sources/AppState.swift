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
    /// 当前话题的消息（界面只显示这一份）；各话题消息在 buckets 里隔离存放。
    @Published private(set) var messages: [RelayMessage] = []
    @Published private(set) var topics: [RelayTopic] = []
    /// 任务看板（v1.0.21）：Muse 长任务的任务卡，话题状态行/状态条共用。
    @Published private(set) var tasks: [RelayTask] = []
    /// 用量快照（v1.0.26）：设置页详情卡与聊天页顶上合并一行共用。
    @Published private(set) var usage: UsageInfo?
    @Published private(set) var currentTopicId: Int
    /// 搜索跳转要定位高亮的消息 id；聊天页滚动到它并短暂高亮后清掉。
    @Published var highlightMessageId: Int?
    /// 分享收件箱里待发送条数（失败保留时聊天页显示重试条）。
    @Published private(set) var shareInboxPendingCount: Int = 0
    @Published private(set) var connectionState: ConnectionState = .disconnected
    @Published private(set) var relayBaseURL: String
    @Published var notice: String?
    /// 后台提醒开关（静音保活 + 本地通知），默认关，持久化，冷启动恢复。
    @Published private(set) var backgroundReminderEnabled: Bool
    @Published private(set) var notificationAuthText: String = "未知"
    @Published private(set) var keepAliveText: String = "保活未运行"

    private var deviceToken: String?
    /// 按话题隔离的消息桶（服务端消息 + 本地乐观消息），互不串话。
    private var buckets: [Int: [RelayMessage]] = [:]
    private var isImportingShare = false
    private var pollTask: Task<Void, Never>?
    private var pollGeneration = 0
    private var nextTempId = -1
    private var didBootstrap = false

    /// 已下载图片的内存缓存（附件 id → 数据），避免气泡重建时反复读盘/下载。
    private var imageDataCache: [String: Data] = [:]

    private static let relayURLKey = "relayBaseURL"
    private static let backgroundReminderKey = "backgroundReminderEnabled"
    private static let currentTopicKey = "currentTopicIdV1"
    /// v1.0.13 及以前的单话题缓存，迁移到主对话后不再写。
    private static let legacyCacheKey = "cachedMessagesV1"
    private static let maxCachedMessages = 200
    static let maxAttachmentBytes = 20 * 1024 * 1024   // 中继上限 20MB

    init() {
        let savedURL = UserDefaults.standard.string(forKey: AppState.relayURLKey)
        relayBaseURL = savedURL ?? RelayClient.defaultBaseURL
        backgroundReminderEnabled = UserDefaults.standard.bool(
            forKey: AppState.backgroundReminderKey)
        deviceToken = KeychainStore.loadToken()
        isPaired = deviceToken != nil
        // 当前话题持久化、冷启动恢复；话题列表拉回来后若已被删会切回主对话。
        let savedTopic = UserDefaults.standard.integer(forKey: AppState.currentTopicKey)
        currentTopicId = savedTopic > 0 ? savedTopic : 1
        buckets[1] = AppState.loadCache(topicId: 1)
        if currentTopicId != 1 {
            buckets[currentTopicId] = AppState.loadCache(topicId: currentTopicId)
        }
        messages = buckets[currentTopicId] ?? []
        shareInboxPendingCount = ShareInboxStore.pendingCount()
    }

    var currentTopic: RelayTopic? {
        topics.first { $0.id == currentTopicId }
    }

    var currentTopicName: String {
        if let topic = currentTopic { return topic.displayName }
        return currentTopicId == 1 ? "主对话" : "话题 \(currentTopicId)"
    }

    func topicName(for topicId: Int) -> String {
        if let topic = topics.first(where: { $0.id == topicId }) {
            return topic.displayName
        }
        return topicId == 1 ? "主对话" : "话题 \(topicId)"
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
        refreshNotificationStatus()
        if backgroundReminderEnabled {
            BackgroundReminder.shared.startKeepAlive()
        }
        await startChatSession()
        checkShareInbox()
    }

    func refreshNotificationStatus() {
        BackgroundReminder.shared.notificationAuthorizationStatus { [weak self] status in
            guard let self = self else { return }
            switch status {
            case .authorized, .provisional, .ephemeral:
                self.notificationAuthText = "已允许"
            case .denied:
                self.notificationAuthText = "未允许（去系统设置开启）"
            case .notDetermined:
                self.notificationAuthText = "还没询问"
            @unknown default:
                self.notificationAuthText = "未知"
            }
            self.keepAliveText = BackgroundReminder.shared.keepAliveStatusText
        }
    }

    func handleForeground() {
        refreshNotificationStatus()
        guard isPaired else {
            shareInboxPendingCount = ShareInboxStore.pendingCount()
            return
        }
        Task { await startChatSession() }
        checkShareInbox()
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
        await refreshWorkState()
        await loadHistory(topicId: currentTopicId)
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
        // 配对前分享进来的内容这时导入发送，不丢。
        checkShareInbox()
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
        topics = []
        tasks = []
        usage = nil
        buckets = [:]
        currentTopicId = 1
        highlightMessageId = nil
        UserDefaults.standard.removeObject(forKey: AppState.currentTopicKey)
        connectionState = .disconnected
        AppState.clearAllCaches()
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

    private func latestServerId(topicId: Int) -> Int {
        (buckets[topicId] ?? []).map { $0.id }.filter { $0 > 0 }.max() ?? 0
    }

    /// 拉某话题历史：从头分页到最新，只保留最近一段（merge 里截断）。
    /// 用服务端全量替换该话题的服务端消息（本地未发出的保留），
    /// 这样别处删掉/改掉的不会在本地残留。
    private func loadHistory(topicId: Int) async {
        guard let token = deviceToken else { return }
        do {
            var afterId = 0
            var collected: [RelayMessage] = []
            for _ in 0..<20 {
                let page = try await client.fetchMessages(
                    token: token, topicId: topicId, afterId: afterId, limit: 200)
                collected.append(contentsOf: page.messages)
                guard let last = page.messages.last, last.id < page.latestId else { break }
                afterId = last.id
            }
            replaceServerMessages(topicId: topicId, with: collected)
            if topicId == currentTopicId {
                connectionState = .connected
            }
        } catch let error as RelayError where error.isUnauthorized {
            handleUnauthorized()
        } catch is CancellationError {
            // 忽略
        } catch {
            log("history_fail", "topic=\(topicId) \(error)", level: "error")
            if topicId == currentTopicId {
                connectionState = .disconnected
            }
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
        // 长轮询全部话题：后台时别的的话题来 Muse 消息也要弹通知
        // （旧版只跟当前话题，是「有时候不弹窗」的主因之一）。
        var backoffSeconds: UInt64 = 2
        var afterId = max(
            UserDefaults.standard.integer(forKey: "lastPollMessageIdV1"),
            buckets.values.flatMap { $0 }.map { $0.id }.filter { $0 > 0 }.max() ?? 0)
        while !Task.isCancelled {
            guard let token = deviceToken, generation == pollGeneration else { break }
            // 保活看门狗：静音循环被系统停掉就重启。
            if backgroundReminderEnabled {
                BackgroundReminder.shared.resumeKeepAliveIfNeeded(enabled: true)
                keepAliveText = BackgroundReminder.shared.keepAliveStatusText
            }
            do {
                let result = try await client.poll(
                    token: token, afterId: afterId, timeout: 25)
                if Task.isCancelled || generation != pollGeneration { break }
                if !result.messages.isEmpty {
                    let grouped = Dictionary(grouping: result.messages) {
                        $0.topicId > 0 ? $0.topicId : currentTopicId
                    }
                    for (tid, msgs) in grouped {
                        merge(msgs, topicId: tid, notifyNewAssistant: true)
                    }
                    if let maxId = result.messages.map({ $0.id }).max(),
                       maxId > afterId {
                        afterId = maxId
                        UserDefaults.standard.set(
                            afterId, forKey: "lastPollMessageIdV1")
                    }
                }
                connectionState = .connected
                backoffSeconds = 2
                await syncRecentStatuses(topicId: currentTopicId)
                await refreshWorkState()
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
    private func syncRecentStatuses(topicId: Int) async {
        guard let token = deviceToken else { return }
        let hasPendingUserMessage = (buckets[topicId] ?? []).contains {
            $0.isUser && ($0.status == "delivered" || $0.status == "processing")
        }
        guard hasPendingUserMessage else { return }
        let afterId = max(0, latestServerId(topicId: topicId) - 50)
        if let page = try? await client.fetchMessages(
            token: token, topicId: topicId, afterId: afterId, limit: 100) {
            merge(page.messages, topicId: topicId)
        }
    }

    // MARK: - 发送文字

    /// 发到当前话题（发送瞬间锁定话题，之后切换话题不串话）。
    func send(text rawText: String) {
        Task { await sendAndWait(text: rawText, topicId: currentTopicId) }
    }

    /// 同 send，但等服务端确认后返回成败（分享导入要据此清收件箱）。
    @discardableResult
    func sendAndWait(text rawText: String, topicId: Int) async -> Bool {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, deviceToken != nil else { return false }
        let clientId = UUID().uuidString
        let now = Date().timeIntervalSince1970
        let temp = RelayMessage(
            id: nextTempId, topicId: topicId, clientId: clientId,
            role: "user", type: "text",
            text: text, status: "sending", inReplyTo: nil,
            createdAt: now, updatedAt: now)
        nextTempId -= 1
        appendLocal(temp)
        return await deliver(temp)
    }

    @discardableResult
    private func deliver(_ temp: RelayMessage) async -> Bool {
        guard let token = deviceToken, let clientId = temp.clientId else { return false }
        do {
            let saved = try await client.sendMessage(
                token: token, clientId: clientId, text: temp.text,
                topicId: temp.topicId)
            log("send_text_ok", "topic=\(temp.topicId) len=\(temp.text.count)")
            merge([saved], topicId: temp.topicId)
            connectionState = .connected
            // 刚发出的消息让话题变「干活中」，状态条立刻出现不用等轮询。
            Task { await refreshWorkState() }
            return true
        } catch let error as RelayError where error.isUnauthorized {
            handleUnauthorized()
            return false
        } catch {
            log("send_text_fail", "topic=\(temp.topicId) \(error)", level: "error")
            markFailed(clientId: clientId, topicId: temp.topicId)
            connectionState = .disconnected
            return false
        }
    }

    /// 本地乐观消息进它所属话题的桶；是当前话题才刷新界面。
    private func appendLocal(_ temp: RelayMessage) {
        var bucket = buckets[temp.topicId] ?? AppState.loadCache(topicId: temp.topicId)
        bucket.append(temp)
        setBucket(topicId: temp.topicId, messages: sorted(bucket))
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
        // 同步校验+乐观上屏在 queueAttachments 里做（界面要立刻知道能不能清输入区），
        // 真正上传在后台；分享导入走 sendAttachmentsAndWait 等结果。
        guard let temp = queueAttachments(
            items: items, caption: caption, topicId: currentTopicId) else {
            return false
        }
        Task { await deliverAttachment(temp) }
        return true
    }

    /// 分享导入用：排队并等上传+发送完成，返回成败。
    @discardableResult
    func sendAttachmentsAndWait(
        items: [(data: Data, filename: String, mime: String)],
        caption: String = "",
        topicId: Int
    ) async -> Bool {
        guard let temp = queueAttachments(
            items: items, caption: caption, topicId: topicId) else {
            return false
        }
        return await deliverAttachment(temp)
    }

    /// 校验、存 pending、乐观上屏，返回待发送的乐观消息；校验没过返回 nil。
    private func queueAttachments(
        items: [(data: Data, filename: String, mime: String)],
        caption: String,
        topicId: Int
    ) -> RelayMessage? {
        guard deviceToken != nil, !items.isEmpty else { return nil }
        guard items.count <= 4 else {
            notice = "一次最多发 4 个附件，多出来的请下一条再发。"
            return nil
        }
        for item in items {
            guard !item.data.isEmpty else {
                notice = "有文件是空的，发不了。"
                return nil
            }
            guard item.data.count <= AppState.maxAttachmentBytes else {
                notice = "文件太大了（\(RelayAttachment.formatBytes(item.data.count))），最大支持 20MB，换个小一点的再发。"
                return nil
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
            return nil
        }

        let allImages = items.allSatisfy { $0.mime.lowercased().hasPrefix("image/") }
        let now = Date().timeIntervalSince1970
        let temp = RelayMessage(
            id: nextTempId, topicId: topicId, clientId: clientId, role: "user",
            type: allImages ? "image" : "file",
            text: caption.trimmingCharacters(in: .whitespacesAndNewlines),
            status: "sending", inReplyTo: nil,
            createdAt: now, updatedAt: now,
            attachments: placeholders,
            localAttachmentPath: localPaths.first,
            localAttachmentPaths: localPaths)
        nextTempId -= 1
        appendLocal(temp)
        return temp
    }

    @discardableResult
    private func deliverAttachment(_ temp: RelayMessage) async -> Bool {
        guard let token = deviceToken, let clientId = temp.clientId else { return false }
        let localPaths = temp.localAttachmentPaths.isEmpty
            ? [temp.localAttachmentPath].compactMap { $0 }
            : temp.localAttachmentPaths
        guard localPaths.count == temp.attachments.count, !localPaths.isEmpty else {
            markFailed(clientId: clientId, topicId: temp.topicId)
            notice = "本地文件已不在了，请重新选择发送。"
            return false
        }
        do {
            var uploadedIds: [String] = []
            for (index, placeholder) in temp.attachments.enumerated() {
                guard let data = try? Data(
                    contentsOf: URL(fileURLWithPath: localPaths[index])) else {
                    markFailed(clientId: clientId, topicId: temp.topicId)
                    notice = "本地文件已不在了，请重新选择发送。"
                    return false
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
                type: temp.type, attachmentIds: uploadedIds,
                topicId: temp.topicId)
            log("send_attachments_ok",
                "topic=\(temp.topicId) count=\(uploadedIds.count)")
            merge([saved], topicId: temp.topicId)
            connectionState = .connected
            for path in localPaths {
                try? FileManager.default.removeItem(atPath: path)
            }
            return true
        } catch let error as RelayError where error.isUnauthorized {
            handleUnauthorized()
            return false
        } catch {
            log("send_attachment_fail", "topic=\(temp.topicId) \(error)", level: "error")
            // 保留 pending 文件，状态置失败，点按重试复用本地文件重新上传。
            markFailed(clientId: clientId, topicId: temp.topicId)
            connectionState = .disconnected
            return false
        }
    }

    func retry(message: RelayMessage) {
        // 以所属话题桶里的最新版本为准（带 localAttachmentPath），不用界面传来的旧拷贝。
        let bucket = buckets[message.topicId] ?? []
        guard let current = bucket.first(where: { $0.id == message.id }),
              current.isLocalOnly, current.status == "failed" else { return }
        updateLocalStatus(clientId: current.clientId, topicId: current.topicId,
                          status: "sending")
        if !current.localAttachmentPaths.isEmpty || current.localAttachmentPath != nil || current.type == "image" || current.type == "file" {
            Task { await deliverAttachment(current) }
        } else {
            Task { await deliver(current) }
        }
    }

    private func markFailed(clientId: String, topicId: Int) {
        updateLocalStatus(clientId: clientId, topicId: topicId, status: "failed")
    }

    private func updateLocalStatus(clientId: String?, topicId: Int, status: String) {
        guard var bucket = buckets[topicId],
              let index = bucket.firstIndex(where: {
                  $0.clientId == clientId && $0.isLocalOnly
              }) else { return }
        bucket[index].status = status
        setBucket(topicId: topicId, messages: bucket)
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

    // MARK: - 话题（多话题 + 搜索，v1.0.14）

    /// 拉话题列表；当前话题已被删（或列表里没有）就切回主对话。
    /// 拉失败不清空已有列表（离线时还能看缓存话题名）。
    func refreshTopics() async {
        guard let token = deviceToken else { return }
        do {
            let fetched = try await client.fetchTopics(token: token)
            topics = fetched.sorted { $0.id < $1.id }
            if !topics.contains(where: { $0.id == currentTopicId }) {
                log("topic_gone_fallback_main", "topic=\(currentTopicId)")
                switchTopic(to: 1)
            }
        } catch let error as RelayError where error.isUnauthorized {
            handleUnauthorized()
        } catch {
            log("topics_fail", "\(error)", level: "error")
        }
    }

    /// 任务看板 + 话题干活状态一起刷新（看板页/话题页打开时每 5 秒调）。
    func refreshWorkState() async {
        await refreshTopics()
        await refreshTasks()
        await refreshUsage()
    }

    /// 拉用量快照；失败保留旧值（带更新时间显示，不装实时）。
    func refreshUsage() async {
        guard let token = deviceToken else { return }
        do {
            if let fetched = try await client.fetchUsage(token: token) {
                usage = fetched
            }
        } catch let error as RelayError where error.isUnauthorized {
            handleUnauthorized()
        } catch {
            log("usage_fail", "\(error)", level: "error")
        }
    }

    func refreshTasks() async {
        guard let token = deviceToken else { return }
        do {
            tasks = try await client.fetchTasks(token: token)
        } catch let error as RelayError where error.isUnauthorized {
            handleUnauthorized()
        } catch {
            // 旧中继没有 /tasks 或网络抖动：保留旧看板，不打扰聊天。
            log("tasks_fail", "\(error)", level: "error")
        }
    }

    var doingTaskCount: Int {
        tasks.filter { $0.status == "doing" }.count
    }

    func tasks(withStatus status: String) -> [RelayTask] {
        tasks.filter { $0.status == status }
    }

    var doneTaskCount: Int {
        tasks.filter { $0.status == "done" }.count
    }

    /// 清理已完成卡片，成功后刷新看板。只记数量，不记内容。
    func cleanupDoneTasks() async throws -> Int {
        guard let token = deviceToken else {
            throw RelayError.http(status: 401, message: "尚未配对")
        }
        do {
            let result = try await client.cleanupDoneTasks(token: token)
            log("tasks_cleanup_done", "deleted=\(result.deletedCount)")
            await refreshWorkState()
            return result.deletedCount
        } catch {
            log("tasks_cleanup_done_fail", "\(error)", level: "error")
            throw error
        }
    }

    /// 左滑删除单张卡片，成功后刷新看板。只记 id，不记内容。
    func deleteTask(id: Int) async throws {
        guard let token = deviceToken else {
            throw RelayError.http(status: 401, message: "尚未配对")
        }
        do {
            try await client.deleteTask(token: token, taskId: id)
            tasks.removeAll { $0.id == id }
            log("task_delete", "id=\(id)")
            await refreshWorkState()
        } catch {
            log("task_delete_fail", "\(error)", level: "error")
            throw error
        }
    }

    /// 切换话题：先上缓存、持久化、重启长轮询，再拉该话题历史。
    func switchTopic(to topicId: Int) {
        guard topicId != currentTopicId else {
            messages = buckets[topicId] ?? messages
            return
        }
        currentTopicId = topicId
        UserDefaults.standard.set(topicId, forKey: AppState.currentTopicKey)
        if buckets[topicId] == nil {
            buckets[topicId] = AppState.loadCache(topicId: topicId)
        }
        messages = buckets[topicId] ?? []
        log("topic_switch", "topic=\(topicId)")
        restartPollingForCurrentTopic()
    }

    private func restartPollingForCurrentTopic() {
        pollGeneration += 1
        pollTask?.cancel()
        pollTask = nil
        guard isPaired else { return }
        let topicId = currentTopicId
        Task {
            await loadHistory(topicId: topicId)
            if topicId == currentTopicId {
                startPolling()
            }
        }
    }

    /// 新建话题，成功返回新话题（界面随后切换过去）；失败弹提示返回 nil。
    func createTopic(name: String) async -> RelayTopic? {
        guard let token = deviceToken else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            // 空名 = 默认「新话题」，首条消息后中继自动取名。
            let topic = try await client.createTopic(token: token, name: trimmed)
            if let index = topics.firstIndex(where: { $0.id == topic.id }) {
                topics[index] = topic
            } else {
                topics.append(topic)
                topics.sort { $0.id < $1.id }
            }
            log("topic_create", "topic=\(topic.id)")
            return topic
        } catch let error as RelayError where error.isUnauthorized {
            handleUnauthorized()
            return nil
        } catch {
            log("topic_create_fail", "\(error)", level: "error")
            notice = "新建话题失败：\((error as? LocalizedError)?.errorDescription ?? "请稍后再试")"
            return nil
        }
    }

    @discardableResult
    func renameTopic(topicId: Int, name: String) async -> Bool {
        guard let token = deviceToken else { return false }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            notice = "话题名不能为空。"
            return false
        }
        do {
            let topic = try await client.renameTopic(
                token: token, topicId: topicId, name: trimmed)
            if let index = topics.firstIndex(where: { $0.id == topic.id }) {
                topics[index] = topic
            }
            log("topic_rename", "topic=\(topicId)")
            return true
        } catch let error as RelayError where error.isUnauthorized {
            handleUnauthorized()
            return false
        } catch {
            log("topic_rename_fail", "topic=\(topicId) \(error)", level: "error")
            notice = "改名失败，请稍后再试。"
            return false
        }
    }

    /// 删除话题（主对话不可删，界面已拦、中继也会 400）。
    /// 删的是当前话题就切回主对话；本地桶与缓存一并清掉。
    @discardableResult
    func deleteTopic(topicId: Int) async -> Bool {
        guard topicId != 1, let token = deviceToken else { return false }
        do {
            try await client.deleteTopic(token: token, topicId: topicId)
            topics.removeAll { $0.id == topicId }
            buckets[topicId] = nil
            AppState.clearCache(topicId: topicId)
            log("topic_delete", "topic=\(topicId)")
            if currentTopicId == topicId {
                switchTopic(to: 1)
            }
            return true
        } catch let error as RelayError where error.isUnauthorized {
            handleUnauthorized()
            return false
        } catch {
            log("topic_delete_fail", "topic=\(topicId) \(error)", level: "error")
            notice = "删除话题失败，请稍后再试。"
            return false
        }
    }

    /// 全文搜索（所有话题）。只记结果条数，不记关键词。
    func search(query: String) async throws -> [RelayMessage] {
        guard let token = deviceToken else {
            throw RelayError.http(status: 401, message: "尚未配对")
        }
        let results = try await client.search(token: token, query: query)
        log("search", "results=\(results.count)")
        return results
    }

    /// 点搜索结果：切到该话题、确保该消息已加载，然后高亮定位。
    /// 消息不在最近一段里时按 after_id=该消息-1 拉一窗（该消息起 60 条）
    /// 替换当前显示段，长轮询随后会把更新的消息补回来；
    /// 该消息之前的更早历史这一窗里没有（契约只有 after_id，拉不到之前）。
    func openSearchResult(_ rawTarget: RelayMessage) {
        var target = rawTarget
        if target.topicId <= 0 { target.topicId = 1 }
        log("search_open", "topic=\(target.topicId) msg=\(target.id)")
        Task {
            if target.topicId != currentTopicId {
                switchTopic(to: target.topicId)
            }
            if !(buckets[target.topicId] ?? []).contains(where: { $0.id == target.id }),
               let token = deviceToken {
                if let page = try? await client.fetchMessages(
                    token: token, topicId: target.topicId,
                    afterId: max(0, target.id - 1), limit: 60) {
                    replaceServerMessages(topicId: target.topicId, with: page.messages)
                }
            }
            // 等搜索页收起动画结束再高亮滚动，避免滚在 sheet 下面看不见。
            try? await Task.sleep(nanoseconds: 400_000_000)
            if target.topicId == currentTopicId {
                highlightMessageId = target.id
            }
        }
    }

    /// 状态页：中继设备状态（超时 5 秒在 RelayClient 里设）。
    func fetchDeviceStatus() async throws -> DeviceStatus {
        guard let token = deviceToken else {
            throw RelayError.http(status: 401, message: "尚未配对")
        }
        return try await client.deviceStatus(token: token)
    }

    /// 状态页：附件占用统计。
    func fetchDeviceStorage() async throws -> DeviceStorage {
        guard let token = deviceToken else {
            throw RelayError.http(status: 401, message: "尚未配对")
        }
        return try await client.deviceStorage(token: token)
    }

    /// 清理 30 天前附件文件（消息保留）。只记事件和数量，不记内容。
    func cleanupOldAttachments() async throws -> StorageCleanupResult {
        guard let token = deviceToken else {
            throw RelayError.http(status: 401, message: "尚未配对")
        }
        do {
            let result = try await client.cleanupStorage(token: token, days: 30)
            log("storage_cleanup",
                "deleted=\(result.deletedCount) freed=\(result.freedBytes)")
            return result
        } catch {
            log("storage_cleanup_fail", "\(error)", level: "error")
            throw error
        }
    }

    /// 主动清理全部附件文件（含刚发的，消息保留）。只记事件和数量。
    func cleanupAllAttachments() async throws -> StorageCleanupResult {
        guard let token = deviceToken else {
            throw RelayError.http(status: 401, message: "尚未配对")
        }
        do {
            let result = try await client.cleanupAllStorage(token: token)
            log("storage_cleanup_all",
                "deleted=\(result.deletedCount) freed=\(result.freedBytes)")
            return result
        } catch {
            log("storage_cleanup_all_fail", "\(error)", level: "error")
            throw error
        }
    }

    // MARK: - 分享收件箱导入（v1.0.14）

    /// 打开 musebridge://share：带 text 参数是扩展的降级传法（共享容器不可用），
    /// 无参数就检查共享收件箱。
    func handleShareURL(_ url: URL) {
        guard url.scheme?.lowercased() == ShareInboxStore.urlScheme else { return }
        log("share_url_open", "host=\(url.host ?? "-")")
        if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let text = components.queryItems?.first(where: { $0.name == "text" })?.value,
           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard isPaired else {
                notice = "先完成配对，分享内容才能发给 Muse。"
                return
            }
            notice = "已收到分享内容，正在发送到「\(currentTopicName)」…"
            Task {
                let ok = await sendAndWait(text: text, topicId: currentTopicId)
                notice = ok ? "分享内容已发送" : "分享内容发送失败，点气泡可重试"
                log(ok ? "share_import_ok" : "share_import_fail", "via=url")
            }
            return
        }
        checkShareInbox()
    }

    /// 启动/回前台/打开分享链接时检查收件箱，导入发到当前话题。
    /// 成功清条目；失败保留，聊天页显示重试条，下次回前台也会再试。
    func checkShareInbox() {
        shareInboxPendingCount = ShareInboxStore.pendingCount()
        guard shareInboxPendingCount > 0, !isImportingShare else { return }
        guard isPaired else {
            notice = "有 \(shareInboxPendingCount) 条分享内容待发送，先完成配对。"
            return
        }
        isImportingShare = true
        let topicId = currentTopicId
        notice = "已收到分享内容，正在发送到「\(currentTopicName)」…"
        Task {
            let items = ShareInboxStore.load()
            var succeeded: Set<String> = []
            for item in items {
                let ok: Bool
                if let data = ShareInboxStore.imageData(for: item), !data.isEmpty {
                    var filename = item.imageFilename.map {
                        ($0 as NSString).lastPathComponent
                    } ?? "shared.jpg"
                    // 收件箱里文件名带条目 id 前缀，发出去时去掉。
                    if filename.hasPrefix("\(item.id)-") {
                        filename = String(filename.dropFirst(item.id.count + 1))
                    }
                    ok = await sendAttachmentsAndWait(
                        items: [(data: data, filename: filename,
                                 mime: item.imageMime ?? "image/jpeg")],
                        caption: item.combinedText,
                        topicId: topicId)
                } else if !item.combinedText.isEmpty {
                    ok = await sendAndWait(text: item.combinedText, topicId: topicId)
                } else {
                    // 空条目（无文字无图）直接清掉，不堵收件箱。
                    ok = true
                }
                if ok {
                    succeeded.insert(item.id)
                }
            }
            ShareInboxStore.remove(itemIds: succeeded)
            shareInboxPendingCount = ShareInboxStore.pendingCount()
            isImportingShare = false
            if shareInboxPendingCount == 0 {
                notice = "分享内容已发送"
                log("share_import_ok", "count=\(succeeded.count) topic=\(topicId)")
            } else {
                notice = "有 \(shareInboxPendingCount) 条分享内容没发出去，已保留，可点重试。"
                log("share_import_fail",
                    "left=\(shareInboxPendingCount) topic=\(topicId)", level: "error")
            }
        }
    }

    func retryShareInbox() {
        log("share_import_retry")
        checkShareInbox()
    }

    // MARK: - 合并与缓存（按话题隔离）

    private func setBucket(topicId: Int, messages newMessages: [RelayMessage]) {
        buckets[topicId] = newMessages
        if topicId == currentTopicId {
            messages = newMessages
        }
        let serverMessages = newMessages.filter { !$0.isLocalOnly }
        saveCache(topicId: topicId, serverMessages: serverMessages)
    }

    private func sorted(_ list: [RelayMessage]) -> [RelayMessage] {
        let server = list.filter { !$0.isLocalOnly }.sorted { $0.id < $1.id }
        let locals = list.filter { $0.isLocalOnly }
            .sorted { $0.createdAt < $1.createdAt }
        return server + locals
    }

    /// 按服务端 id 合并进所属话题桶；乐观消息按 client_id 被服务端版本替换。
    /// incoming 的 topicId 以服务端字段为准，topicId 参数是兜底（旧中继不带时）。
    private func merge(
        _ incoming: [RelayMessage], topicId: Int, notifyNewAssistant: Bool = false
    ) {
        guard !incoming.isEmpty else { return }
        if notifyNewAssistant {
            notifyIfBackgrounded(incoming, topicId: topicId)
        }
        var bucket = buckets[topicId] ?? AppState.loadCache(topicId: topicId)
        var byId: [Int: RelayMessage] = [:]
        for message in bucket where !message.isLocalOnly {
            byId[message.id] = message
        }
        let incomingClientIds = Set(incoming.compactMap { $0.clientId })
        let locals = bucket.filter {
            $0.isLocalOnly && !incomingClientIds.contains($0.clientId ?? "")
        }
        for var message in incoming {
            // 服务端没带 topic_id（旧数据）时归到正在拉的话题，避免串话。
            if message.topicId <= 0 { message.topicId = topicId }
            byId[message.id] = message
        }
        var serverMessages = byId.values.sorted { $0.id < $1.id }
        if serverMessages.count > AppState.maxCachedMessages {
            serverMessages = Array(serverMessages.suffix(AppState.maxCachedMessages))
        }
        bucket = serverMessages + locals.sorted { $0.createdAt < $1.createdAt }
        setBucket(topicId: topicId, messages: bucket)
    }

    /// 历史全量/搜索窗口：服务端段整体替换，本地未发出的保留。
    private func replaceServerMessages(topicId: Int, with server: [RelayMessage]) {
        let bucket = buckets[topicId] ?? []
        let serverClientIds = Set(server.compactMap { $0.clientId })
        let locals = bucket.filter {
            $0.isLocalOnly && !serverClientIds.contains($0.clientId ?? "")
        }
        var normalized = server
        for index in normalized.indices where normalized[index].topicId <= 0 {
            normalized[index].topicId = topicId
        }
        var serverMessages = normalized.sorted { $0.id < $1.id }
        if serverMessages.count > AppState.maxCachedMessages {
            serverMessages = Array(serverMessages.suffix(AppState.maxCachedMessages))
        }
        setBucket(topicId: topicId,
                  messages: serverMessages + locals.sorted { $0.createdAt < $1.createdAt })
    }

    /// 后台提醒开着且 App 不在前台时，新到的 Muse 消息弹本地通知。
    /// 只认以前没见过的服务端 id，历史补拉/状态同步不弹。
    private func notifyIfBackgrounded(_ incoming: [RelayMessage], topicId: Int) {
        guard backgroundReminderEnabled,
              UIApplication.shared.applicationState != .active else { return }
        let knownIds = Set((buckets[topicId] ?? [])
            .filter { !$0.isLocalOnly }.map { $0.id })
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
            BackgroundReminder.shared.notify(messageId: message.id, summary: summary, topicName: topicName(for: topicId))
        }
    }

    private static func cacheKey(topicId: Int) -> String {
        "cachedMessagesV2-topic-\(topicId)"
    }

    private func saveCache(topicId: Int, serverMessages: [RelayMessage]) {
        if let data = try? JSONEncoder().encode(serverMessages) {
            UserDefaults.standard.set(data, forKey: AppState.cacheKey(topicId: topicId))
        }
    }

    private static func loadCache(topicId: Int) -> [RelayMessage] {
        if let data = UserDefaults.standard.data(forKey: cacheKey(topicId: topicId)),
           let decoded = try? JSONDecoder().decode([RelayMessage].self, from: data) {
            return decoded
        }
        // 迁移：v1.0.13 的单话题缓存就是主对话历史。
        if topicId == 1,
           let data = UserDefaults.standard.data(forKey: legacyCacheKey),
           let decoded = try? JSONDecoder().decode([RelayMessage].self, from: data) {
            return decoded.map { message in
                var copy = message
                if copy.topicId <= 0 { copy.topicId = 1 }
                return copy
            }
        }
        return []
    }

    private static func clearCache(topicId: Int) {
        UserDefaults.standard.removeObject(forKey: cacheKey(topicId: topicId))
        if topicId == 1 {
            UserDefaults.standard.removeObject(forKey: legacyCacheKey)
        }
    }

    private static func clearAllCaches() {
        for key in UserDefaults.standard.dictionaryRepresentation().keys
        where key.hasPrefix("cachedMessagesV2-topic-") || key == legacyCacheKey {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
}
