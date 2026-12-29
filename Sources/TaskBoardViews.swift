import SwiftUI

// 任务看板 + 实时干活状态（v1.0.21，dong 选的 1B+2A+2B）：
// - 1B 独立看板页：进行中 / 等你确认 / 已完成三组任务卡，点卡跳到对应话题。
// - 2A 话题列表状态行：每个话题显示干活中/等你确认/干完了/空闲 + 一句详情。
// - 2B 聊天页顶部状态条：当前话题在干活/等确认/刚干完时出现，点按开看板。
// 状态由中继计算（进行中任务 > 待处理消息 > 等确认任务 > 刚完成 > 空闲），
// App 只呈现，不自己猜。看板页/话题页打开期间每 5 秒自动刷新。

/// 话题干活状态的呈现（颜色/文案），话题行与状态条共用。
struct WorkPresentation {
    var state: String          // doing / waiting / done / idle
    var color: Color
    var label: String          // 状态行短文案：干活中/等你确认/干完了/空闲
    var barTitle: String       // 状态条标题
    var detail: String

    init(topic: RelayTopic?) {
        state = topic?.workState ?? "idle"
        detail = (topic?.workDetail ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        switch state {
        case "doing":
            color = .brandOrange
            label = "干活中"
            barTitle = "Muse 正在干活"
        case "waiting":
            color = Color(red: 1.0, green: 0.80, blue: 0.25)
            label = "等你确认"
            barTitle = "等你确认"
        case "done":
            color = Color(red: 0.35, green: 0.90, blue: 0.55)
            label = "干完了"
            barTitle = "干完了，等你验证"
        default:
            state = "idle"
            color = .white.opacity(0.45)
            label = "空闲"
            barTitle = ""
        }
    }

    var isActive: Bool { state != "idle" }

    /// 状态行文案：「干活中 · 正在打包 R156…」/「空闲」。
    var lineText: String {
        detail.isEmpty ? label : "\(label) · \(detail)"
    }
}

func elapsedText(since timestamp: Double?) -> String? {
    guard let timestamp = timestamp else { return nil }
    let seconds = Date().timeIntervalSince1970 - timestamp
    guard seconds >= 60 else { return "刚开始" }
    let minutes = Int(seconds / 60)
    if minutes < 60 { return "已用 \(minutes) 分钟" }
    return "已用 \(minutes / 60) 小时 \(minutes % 60) 分钟"
}

// MARK: - 2B 聊天页顶部状态条

struct WorkStatusBar: View {
    var topic: RelayTopic?
    /// 用量快照（v1.0.26，dong 定的位置 2）：合并进顶上任务卡下一行；
    /// 空闲时任务行消失，只留一条小用量条，随时能看。
    var usage: UsageInfo? = nil
    var onTap: () -> Void

    var body: some View {
        let work = WorkPresentation(topic: topic)
        if work.isActive {
            Button(action: onTap) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 10) {
                        Circle()
                            .fill(work.color)
                            .frame(width: 12, height: 12)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(work.barTitle)
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(.white)
                                .lineLimit(1)
                            Text(detailText(work))
                                .font(.caption)
                                .foregroundColor(.white.opacity(0.65))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        if work.state == "doing" {
                            ProgressView()
                                .progressViewStyle(
                                    CircularProgressViewStyle(tint: .brandPink))
                                .scaleEffect(0.8)
                        } else {
                            Image(systemName: work.state == "done"
                                  ? "checkmark.circle.fill" : "hand.raised.fill")
                                .font(.system(size: 16))
                                .foregroundColor(work.color)
                        }
                    }
                    if let usage = usage {
                        Divider().background(Color.white.opacity(0.15))
                        usageLine(usage)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    GlassShape(cornerRadius: 18)
                        .fill(work.color.opacity(0.14)))
                .overlay(
                    GlassShape(cornerRadius: 18)
                        .strokeBorder(work.color.opacity(0.75), lineWidth: 1))
                .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .accessibilityLabel("\(work.barTitle)，\(work.detail)，点按打开任务看板")
        } else if let usage = usage {
            usageLine(usage)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .glass(cornerRadius: 18)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
                .accessibilityLabel("用量，\(usage.compactText)")
        }
    }

    private func usageLine(_ usage: UsageInfo) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "chart.bar.fill")
                    .font(.system(size: 11))
                    .foregroundColor(.brandPink)
                Text(usage.compactText)
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.white.opacity(0.9))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.15))
                    Capsule()
                        .fill(Theme.brandGradient)
                        .frame(width: max(6, geo.size.width * usage.weeklyFraction))
                }
            }
            .frame(height: 5)
        }
    }

    private func detailText(_ work: WorkPresentation) -> String {
        var parts: [String] = []
        if !work.detail.isEmpty { parts.append(work.detail) }
        if work.state == "doing", let elapsed = elapsedText(since: topic?.workSince) {
            parts.append(elapsed)
        }
        return parts.isEmpty ? "点按看任务看板" : parts.joined(separator: " · ")
    }
}

// MARK: - 1B 独立任务看板页

struct TaskBoardView: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.presentationMode) private var presentationMode
    @State private var showCleanupConfirm = false
    @State private var isCleaning = false
    @State private var cleanupMessage: String?
    // 左滑删除：滑开只露出红色「删除」按钮，点按才真删，误滑不删。
    @State private var revealedTaskId: Int?
    @State private var dragTaskId: Int?
    @State private var dragOffset: CGFloat = 0
    @State private var dragBaseOffset: CGFloat = 0
    @State private var dragIgnoredTaskId: Int?
    @State private var deletingTaskId: Int?
    @State private var deleteError: String?
    // v1.0.25 修左滑仍弹回：simultaneousGesture 拖动松手后，卡片 Button
    // 的点按还会触发一次，刚滑开就被「点卡片收回」关掉。拖动结束后的
    // 短时间内忽略这张卡的点按，真正的点按（无拖动）不受影响。
    @State private var suppressTapTaskId: Int?
    @State private var suppressTapUntil: Date = .distantPast
    // v1.0.27 修刷新按钮点了像没用：以前点了确实拉数据，但无任何反馈，
    // 数据没变时看着像没点上。现在转圈+禁用+显示刷新时间，点按区域加大。
    @State private var isRefreshing = false
    @State private var lastRefreshedAt: Date?

    var body: some View {
        NavigationView {
            ZStack {
                GlowBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        if state.tasks.isEmpty {
                            emptyState
                        } else {
                            section(status: "doing", title: "进行中",
                                    color: .brandOrange)
                            section(status: "waiting", title: "等你确认",
                                    color: Color(red: 1.0, green: 0.80, blue: 0.25))
                            section(status: "done", title: "已完成",
                                    color: Color(red: 0.35, green: 0.90, blue: 0.55))
                            if state.doneTaskCount > 0 {
                                cleanupButton
                            }
                        }
                        Text(footerText)
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.5))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(18)
                }
            }
            .background(Color.pageBase.ignoresSafeArea())
            .navigationTitle("任务")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        runManualRefresh()
                    } label: {
                        if isRefreshing {
                            ProgressView()
                                .progressViewStyle(
                                    CircularProgressViewStyle(tint: .brandPink))
                                .frame(width: 44, height: 44)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundColor(.brandPink)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                    }
                    .disabled(isRefreshing)
                    .accessibilityLabel(isRefreshing ? "正在刷新任务" : "刷新任务")
                }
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
        .alert(isPresented: $showCleanupConfirm) {
            Alert(
                title: Text("清理已完成卡片？"),
                message: Text("将清理 \(state.doneTaskCount) 张已完成卡片，进行中和等你确认的不会动。清理后不可恢复。"),
                primaryButton: .destructive(Text("清理")) {
                    runCleanup()
                },
                secondaryButton: .cancel(Text("取消")))
        }
        .alert(item: cleanupMessageBinding) { message in
            Alert(title: Text("清理已完成"),
                  message: Text(message.text),
                  dismissButton: .default(Text("好")))
        }
        .alert(item: deleteErrorBinding) { message in
            Alert(title: Text("删除失败"),
                  message: Text(message.text),
                  dismissButton: .default(Text("好")))
        }
        .onAppear {
            state.log("task_board_open", "doing=\(state.doingTaskCount)")
        }
        .task {
            // 打开期间每 5 秒自动刷新，不用下拉。
            while !Task.isCancelled {
                await state.refreshWorkState()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    private var footerText: String {
        var text = "我干长活时会自动上看板，进度实时更新；点任务卡跳到对应话题，往左滑可以删除单张卡。"
        if isRefreshing {
            text += " 正在刷新…"
        } else if let at = lastRefreshedAt {
            let formatter = DateFormatter()
            formatter.dateFormat = "HH:mm:ss"
            text += " 已刷新 \(formatter.string(from: at))。"
        }
        return text
    }

    private func runManualRefresh() {
        guard !isRefreshing else { return }
        isRefreshing = true
        state.log("task_board_refresh_tap", "doing=\(state.doingTaskCount)")
        Task {
            await state.refreshWorkState()
            lastRefreshedAt = Date()
            isRefreshing = false
            state.log("task_board_refresh_done",
                      "tasks=\(state.tasks.count) doing=\(state.doingTaskCount)")
        }
    }

    private struct CleanupMessage: Identifiable {
        var id: String { text }
        var text: String
    }

    private var cleanupMessageBinding: Binding<CleanupMessage?> {
        Binding(
            get: { cleanupMessage.map { CleanupMessage(text: $0) } },
            set: { cleanupMessage = $0?.text })
    }

    private var deleteErrorBinding: Binding<CleanupMessage?> {
        Binding(
            get: { deleteError.map { CleanupMessage(text: $0) } },
            set: { deleteError = $0?.text })
    }

    private var cleanupButton: some View {
        Button {
            showCleanupConfirm = true
        } label: {
            HStack(spacing: 8) {
                if isCleaning {
                    ProgressView()
                        .progressViewStyle(
                            CircularProgressViewStyle(tint: .brandPink))
                        .scaleEffect(0.8)
                } else {
                    Image(systemName: "trash")
                }
                Text(isCleaning ? "正在清理…" : "清理已完成（\(state.doneTaskCount) 张）")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundColor(.brandPink)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 12)
            .glass(cornerRadius: 18)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(isCleaning)
        .accessibilityLabel("清理已完成卡片，共 \(state.doneTaskCount) 张")
    }

    private func runCleanup() {
        guard !isCleaning else { return }
        isCleaning = true
        Task {
            do {
                let deleted = try await state.cleanupDoneTasks()
                cleanupMessage = "已清理 \(deleted) 张已完成卡片。"
            } catch {
                cleanupMessage = "清理失败，请检查网络后重试。\(error.localizedDescription)"
            }
            isCleaning = false
        }
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("现在没有任务")
                .font(.headline)
                .foregroundColor(.white)
            Text("给我派个长活（打包、查日志、做新功能），任务卡会出现在这里，做到哪一步一眼能看清。")
                .font(.footnote)
                .foregroundColor(.white.opacity(0.65))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glass(cornerRadius: 20)
    }

    @ViewBuilder
    private func section(status: String, title: String, color: Color) -> some View {
        let items = state.tasks(withStatus: status)
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.headline)
                        .foregroundColor(color)
                    Text("\(items.count)")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.white.opacity(0.6))
                }
                ForEach(items) { task in
                    swipeableCard(task, color: color)
                }
            }
        }
    }

    /// 左滑露出红色「删除」：横滑为主才动卡片，竖滑照常滚列表；
    /// 滑过一小段（24pt）松手就停在露出状态，点「删除」才真删，
    /// 点卡片或往右滑收回。长按也有「删除」兜底。
    /// v1.0.24 降过停住门槛但真机仍弹回（视频实证）：真根源是松手后
    /// Button 点按补触发，把刚滑开的卡关回去，v1.0.25 用 suppressTap 拦。
    private func swipeableCard(_ task: RelayTask, color: Color) -> some View {
        let revealWidth: CGFloat = 88
        let isRevealed = revealedTaskId == task.id
        let offset: CGFloat = dragTaskId == task.id
            ? dragOffset : (isRevealed ? -revealWidth : 0)
        return ZStack(alignment: .trailing) {
            Button {
                runDelete(task)
            } label: {
                VStack(spacing: 4) {
                    if deletingTaskId == task.id {
                        ProgressView()
                            .progressViewStyle(
                                CircularProgressViewStyle(tint: .white))
                            .scaleEffect(0.8)
                    } else {
                        Image(systemName: "trash")
                            .font(.system(size: 17))
                    }
                    Text("删除")
                        .font(.caption.weight(.semibold))
                }
                .foregroundColor(.white)
                .frame(width: 76)
                .frame(maxHeight: .infinity)
                .background(
                    GlassShape(cornerRadius: 20)
                        .fill(Color.red.opacity(0.85)))
                .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())
            .disabled(deletingTaskId != nil)
            .accessibilityLabel("删除任务卡：\(task.title)")
            taskCard(task, color: color)
                .offset(x: offset)
                // 拖动中不带动画跟手，松手吸附才动画，避免滞后感。
                .animation(dragTaskId == task.id
                           ? nil : .easeOut(duration: 0.18), value: offset)
                .contextMenu {
                    Button(role: .destructive) {
                        runDelete(task)
                    } label: {
                        Label("删除这张卡", systemImage: "trash")
                    }
                }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 8)
                        .onChanged { value in
                            let dx = value.translation.width
                            let dy = value.translation.height
                            if dragTaskId != task.id {
                                // 起步方向定性：竖滑为主整段不抢，列表照常滚动。
                                guard dragIgnoredTaskId != task.id else { return }
                                if abs(dy) > abs(dx) {
                                    dragIgnoredTaskId = task.id
                                    return
                                }
                                dragTaskId = task.id
                                // 点按可能先于 onEnded 补触发，拖动一开始
                                // 就先拦，松手后再续 0.6 秒（见 onEnded）。
                                suppressTapTaskId = task.id
                                suppressTapUntil =
                                    Date().addingTimeInterval(2)
                                dragBaseOffset = isRevealed ? -revealWidth : 0
                                if revealedTaskId != task.id {
                                    revealedTaskId = nil
                                }
                            }
                            dragOffset = min(0, max(-revealWidth,
                                                    dragBaseOffset + dx))
                        }
                        .onEnded { value in
                            dragIgnoredTaskId = nil
                            guard dragTaskId == task.id else { return }
                            // 用松手位置+惯性判定，不读可能滞后的状态值；
                            // 滑过 24pt 或带左滑惯性就停住露出。
                            let final = dragBaseOffset
                                + value.predictedEndTranslation.width
                            let moved = dragBaseOffset + value.translation.width
                            let shouldReveal = final < -24 || moved < -24
                            revealedTaskId = shouldReveal ? task.id : nil
                            // 拦住松手后补触发的 Button 点按（见上）。
                            suppressTapTaskId = task.id
                            suppressTapUntil =
                                Date().addingTimeInterval(0.6)
                            state.log("task_swipe_end",
                                      "task=\(task.id) moved=\(Int(moved)) reveal=\(shouldReveal)")
                            dragTaskId = nil
                            dragOffset = 0
                            dragBaseOffset = 0
                        })
        }
        .clipped()
    }

    private func runDelete(_ task: RelayTask) {
        guard deletingTaskId == nil else { return }
        deletingTaskId = task.id
        Task {
            do {
                try await state.deleteTask(id: task.id)
                if revealedTaskId == task.id { revealedTaskId = nil }
            } catch {
                deleteError = "请检查网络后重试。\(error.localizedDescription)"
            }
            deletingTaskId = nil
        }
    }

    private func taskCard(_ task: RelayTask, color: Color) -> some View {
        // 不用 Button：Button 在 simultaneousGesture 拖动松手后还会补触发
        // 一次点按，把刚滑开的卡关回去（v1.0.24 真机视频）。改普通视图
        // 加 onTapGesture，手指移动过就不是点按、不会误触发；再加
        // suppressTap 双保险。长按删除走 contextMenu，不受影响。
        HStack(spacing: 12) {
                Circle()
                    .fill(color)
                    .frame(width: 14, height: 14)
                VStack(alignment: .leading, spacing: 3) {
                    Text(task.title)
                        .font(.headline)
                        .foregroundColor(.white)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(subtitle(for: task))
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.6))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(task.statusLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundColor(color)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .overlay(Capsule().strokeBorder(color.opacity(0.8), lineWidth: 1))
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glass(cornerRadius: 20)
        .contentShape(Rectangle())
        .onTapGesture {
            if suppressTapTaskId == task.id,
               Date() < suppressTapUntil {
                // 左滑松手补触发的点按，不是真点按，忽略。
                suppressTapTaskId = nil
                return
            }
            if revealedTaskId == task.id {
                // 已滑开时点卡片先收回，不跳话题，防误触。
                revealedTaskId = nil
                return
            }
            state.switchTopic(to: task.topicId)
            presentationMode.wrappedValue.dismiss()
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("任务卡：\(task.title)")
    }

    private func subtitle(for task: RelayTask) -> String {
        var parts = [state.topicName(for: task.topicId)]
        let detail = task.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        if !detail.isEmpty { parts.append(detail) }
        parts.append(TopicsView.timeText(task.updatedAt))
        return parts.joined(separator: " · ")
    }
}
