import SwiftUI
import UIKit

// 状态页（v1.0.14）：一屏毛玻璃卡片看中继连接、附件占用、
// CatFlix 日志域名、Agent2API 域名是否可达。
// 进入自动刷新 + 刷新按钮 + 可选 15 秒自动刷新；单项超时 5 秒不卡界面；
// 失败显示明确原因（超时/HTTP 码/网络错误）；不显示任何令牌。

struct StatusView: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.presentationMode) private var presentationMode

    @State private var relayResult: ProbeResult<DeviceStatus> = .loading
    @State private var storageResult: ProbeResult<DeviceStorage> = .loading
    @State private var logDomainResult: ProbeResult<DomainProbe> = .loading
    @State private var apiDomainResult: ProbeResult<DomainProbe> = .loading
    @State private var isRefreshing = false
    @State private var autoRefresh = true
    @State private var lastRefreshedAt: Date?
    @State private var cleanupConfirm: CleanupConfirm?
    @State private var isCleaning = false
    @State private var cleanupMessage: String?

    private let refreshTimer = Timer.publish(every: 15, on: .main, in: .common)
        .autoconnect()

    /// 清理确认框种类：30 天前 / 全部（主动清理）。
    enum CleanupConfirm: Identifiable {
        case old
        case all
        var id: String { self == .old ? "old" : "all" }
    }

    enum ProbeResult<Value> {
        case loading
        case ok(Value)
        case failed(String)
    }

    struct DomainProbe {
        var statusCode: Int
        var milliseconds: Int
    }

    var body: some View {
        NavigationView {
            ZStack {
                GlowBackground()
                ScrollView {
                    VStack(spacing: 16) {
                        relayCard
                        storageCard
                        domainCard(
                            title: "CatFlix 日志域名",
                            detail: "logs.susu888.us.ci",
                            result: logDomainResult)
                        domainCard(
                            title: "Agent2API 域名",
                            detail: "api.susuoo.eu.org",
                            result: apiDomainResult)
                        refreshCard
                    }
                    .frame(maxWidth: .infinity)
                    .padding(18)
                }
            }
            .background(Color.pageBase.ignoresSafeArea())
            .navigationTitle("状态")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("完成") {
                        presentationMode.wrappedValue.dismiss()
                    }
                    .foregroundColor(.brandPink)
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .preferredColorScheme(.dark)
        .task { await refresh() }
        .onReceive(refreshTimer) { _ in
            if autoRefresh {
                Task { await refresh() }
            }
        }
        .alert(item: $cleanupConfirm) { kind in
            Alert(
                title: Text(kind == .old
                    ? "清理 30 天前附件？" : "主动清理全部附件？"),
                message: Text(cleanupConfirmText(kind)),
                primaryButton: .destructive(Text("清理")) {
                    runCleanup(kind)
                },
                secondaryButton: .cancel(Text("取消")))
        }
    }

    // MARK: - 中继连接

    private var relayCard: some View {
        card(title: "中继连接", systemImage: "antenna.radiowaves.left.and.right") {
            switch relayResult {
            case .loading:
                loadingRow("正在查中继状态…")
            case .failed(let reason):
                failureRow(reason)
            case .ok(let status):
                statusRow("连接", value: "已连接", color: .green)
                statusRow("待处理消息", value: "\(status.pending) 条")
                statusRow("处理中", value: "\(status.processing) 条")
                statusRow("最近心跳", value: heartbeatText(status))
                statusRow("服务器时间", value: serverTimeText(status))
            }
        }
    }

    private func heartbeatText(_ status: DeviceStatus) -> String {
        guard let heartbeat = status.lastHeartbeatAt else {
            return "暂无记录"
        }
        let seconds = max(0, Int(status.serverTime - heartbeat))
        if seconds < 60 { return "刚刚（\(seconds) 秒前）" }
        if seconds < 3600 { return "\(seconds / 60) 分钟前" }
        if seconds < 86400 { return "\(seconds / 3600) 小时前" }
        return "\(seconds / 86400) 天前"
    }

    private func serverTimeText(_ status: DeviceStatus) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let serverDate = Date(timeIntervalSince1970: status.serverTime)
        let diff = Int(status.serverTime - Date().timeIntervalSince1970)
        if abs(diff) <= 5 {
            return "\(formatter.string(from: serverDate))（与本机一致）"
        }
        return "\(formatter.string(from: serverDate))（与本机差 \(abs(diff)) 秒）"
    }

    // MARK: - 附件占用

    private var storageCard: some View {
        card(title: "附件占用", systemImage: "externaldrive.fill") {
            switch storageResult {
            case .loading:
                loadingRow("正在统计 VPS 附件…")
            case .failed(let reason):
                failureRow(reason)
            case .ok(let storage):
                statusRow(
                    "全部附件",
                    value: "\(RelayAttachment.formatBytes(storage.totalBytes))"
                        + " · \(storage.attachmentCount) 个")
                statusRow(
                    "30 天前附件",
                    value: "\(RelayAttachment.formatBytes(storage.oldBytes))"
                        + " · \(storage.oldCount) 个")
                if let cleanupMessage = cleanupMessage {
                    Text(cleanupMessage)
                        .font(.caption)
                        .foregroundColor(.green)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if storage.oldCount > 0 {
                    Button(isCleaning ? "清理中…" : "清理 30 天前附件") {
                        cleanupConfirm = .old
                    }
                    .font(.headline)
                    .foregroundColor(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(Theme.brandGradient))
                    .disabled(isCleaning)
                } else {
                    Text("没有 30 天前的附件。")
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.55))
                }
                if storage.attachmentCount > 0 {
                    Button(isCleaning ? "清理中…" : "主动清理全部附件") {
                        cleanupConfirm = .all
                    }
                    .font(.headline)
                    .foregroundColor(.red)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(
                        Capsule().stroke(Color.red.opacity(0.7), lineWidth: 1))
                    .disabled(isCleaning)
                }
                Text("经常发图片/文件会占 VPS 空间。清理只删 VPS 上的附件文件，消息文字保留，被清理的附件在聊天里显示「附件已清理」。「主动清理全部」不用等满 30 天，刚发的附件也会删。")
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.55))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func cleanupConfirmText(_ kind: CleanupConfirm) -> String {
        if case .ok(let storage) = storageResult {
            if kind == .old {
                return "将删除 \(storage.oldCount) 个 30 天前的附件文件，"
                    + "释放约 \(RelayAttachment.formatBytes(storage.oldBytes))。"
                    + "消息文字保留，附件删了不能恢复。"
            }
            return "将删除全部 \(storage.attachmentCount) 个附件文件，"
                + "释放约 \(RelayAttachment.formatBytes(storage.totalBytes))，"
                + "包括刚发的、还没处理完的附件。"
                + "消息文字保留，附件删了不能恢复。"
        }
        return kind == .old
            ? "将删除 30 天前的附件文件，消息文字保留，附件删了不能恢复。"
            : "将删除全部附件文件，包括刚发的。消息文字保留，附件删了不能恢复。"
    }

    private func runCleanup(_ kind: CleanupConfirm) {
        guard !isCleaning else { return }
        isCleaning = true
        cleanupMessage = nil
        Task {
            do {
                let result: StorageCleanupResult
                if kind == .old {
                    result = try await state.cleanupOldAttachments()
                } else {
                    result = try await state.cleanupAllAttachments()
                }
                cleanupMessage = "已清理 \(result.deletedCount) 个附件，"
                    + "释放 \(RelayAttachment.formatBytes(result.freedBytes))。"
                // 成功后刷新统计（顺带把整页状态刷一遍）。
                await refresh()
            } catch {
                cleanupMessage = nil
                storageResult = .failed(
                    "清理失败：\(Self.reasonText(for: error))")
            }
            isCleaning = false
        }
    }

    // MARK: - 域名可达

    private func domainCard(
        title: String, detail: String, result: ProbeResult<DomainProbe>
    ) -> some View {
        card(title: title, systemImage: "globe") {
            Text(detail)
                .font(.caption)
                .foregroundColor(.white.opacity(0.55))
                .lineLimit(1)
            switch result {
            case .loading:
                loadingRow("正在探测…")
            case .failed(let reason):
                failureRow(reason)
            case .ok(let probe):
                statusRow(
                    "可达",
                    value: "HTTP \(probe.statusCode) · \(probe.milliseconds) ms",
                    color: .green)
            }
        }
    }

    // MARK: - 刷新

    private var refreshCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Button {
                    Task { await refresh() }
                } label: {
                    HStack(spacing: 6) {
                        if isRefreshing {
                            ProgressView()
                                .progressViewStyle(
                                    CircularProgressViewStyle(tint: .white))
                                .scaleEffect(0.8)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                        Text(isRefreshing ? "刷新中…" : "立即刷新")
                            .font(.headline)
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(Theme.brandGradient))
                }
                .disabled(isRefreshing)
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Toggle("", isOn: $autoRefresh)
                        .labelsHidden()
                        .tint(.brandPink)
                    Text("15 秒自动刷新")
                        .font(.caption2)
                        .foregroundColor(.white.opacity(0.55))
                }
            }
            if let lastRefreshedAt = lastRefreshedAt {
                Text("上次刷新 \(timeText(lastRefreshedAt))")
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.5))
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glass(cornerRadius: 22)
    }

    private func timeText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: date)
    }

    /// 四项并行探测，任一项慢/失败不拖住其他项。
    private func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        async let relay = fetchRelay()
        async let storage = fetchStorage()
        async let logDomain = Self.probeDomain(
            urlString: "https://logs.susu888.us.ci/health")
        async let apiDomain = Self.probeDomain(
            urlString: "https://api.susuoo.eu.org/")
        relayResult = await relay
        storageResult = await storage
        logDomainResult = await logDomain
        apiDomainResult = await apiDomain
        lastRefreshedAt = Date()
        isRefreshing = false
    }

    private func fetchRelay() async -> ProbeResult<DeviceStatus> {
        do {
            return .ok(try await state.fetchDeviceStatus())
        } catch {
            return .failed(Self.reasonText(for: error))
        }
    }

    private func fetchStorage() async -> ProbeResult<DeviceStorage> {
        do {
            return .ok(try await state.fetchDeviceStorage())
        } catch {
            return .failed(Self.reasonText(for: error))
        }
    }

    /// 域名探测：5 秒超时、不跟随跳转（302 也算可达，显示真实状态码）。
    private static func probeDomain(
        urlString: String
    ) async -> ProbeResult<DomainProbe> {
        guard let url = URL(string: urlString) else {
            return .failed("地址不正确")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 5
        let delegate = NoRedirectDelegate()
        let session = URLSession(
            configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        let started = Date()
        do {
            let (_, response) = try await session.data(for: request)
            session.finishTasksAndInvalidate()
            guard let http = response as? HTTPURLResponse else {
                return .failed("没有收到 HTTP 响应")
            }
            let milliseconds = Int(Date().timeIntervalSince(started) * 1000)
            // 2xx/3xx 都算可达（Agent2API 根路径 302 跳登录页是正常的）；
            // 4xx/5xx 说明域名通但服务有问题，明确标出来。
            if (200..<400).contains(http.statusCode) {
                return .ok(DomainProbe(
                    statusCode: http.statusCode, milliseconds: milliseconds))
            }
            return .failed("HTTP \(http.statusCode)（域名通，服务返回错误）")
        } catch {
            session.finishTasksAndInvalidate()
            return .failed(reasonText(for: error))
        }
    }

    /// 失败原因说人话：超时 / HTTP 码 / 网络错误。
    static func reasonText(for error: Error) -> String {
        if let relayError = error as? RelayError {
            switch relayError {
            case .http(let status, let message):
                return message.isEmpty
                    ? "中继返回 HTTP \(status)"
                    : "中继返回 HTTP \(status)：\(message)"
            case .network(let detail):
                return detail
            case .badBaseURL:
                return "中继地址不正确"
            case .decode:
                return "中继返回的数据看不懂"
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut:
                return "超时（5 秒没响应）"
            case .notConnectedToInternet:
                return "网络错误：没有网络连接"
            case .cannotFindHost, .dnsLookupFailed:
                return "网络错误：域名解析失败"
            case .cannotConnectToHost:
                return "网络错误：连不上服务器"
            case .secureConnectionFailed,
                 .serverCertificateUntrusted,
                 .serverCertificateHasBadDate,
                 .serverCertificateNotYetValid:
                return "网络错误：证书校验失败"
            default:
                return "网络错误：\(urlError.localizedDescription)"
            }
        }
        return (error as? LocalizedError)?.errorDescription
            ?? error.localizedDescription
    }

    // MARK: - 卡片组件

    private func card<Content: View>(
        title: String, systemImage: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .foregroundColor(.brandPink)
                Text(title)
                    .font(.headline)
                    .foregroundColor(.white)
                    .lineLimit(1)
            }
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glass(cornerRadius: 22)
    }

    private func statusRow(
        _ label: String, value: String, color: Color = .white
    ) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(label)
                .font(.subheadline)
                .foregroundColor(.white.opacity(0.65))
                .lineLimit(1)
            Spacer(minLength: 12)
            Text(value)
                .font(.subheadline)
                .foregroundColor(color.opacity(0.95))
                .multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func loadingRow(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView()
                .progressViewStyle(CircularProgressViewStyle(tint: .white))
                .scaleEffect(0.85)
            Text(text)
                .font(.footnote)
                .foregroundColor(.white.opacity(0.7))
        }
    }

    private func failureRow(_ reason: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
                .font(.footnote)
            Text(reason)
                .font(.footnote)
                .foregroundColor(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// 不跟随重定向：拿到 302 本身就算可达，不必追到跳转目标。
private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
