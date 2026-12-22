import Foundation
import SwiftUI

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

    private var deviceToken: String?
    private var pollTask: Task<Void, Never>?
    private var pollGeneration = 0
    private var nextTempId = -1
    private var didBootstrap = false

    private static let relayURLKey = "relayBaseURL"
    private static let cacheKey = "cachedMessagesV1"
    private static let maxCachedMessages = 200

    init() {
        let savedURL = UserDefaults.standard.string(forKey: AppState.relayURLKey)
        relayBaseURL = savedURL ?? RelayClient.defaultBaseURL
        deviceToken = KeychainStore.loadToken()
        isPaired = deviceToken != nil
        messages = AppState.loadCache()
    }

    private var client: RelayClient { RelayClient(baseURLString: relayBaseURL) }

    // MARK: - 生命周期

    func bootstrap() async {
        guard !didBootstrap else { return }
        didBootstrap = true
        guard isPaired else { return }
        await startChatSession()
    }

    func handleForeground() {
        guard isPaired else { return }
        Task { await startChatSession() }
    }

    func handleBackground() {
        pollGeneration += 1
        pollTask?.cancel()
        pollTask = nil
        if isPaired { connectionState = .disconnected }
    }

    /// 打开 App / 回前台 / 配对成功后：心跳 + 拉历史 + 开始长轮询。
    private func startChatSession() async {
        guard let token = deviceToken else { return }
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
        Task { await startChatSession() }
    }

    func unbind() {
        pollGeneration += 1
        pollTask?.cancel()
        pollTask = nil
        KeychainStore.deleteToken()
        deviceToken = nil
        isPaired = false
        messages = []
        connectionState = .disconnected
        UserDefaults.standard.removeObject(forKey: AppState.cacheKey)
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
                    merge(result.messages)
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

    // MARK: - 发送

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

    func retry(message: RelayMessage) {
        guard message.isLocalOnly, message.status == "failed" else { return }
        if let index = messages.firstIndex(where: { $0.id == message.id }) {
            messages[index].status = "sending"
        }
        Task { await deliver(message) }
    }

    private func deliver(_ temp: RelayMessage) async {
        guard let token = deviceToken, let clientId = temp.clientId else { return }
        do {
            let saved = try await client.sendMessage(token: token, clientId: clientId, text: temp.text)
            merge([saved])
            connectionState = .connected
        } catch let error as RelayError where error.isUnauthorized {
            handleUnauthorized()
        } catch {
            if let index = messages.firstIndex(where: { $0.clientId == clientId && $0.isLocalOnly }) {
                messages[index].status = "failed"
            }
            connectionState = .disconnected
        }
    }

    // MARK: - 合并与缓存

    /// 按服务端 id 合并；乐观消息按 client_id 被服务端版本替换，去重。
    private func merge(_ incoming: [RelayMessage]) {
        guard !incoming.isEmpty else { return }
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
