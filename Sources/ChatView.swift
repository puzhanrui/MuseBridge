import SwiftUI
import UIKit

struct ChatView: View {
    @EnvironmentObject private var state: AppState

    @State private var draft = ""
    @State private var draftHeight: CGFloat = 36
    /// 已选但还没发的附件（最多 4 个）：先放进输入区预览，可配文字说明再一起发，
    /// 可继续点 ＋ 追加，不会覆盖已选的（v1.0.9 真机反馈：再加一张前一张没了）。
    @State private var pendingAttachments: [PendingAttachment] = []
    @State private var showAttachMenu = false
    @State private var activeSheet: ActiveSheet?
    // 输入框是 UITextView 桥接，用普通 Bool 驱动 become/resignFirstResponder，
    // 不能用 @FocusState：它的 Binding 类型与 GrowingTextView 的 Binding<Bool> 不兼容。
    @State private var inputFocused = false
    /// 顶部提示（如「已复制」）自动关闭的计时任务；新提示进来先取消旧的重新计时。
    @State private var noticeDismissWork: DispatchWorkItem?
    @StateObject private var voice = VoiceInputController()
    /// 录音开始前输入框已有的文字，识别结果接在它后面。
    @State private var voiceBaseDraft = ""
    // 「我的提问」右侧定位（v1.0.16）：圆点轨滑动预览、抽屉开关、当前可见消息。
    @State private var showQuestionDrawer = false
    @State private var scrubbingQuestionId: Int?
    /// 当前所在提问（圆点轨高亮）。只在跨过提问边界时才赋值刷新界面。
    @State private var currentQuestionIdState: Int?
    /// 可见消息集合放在引用盒子里：滚动时每条消息出现/消失都改它，
    /// 若放 @State 会让整个聊天页每滑一条就重绘一遍，就是翻动卡顿的主因
    /// （v1.0.17 真机反馈）。盒子本身不触发刷新，只有当前提问变了才刷新。
    private let visibleBox = VisibleMessageBox()

    /// 当前话题里 dong 提过的问题（只算 dong 的消息），按时间从上到下。
    private var myQuestions: [MyQuestion] {
        state.messages.filter { $0.isUser }.map { MyQuestion(message: $0) }
    }

    /// 当前屏幕所在问题：可见消息中最靠下那条之前（含它）的最后一个提问。
    /// 单趟扫描，不建字典；只在消息出现/消失时算，算完仅当结果变化才刷新界面。
    private func refreshCurrentQuestion() {
        var maxVisibleIndex = -1
        var current: Int?
        var lastQuestion: Int?
        for (index, message) in state.messages.enumerated() {
            if visibleBox.ids.contains(message.id) { maxVisibleIndex = index }
            if message.isUser { lastQuestion = message.id }
            if message.isUser && index <= maxVisibleIndex { current = message.id }
        }
        // 上面一趟里提问可能在可见区上方还没被 maxVisibleIndex 覆盖到，
        // 再补一趟确认（消息量不大，比整页重绘便宜得多）。
        if maxVisibleIndex >= 0 {
            current = nil
            for (index, message) in state.messages.enumerated() {
                if index > maxVisibleIndex { break }
                if message.isUser { current = message.id }
            }
            if current == nil { current = lastQuestion }
        } else {
            current = lastQuestion
        }
        if currentQuestionIdState != current {
            currentQuestionIdState = current
        }
    }

    /// 定位到某个提问：复用搜索定位的高亮滚动（高亮几秒自动消退）。
    private func locateQuestion(_ question: MyQuestion, source: String) {
        state.log("question_locate", source)
        showQuestionDrawer = false
        scrubbingQuestionId = nil
        // 同一条重复定位时先清再设，保证 onChange 再次触发滚动。
        state.highlightMessageId = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            state.highlightMessageId = question.id
        }
    }

    /// 所有 sheet 走同一个枚举 item，避免多个 .sheet 互相顶掉（iOS 15 已知坑）。
    enum ActiveSheet: Identifiable {
        case settings
        case topics
        case tasks
        case search
        case photoPicker
        case documentPicker
        case imagePreview(image: UIImage, filename: String, fileURL: URL? = nil)
        case quickLook(url: URL, filename: String)

        var id: String {
            switch self {
            case .settings: return "settings"
            case .topics: return "topics"
            case .tasks: return "tasks"
            case .search: return "search"
            case .photoPicker: return "photoPicker"
            case .documentPicker: return "documentPicker"
            case .imagePreview(_, let filename, _): return "imagePreview-\(filename)"
            case .quickLook(let url, _): return "quickLook-\(url.path)"
            }
        }
    }

    private var canSend: Bool {
        !pendingAttachments.isEmpty
            || !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 把新选的附件追加进输入区（最多 4 个，超出的不加并提示），不覆盖已选的。
    private func appendPending(_ items: [(Data, String, String)]) {
        let room = max(0, 4 - pendingAttachments.count)
        let accepted = items.prefix(room)
        pendingAttachments.append(contentsOf: accepted.map {
            PendingAttachment(data: $0.0, filename: $0.1, mime: $0.2)
        })
        if items.count > room {
            state.notice = "一次最多发 4 个附件，已添加前 \(room) 个，其余下一条再发。"
        }
        inputFocused = true
    }

    var body: some View {
        ZStack {
            GlowBackground()
            VStack(spacing: 0) {
                header
                // 2B 顶部状态条：当前话题干活中/等确认/刚干完时出现，
                // 空闲时不占地方；点按打开任务看板。
                WorkStatusBar(topic: state.currentTopic, usage: state.usage) {
                    inputFocused = false
                    activeSheet = .tasks
                }
                if let notice = state.notice {
                    noticeBanner(notice)
                }
                if state.shareInboxPendingCount > 0 {
                    shareRetryBanner
                }
                messageList
                quickActions
                inputBar
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // B 右侧抽屉「我的提问」：点左侧压暗区或右拖关闭。
            if showQuestionDrawer {
                MyQuestionsDrawer(
                    questions: myQuestions,
                    currentId: currentQuestionIdState,
                    topicName: state.currentTopicName,
                    onClose: {
                        withAnimation(.easeOut(duration: 0.22)) { showQuestionDrawer = false }
                    },
                    onLocate: { question in
                        locateQuestion(question, source: "drawer")
                    })
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                    .zIndex(10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // 不要在根容器 .clipped()：它会把已铺满全屏的光晕背景裁回安全区，
        // 状态栏与底部横条区露出窗口黑底，就是上下黑边（v1.0.12 真机反馈）。
        .background(Color.pageBase.ignoresSafeArea())
        .sheet(item: $activeSheet) { sheet in
            sheetContent(sheet)
        }
        // 顶部提示 3 秒自动关闭，不用手动点 ×（dong 2026-12-23 要求）；
        // 提示内容变化（哪怕文案相同、重新赋值）都重新计时。
        .onChange(of: state.notice) { notice in
            noticeDismissWork?.cancel()
            noticeDismissWork = nil
            guard notice != nil else { return }
            let work = DispatchWorkItem {
                withAnimation { state.notice = nil }
            }
            noticeDismissWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 3, execute: work)
        }
        .onAppear {
            voice.onEvent = { event in
                state.log(event)
                if event != "voice_start" {
                    state.resumeKeepAliveAfterVoice()
                }
            }
        }
        .onChange(of: voice.transcript) { transcript in
            guard voice.isRecording || !transcript.isEmpty else { return }
            let base = voiceBaseDraft
            if base.isEmpty {
                draft = transcript
            } else if transcript.isEmpty {
                draft = base
            } else {
                draft = base + transcript
            }
        }
        .onChange(of: voice.errorMessage) { message in
            if let message = message {
                state.notice = message
                voice.errorMessage = nil
            }
        }
    }

    // MARK: - 快捷入口

    /// 输入框上方一排快捷按钮：点按即发送预设文字，走正常发送链路。
    private var quickActions: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                quickButton("CatFlix 最新版", text: "CatFlix 最新版好了吗？把下载链接发我。")
                quickButton("查日志", text: "查一下 CatFlix 今天的远程日志，有没有真报错？")
                quickButton("待验清单", text: "真机待验清单还剩哪些没验？")
                quickButton("报告进度", text: "报告进度")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 4)
    }

    private func quickButton(_ title: String, text: String) -> some View {
        Button {
            if voice.isRecording { voice.stop() }
            state.log("quick_action", title)
            state.send(text: text)
        } label: {
            Text(title)
                .font(.footnote)
                .foregroundColor(.white.opacity(0.9))
                .lineLimit(1)
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .glass(cornerRadius: 16)
        }
        .buttonStyle(PlainButtonStyle())
    }

    @ViewBuilder
    private func sheetContent(_ sheet: ActiveSheet) -> some View {
        switch sheet {
        case .settings:
            SettingsView()
                .environmentObject(state)
        case .topics:
            TopicsView()
                .environmentObject(state)
        case .tasks:
            TaskBoardView()
                .environmentObject(state)
        case .search:
            SearchView()
                .environmentObject(state)
        case .photoPicker:
            PhotoPickerView(
                maxSelection: max(1, 4 - pendingAttachments.count),
                onPick: { items in
                    activeSheet = nil
                    // 不立刻发：追加进输入区，可写说明、可逐个取消，点发送才发。
                    appendPending(items)
                },
                onError: { message in
                    activeSheet = nil
                    state.notice = message
                },
                onCancel: { activeSheet = nil })
        case .documentPicker:
            DocumentPickerView(
                onPick: { items in
                    activeSheet = nil
                    // 不立刻发：追加进输入区，可写说明、可逐个取消，点发送才发。
                    appendPending(items)
                },
                onError: { message in
                    activeSheet = nil
                    state.notice = message
                },
                onCancel: { activeSheet = nil })
        case .imagePreview(let image, let filename, let fileURL):
            ImagePreviewView(image: image, filename: filename, fileURL: fileURL) {
                activeSheet = nil
            }
            .environmentObject(state)
        case .quickLook(let url, let filename):
            QuickLookSheetView(url: url, filename: filename) {
                activeSheet = nil
            }
            .environmentObject(state)
        }
    }

    // MARK: - 顶部

    private var header: some View {
        ZStack {
            VStack(spacing: 4) {
                Text("Muse")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                // 当前话题名，点按打开话题列表（新建/改名/切换/删除）。
                Button {
                    inputFocused = false
                    activeSheet = .topics
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(state.connectionState.dotColor)
                            .frame(width: 8, height: 8)
                        Text(state.currentTopicName)
                            .font(.footnote.weight(.semibold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.white.opacity(0.7))
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .frame(maxWidth: 220)
                    .glass(cornerRadius: 16)
                    .contentShape(Rectangle())
                }
                .buttonStyle(PlainButtonStyle())
                .accessibilityLabel("当前话题 \(state.currentTopicName)，点按切换话题")
                Text(state.connectionState.label)
                    .font(.caption2)
                    .foregroundColor(.white.opacity(0.6))
                    .lineLimit(1)
            }

            HStack {
                Button {
                    inputFocused = false
                    activeSheet = .search
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 19))
                        .foregroundColor(.white)
                        .frame(width: 46, height: 46)
                        .glassCircle()
                }
                .accessibilityLabel("搜索消息")
                Spacer()
                // 任务看板入口：有进行中任务时带数量角标。
                Button {
                    inputFocused = false
                    activeSheet = .tasks
                } label: {
                    Image(systemName: "list.bullet.rectangle")
                        .font(.system(size: 19))
                        .foregroundColor(.white)
                        .frame(width: 46, height: 46)
                        .glassCircle()
                        .overlay(
                            Group {
                                if state.doingTaskCount > 0 {
                                    Text("\(state.doingTaskCount)")
                                        .font(.caption2.weight(.bold))
                                        .foregroundColor(.white)
                                        .frame(minWidth: 18, minHeight: 18)
                                        .background(Circle().fill(Color.brandPink))
                                        .offset(x: 16, y: -16)
                                }
                            })
                }
                .accessibilityLabel("任务看板")
                Button {
                    activeSheet = .settings
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 20))
                        .foregroundColor(.white)
                        .frame(width: 46, height: 46)
                        .glassCircle()
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 18)
        .padding(.top, 10)
        .padding(.bottom, 12)
        // 点顶部空白处收回键盘（话题/搜索/设置按钮照常可点）。
        .contentShape(Rectangle())
        .onTapGesture { inputFocused = false }
    }

    /// 分享内容没发出去时保留在收件箱，这里给重试入口（不丢内容）。
    private var shareRetryBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "square.and.arrow.up")
                .foregroundColor(.orange)
            Text("有 \(state.shareInboxPendingCount) 条分享内容待发送")
                .font(.footnote)
                .foregroundColor(.white.opacity(0.9))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button("重试发送") {
                state.retryShareInbox()
            }
            .font(.footnote.weight(.semibold))
            .foregroundColor(.brandPink)
            .frame(minHeight: 32)
            .contentShape(Rectangle())
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .glass(cornerRadius: 16)
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    private func noticeBanner(_ notice: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle")
                .foregroundColor(.orange)
            Text(notice)
                .font(.footnote)
                .foregroundColor(.white.opacity(0.9))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                state.notice = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.white.opacity(0.7))
                    .frame(width: 28, height: 28)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .glass(cornerRadius: 16)
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    // MARK: - 消息列表

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 14) {
                    if state.messages.isEmpty {
                        emptyState
                    }
                    ForEach(Array(state.messages.enumerated()), id: \.element.id) { index, message in
                        if shouldShowDateSeparator(at: index) {
                            Text(dateSeparatorText(for: message))
                                .font(.caption)
                                .foregroundColor(.white.opacity(0.5))
                                .lineLimit(1)
                                .padding(.top, 4)
                        }
                        MessageRow(
                            message: message,
                            isHighlighted: state.highlightMessageId == message.id,
                            // 进度气泡后面已有任何新消息（正式回复或新一轮），
                            // 说明这段处理已结束，不再转圈。
                            progressFinished: index < state.messages.count - 1,
                            onPreviewImage: { image, filename, fileURL in
                                activeSheet = .imagePreview(
                                    image: image, filename: filename, fileURL: fileURL)
                            },
                            onOpenFile: { url, filename in
                                activeSheet = .quickLook(url: url, filename: filename)
                            })
                            .equatable()
                            .id(message.id)
                            .frame(maxWidth: .infinity)
                            // 跟踪当前可见消息，供圆点轨高亮「当前所在问题」。
                            // 只改引用盒子，不触发整页重绘（翻动流畅的关键）。
                            .onAppear {
                                visibleBox.ids.insert(message.id)
                                refreshCurrentQuestion()
                            }
                            .onDisappear {
                                visibleBox.ids.remove(message.id)
                                refreshCurrentQuestion()
                            }
                    }
                    Color.clear
                        .frame(height: 1)
                        .id("bottom")
                }
                .frame(maxWidth: .infinity)
                .padding(.leading, 16)
                // 右侧留出圆点轨的位置，气泡文字不被圆点压住。
                .padding(.trailing, 34)
                .padding(.vertical, 12)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // A 右边缘圆点轨 + 滑动预览卡：每个话题都常在（0/1 个提问也有入口，
            // 空话题点开抽屉显示空状态），不再只在提问多的主对话出现。
            .overlay(
                Group {
                    if true {
                        let questions = myQuestions
                        HStack(spacing: 6) {
                            if let scrubbingId = scrubbingQuestionId,
                               let index = questions.firstIndex(where: { $0.id == scrubbingId }) {
                                QuestionPreviewCard(
                                    question: questions[index],
                                    index: index,
                                    total: questions.count)
                            }
                            QuestionRailView(
                                questions: questions,
                                currentId: currentQuestionIdState,
                                scrubbingId: $scrubbingQuestionId,
                                onLocate: { question in
                                    locateQuestion(question, source: "rail")
                                },
                                onOpenDrawer: {
                                    state.log("question_drawer_open", "topic=\(state.currentTopicId) count=\(questions.count)")
                                    inputFocused = false
                                    withAnimation(.easeOut(duration: 0.22)) {
                                        showQuestionDrawer = true
                                    }
                                })
                        }
                        .padding(.trailing, 4)
                        .padding(.vertical, 8)
                    }
                },
                alignment: .trailing
            )
            // 点消息区空白处收回键盘；向下拖动列表也可交互式收回。
            // SwiftUI 的 scrollDismissesKeyboard 要 iOS 16，这里用 UIKit 桥接，
            // 保证 iOS 15.3.1 上也能用（真机反馈：点空白处输入法不收回）。
            .background(KeyboardDismissTapInstaller {
                inputFocused = false
            })
            .onAppear {
                scrollToBottom(proxy, animated: false)
            }
            .onChange(of: state.messages) { _ in
                // 搜索定位高亮期间不抢滚动到底部。
                if state.highlightMessageId == nil {
                    scrollToBottom(proxy, animated: true)
                }
            }
            .onChange(of: state.currentTopicId) { _ in
                // 切话题：圆点轨/抽屉随话题刷新，旧话题的可见状态清掉。
                visibleBox.ids = []
                currentQuestionIdState = nil
                scrubbingQuestionId = nil
                showQuestionDrawer = false
                if state.highlightMessageId == nil {
                    scrollToBottom(proxy, animated: false)
                }
            }
            .onChange(of: state.highlightMessageId) { highlightId in
                guard let highlightId = highlightId else { return }
                // 直接跳到位，不做长距离滚动动画：LazyVStack 里动画滚过
                // 很多条消息会逐条建视图，翻动定位时一卡一卡（v1.0.17 反馈）。
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    proxy.scrollTo(highlightId, anchor: .center)
                }
                // 定位标记停留 3 秒再慢慢淡掉，恢复正常跟随滚动
                // （v1.0.20：6 秒太久，看着像一直挂着个框）。
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    if state.highlightMessageId == highlightId {
                        withAnimation(.easeOut(duration: 0.8)) {
                            state.highlightMessageId = nil
                        }
                    }
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "sparkles")
                .font(.system(size: 34, weight: .light))
                .foregroundColor(.brandPink)
            Text("发一条消息给 Muse 吧")
                .font(.headline)
                .foregroundColor(.white)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text("可以发文字、照片和文件；回复会在这里出现，Muse 处理时也会把进度发过来。")
                .font(.footnote)
                .foregroundColor(.white.opacity(0.6))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 36)
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity)
        .glass(cornerRadius: 24)
        .padding(.top, 24)
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            if animated {
                withAnimation(.easeOut(duration: 0.25)) {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            } else {
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        }
    }

    private func shouldShowDateSeparator(at index: Int) -> Bool {
        guard index < state.messages.count else { return false }
        if index == 0 { return true }
        let previous = state.messages[index - 1].createdDate
        let current = state.messages[index].createdDate
        return !Calendar.current.isDate(previous, inSameDayAs: current)
    }

    private func dateSeparatorText(for message: RelayMessage) -> String {
        let date = message.createdDate
        let time = DateFormatter()
        time.dateFormat = "HH:mm"
        if Calendar.current.isDateInToday(date) {
            return "今天 \(time.string(from: date))"
        }
        if Calendar.current.isDateInYesterday(date) {
            return "昨天 \(time.string(from: date))"
        }
        let day = DateFormatter()
        day.dateFormat = "M月d日 HH:mm"
        return day.string(from: date)
    }

    // MARK: - 底部输入栏

    private var inputBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if voice.isRecording {
                HStack(spacing: 8) {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 10, height: 10)
                    Text("正在听…说完点麦克风停止，文字可改好再发")
                        .font(.footnote)
                        .foregroundColor(.white.opacity(0.9))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .padding(.horizontal, 6)
            }
            if !pendingAttachments.isEmpty {
                pendingAttachmentsPreview
            }
            HStack(alignment: .bottom, spacing: 10) {
                Button {
                    if pendingAttachments.count >= 4 {
                        state.notice = "已添加 4 个附件（一次最多 4 个），先发这条再发下一条。"
                    } else {
                        inputFocused = false
                        showAttachMenu = true
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundColor(.white)
                        .frame(width: 40, height: 40)
                        .background(Circle().fill(Color.white.opacity(0.10)))
                        .overlay(Circle().strokeBorder(Theme.glassStroke, lineWidth: 1))
                }

                Button {
                    toggleVoice()
                } label: {
                    Image(systemName: voice.isRecording ? "stop.circle.fill" : "mic.fill")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundColor(voice.isRecording ? .red : .white)
                        .frame(width: 40, height: 40)
                        .background(Circle().fill(
                            voice.isRecording
                                ? Color.red.opacity(0.18)
                                : Color.white.opacity(0.10)))
                        .overlay(Circle().strokeBorder(
                            voice.isRecording
                                ? AnyShapeStyle(Color.red.opacity(0.7))
                                : AnyShapeStyle(Theme.glassStroke),
                            lineWidth: 1))
                }
                .accessibilityLabel(voice.isRecording ? "停止语音输入" : "语音输入")

                // 多行输入：到边自动换行、框随行数长高（上限约 5 行后框内滚动），
                // 不再像单行 TextField 那样一直往右走不换行。
                ZStack(alignment: .topLeading) {
                    if draft.isEmpty {
                        Text(pendingAttachments.isEmpty ? "发消息给 Muse" : "给附件写说明（可不写）")
                            .font(.body)
                            .foregroundColor(.white.opacity(0.45))
                            .padding(.top, 8)
                            .padding(.leading, 5)
                            .allowsHitTesting(false)
                    }
                    GrowingTextView(text: $draft, height: $draftHeight, isFocused: $inputFocused)
                        .frame(maxWidth: .infinity)
                        .frame(height: draftHeight)
                }
                .frame(maxWidth: .infinity)

                Button {
                    sendDraft()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 44, height: 44)
                        .background(Circle().fill(Theme.brandGradient))
                        .opacity(canSend ? 1.0 : 0.35)
                }
                .disabled(!canSend)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .glass(cornerRadius: 28)
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
        .padding(.top, 6)
        // 附件菜单挂在输入栏上，与根容器的 sheet(item:) 分开，避免互相顶掉。
        .confirmationDialog("添加附件", isPresented: $showAttachMenu, titleVisibility: .visible) {
            Button("照片或视频") {
                presentPicker(.photoPicker)
            }
            Button("文件") {
                presentPicker(.documentPicker)
            }
            Button("取消", role: .cancel) {}
        }
    }

    /// 待发附件预览（在输入框上方横排）：图片显缩略图，视频/文件显图标，
    /// 每个右上角 × 单独取消；可继续点 ＋ 追加（最多 4 个），不覆盖已选的。
    private var pendingAttachmentsPreview: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("已添加 \(pendingAttachments.count) 个附件（最多 4 个），可继续点 ＋ 添加，写好说明点发送")
                .font(.caption)
                .foregroundColor(.white.opacity(0.7))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(pendingAttachments) { pending in
                        pendingAttachmentCard(pending)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .circular)
                .fill(Color.white.opacity(0.08)))
    }

    private func pendingAttachmentCard(_ pending: PendingAttachment) -> some View {
        VStack(spacing: 4) {
            ZStack(alignment: .topTrailing) {
                if pending.isImage, let image = UIImage(data: pending.data) {
                    // 发送前点缩略图也能放大查看（和已发送图片同一个全屏预览，
                    // 可双指缩放/双击放大），不用等发出去才能看清选的是哪张。
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 64, height: 64)
                        .clipped()
                        .cornerRadius(12)
                        .contentShape(Rectangle())
                        .onTapGesture {
                            inputFocused = false
                            activeSheet = .imagePreview(
                                image: image, filename: pending.filename)
                        }
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .circular)
                            .fill(Color.white.opacity(0.12))
                        Image(systemName: pending.isVideo ? "play.rectangle.fill" : "doc.fill")
                            .font(.system(size: 22))
                            .foregroundColor(.white.opacity(0.85))
                    }
                    .frame(width: 64, height: 64)
                }
                Button {
                    pendingAttachments.removeAll { $0.id == pending.id }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 22, height: 22)
                        .background(Circle().fill(Color.black.opacity(0.55)))
                }
                .offset(x: 6, y: -6)
            }
            Text(pending.filename)
                .font(.caption2)
                .foregroundColor(.white.opacity(0.8))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 72)
            Text("\(pending.kindText) · \(RelayAttachment.formatBytes(pending.data.count))")
                .font(.caption2)
                .foregroundColor(.white.opacity(0.55))
                .lineLimit(1)
                .frame(width: 72)
        }
    }

    /// 等 confirmationDialog 收起动画结束再弹 sheet，
    /// 否则 iOS 15 上 sheet 可能被吞掉不出现。
    private func presentPicker(_ sheet: ActiveSheet) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            activeSheet = sheet
        }
    }

    private func toggleVoice() {
        if voice.isRecording {
            voice.stop()
            inputFocused = true
        } else {
            voiceBaseDraft = draft
            inputFocused = false
            voice.start()
        }
    }

    private func sendDraft() {
        guard canSend else { return }
        if voice.isRecording { voice.stop() }
        if !pendingAttachments.isEmpty {
            // 校验没过（太大等）时保留已选附件和说明，不让用户重选。
            let queued = state.sendAttachments(
                items: pendingAttachments.map {
                    (data: $0.data, filename: $0.filename, mime: $0.mime)
                },
                caption: draft)
            guard queued else { return }
            pendingAttachments = []
        } else {
            state.send(text: draft)
        }
        draft = ""
        draftHeight = 36
        inputFocused = true
    }
}

// MARK: - 单条消息

/// 可见消息集合的引用盒子（不触发 SwiftUI 刷新，见 ChatView 说明）。
final class VisibleMessageBox {
    var ids: Set<Int> = []
}

struct MessageRow: View, Equatable {
    @EnvironmentObject private var state: AppState
    let message: RelayMessage
    /// 搜索跳转定位时短暂高亮这一条。
    var isHighlighted: Bool = false
    var progressFinished: Bool = false
    var onPreviewImage: (UIImage, String, URL?) -> Void
    var onOpenFile: (URL, String) -> Void

    /// 内容没变的行不重绘：滚动/定位时只有真正变化的行更新，
    /// Markdown 解析和文字量测不用反复跑（翻动流畅）。
    static func == (lhs: MessageRow, rhs: MessageRow) -> Bool {
        lhs.message == rhs.message
            && lhs.isHighlighted == rhs.isHighlighted
            && lhs.progressFinished == rhs.progressFinished
    }

    var body: some View {
        Group {
            if message.isProgress {
                progressRow
            } else if message.isUser {
                userRow
            } else {
                assistantRow
            }
        }
        .padding(.vertical, 4)
        // 定位标记不再给整行铺底色：v1.0.18 的粉橙底铺满整行宽度，
        // 在深色背景上看着是一大块深红框（v1.0.19 真机反馈：
        // 「所有信息都有这个红色的框，等会又消失了」）。
        // v1.0.20 改为只在气泡本身描一圈柔和亮边（见 bubble/progressRow），
        // 不铺底、不占整行。
        .animation(.easeInOut(duration: 0.45), value: isHighlighted)
    }

    private var progressRow: some View {
        HStack(spacing: 8) {
            if progressFinished {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundColor(.white.opacity(0.55))
                    .frame(width: 18, height: 18)
            } else {
                ProgressView()
                    .progressViewStyle(CircularProgressViewStyle(tint: .white.opacity(0.8)))
                    .scaleEffect(0.7)
                    .frame(width: 18, height: 18)
            }
            SelectableLinkText(
                text: message.text, isUser: false,
                uiFont: UIFont.preferredFont(forTextStyle: .caption1),
                uiColor: UIColor.white.withAlphaComponent(progressFinished ? 0.55 : 0.75),
                maxWidth: max(120, UIScreen.main.bounds.width - 170),
                onCopy: { length in
                    state.log("longpress_copy", "len=\(length)")
                    state.notice = "已复制，去粘贴试试"
                })
            if !message.text.isEmpty {
                copyButton(text: message.text)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .cheapGlass(cornerRadius: 16)
        .overlay(
            GlassShape(cornerRadius: 16)
                .strokeBorder(Color.brandPink.opacity(isHighlighted ? 0.85 : 0),
                              lineWidth: 2))
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private var userRow: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack(alignment: .top) {
                Spacer(minLength: 56)
                bubble(isUser: true)
            }
            .frame(maxWidth: .infinity)
            HStack(spacing: 10) {
                if let text = bubbleText, !text.isEmpty {
                    copyButton(text: text)
                }
                if !message.statusText.isEmpty {
                    statusLine
                }
            }
            .padding(.trailing, 4)
        }
        .frame(maxWidth: .infinity)
    }

    private var assistantRow: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 16))
                .foregroundColor(.brandPink)
                .frame(width: 36, height: 36)
                .cheapGlassCircle()

            VStack(alignment: .leading, spacing: 4) {
                bubble(isUser: false)
                HStack(spacing: 10) {
                    Text(timeText)
                        .font(.caption2)
                        .foregroundColor(.white.opacity(0.45))
                        .lineLimit(1)
                    if let text = bubbleText, !text.isEmpty {
                        copyButton(text: text)
                    }
                }
                .padding(.leading, 4)
            }

            Spacer(minLength: 40)
        }
        .frame(maxWidth: .infinity)
    }

    /// 气泡内容：附件（图片预览/文件卡）在上，文字说明在下。
    /// 最大宽由外层约束给出（414pt 屏宽）：列表左右各 16，用户侧 Spacer 至少 56
    /// → 气泡至多 326；助手侧头像+间距 46、Spacer 至少 40 → 气泡至多 296。
    /// 文字在提议宽度内换行（长 URL/长英文词自动断行），短消息气泡按内容收缩；
    /// 图片预览至多 240、文件卡 250，加气泡内边距 32 都在上述上限内。
    @ViewBuilder
    private func bubble(isUser: Bool) -> some View {
        let content = VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(message.attachments.enumerated()), id: \.element.id) { index, attachment in
                if attachment.deleted == true {
                    // VPS 上附件文件已被清理（状态页清理 30 天前附件）：
                    // 只显示占位，绝不尝试下载。
                    DeletedAttachmentView(filename: attachment.filename)
                } else if attachment.isImage || message.type == "image" {
                    AttachmentImageView(
                        attachment: attachment,
                        localPath: message.localPath(at: index),
                        onPreview: onPreviewImage)
                } else {
                    AttachmentFileView(
                        attachment: attachment,
                        localPath: message.localPath(at: index),
                        onOpen: onOpenFile)
                }
            }
            if let text = bubbleText {
                if isUser {
                    // 用户消息保持纯文本。
                    SelectableLinkText(
                        text: text, isUser: true,
                        maxWidth: SelectableLinkText.bubbleMaxWidth(isUser: true),
                        onCopy: { length in
                            state.log("longpress_copy", "len=\(length)")
                            state.notice = "已复制，去粘贴试试"
                        })
                } else {
                    // 助手消息走 Markdown 排版（标题/列表/代码块/表格等），
                    // 宽度约束与长按选择复制和纯文本一致。
                    MarkdownTextView(
                        text: text,
                        maxWidth: SelectableLinkText.bubbleMaxWidth(isUser: false),
                        onCopySelection: { length in
                            state.log("longpress_copy", "len=\(length)")
                            state.notice = "已复制，去粘贴试试"
                        },
                        onCopyCode: { length in
                            state.log("copy_code", "len=\(length)")
                            state.notice = "已复制代码，去粘贴试试"
                        })
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        if isUser {
            content
                .background(
                    GlassShape(cornerRadius: 20)
                        .fill(Theme.brandGradient))
                .overlay(
                    GlassShape(cornerRadius: 20)
                        .strokeBorder(
                            Color.white.opacity(isHighlighted ? 0.95 : 0.35),
                            lineWidth: isHighlighted ? 2 : 1))
                .onTapGesture {
                    // 纯文字失败时点气泡重试；带附件时附件自己处理点按（预览/打开），
                    // 失败重试走下方状态行，避免点图片预览被重试抢走。
                    if message.status == "failed" && !message.hasAttachments {
                        state.retry(message: message)
                    }
                }
        } else {
            // 助手气泡是滚动列表里数量最多的毛玻璃，逐个实时模糊在
            // XS Max 上翻动会掉帧；改半透明底+细亮边，观感接近、便宜得多。
            content
                .cheapGlass(cornerRadius: 22)
                .overlay(
                    GlassShape(cornerRadius: 22)
                        .strokeBorder(
                            Color.brandPink.opacity(isHighlighted ? 0.85 : 0),
                            lineWidth: 2))
        }
    }

    /// 气泡里要显示的文字：有附件时只显示文字说明（可为空）；
    /// 无附件时按 type 显示正文或未知类型占位，不崩溃。
    private var bubbleText: String? {
        if message.hasAttachments {
            return message.text.isEmpty ? nil : message.text
        }
        switch message.type {
        case "text", "progress":
            return message.text
        case "image":
            return message.text.isEmpty ? "［图片］" : message.text
        case "file":
            return message.text.isEmpty ? "［文件］" : message.text
        case "voice":
            return message.text.isEmpty ? "［语音，暂不支持播放］" : "［语音］\(message.text)"
        default:
            return message.text.isEmpty ? "［暂不支持的消息类型：\(message.type)］" : message.text
        }
    }

    /// 显式复制按钮：长按选择复制在真机上没生效过，这里给一条确定能用的路，
    /// 点一下复制全文并弹提示确认。
    private func copyButton(text: String) -> some View {
        Button {
            UIPasteboard.general.string = text
            state.log("copy_button", "len=\(text.count)")
            state.notice = "已复制全文，去粘贴试试"
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 11))
                Text("复制")
                    .font(.caption2)
            }
            .foregroundColor(.white.opacity(0.55))
            .frame(minHeight: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
    }

    private var statusLine: some View {
        Button {
            if message.status == "failed" {
                state.retry(message: message)
            }
        } label: {
            HStack(spacing: 4) {
                if message.status == "replied" || message.status == "delivered" {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                }
                if message.status == "sending" {
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle(tint: .white.opacity(0.7)))
                        .scaleEffect(0.55)
                        .frame(width: 12, height: 12)
                }
                Text(message.statusText)
                    .font(.caption2)
                    .lineLimit(1)
            }
            .foregroundColor(message.status == "failed" ? .orange : .white.opacity(0.55))
        }
        .buttonStyle(PlainButtonStyle())
    }

    private var timeText: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: message.createdDate)
    }
}

// MARK: - 已清理附件占位（VPS 文件已删，消息保留）

struct DeletedAttachmentView: View {
    let filename: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "trash.slash")
                .font(.system(size: 18))
                .foregroundColor(.white.opacity(0.55))
                .frame(width: 40, height: 40)
                .background(Circle().fill(Color.white.opacity(0.10)))
            VStack(alignment: .leading, spacing: 2) {
                Text("附件已清理")
                    .font(.subheadline)
                    .foregroundColor(.white.opacity(0.8))
                    .lineLimit(1)
                Text(filename)
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.5))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 200, alignment: .leading)
            }
        }
        .frame(maxWidth: 260, alignment: .leading)
    }
}

// MARK: - 附件图片（预览图，最大宽 240pt）

struct AttachmentImageView: View {
    @EnvironmentObject private var state: AppState
    let attachment: RelayAttachment
    let localPath: String?
    var onPreview: (UIImage, String, URL?) -> Void

    @State private var uiImage: UIImage?
    @State private var loadFailed = false
    @State private var reloadToken = 0

    var body: some View {
        Group {
            if let uiImage = uiImage {
                let size = displaySize(for: uiImage)
                Image(uiImage: uiImage)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .clipped()
                    .cornerRadius(14)
                    .onTapGesture {
                        // 预览带上原文件 URL，预览页「保存到文件」存的是原图文件。
                        if let localPath = localPath,
                           FileManager.default.fileExists(atPath: localPath) {
                            onPreview(uiImage, attachment.filename,
                                      URL(fileURLWithPath: localPath))
                        } else if attachment.isLocalPlaceholder {
                            onPreview(uiImage, attachment.filename, nil)
                        } else {
                            Task {
                                let url = try? await state.downloadAttachment(
                                    for: attachment)
                                onPreview(uiImage, attachment.filename, url)
                            }
                        }
                    }
            } else if loadFailed {
                placeholder(
                    systemImage: "photo",
                    text: "图片加载失败，点按重试")
                    .onTapGesture {
                        loadFailed = false
                        reloadToken += 1
                    }
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .circular)
                        .fill(Color.white.opacity(0.10))
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle(tint: .white))
                }
                .frame(width: 200, height: 140)
            }
        }
        .task(id: "\(attachment.id)-\(localPath ?? "")-\(reloadToken)") {
            await load()
        }
    }

    private func placeholder(systemImage: String, text: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 28, weight: .light))
                .foregroundColor(.white.opacity(0.7))
            Text(text)
                .font(.caption)
                .foregroundColor(.white.opacity(0.8))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 168)
        }
        .frame(width: 200, height: 140)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .circular)
                .fill(Color.white.opacity(0.10)))
    }

    /// 预览最大宽 240pt、最大高 320pt，保持宽高比，绝不撑破 414pt 屏宽。
    private func displaySize(for image: UIImage) -> CGSize {
        let natural = image.size
        guard natural.width > 0, natural.height > 0 else {
            return CGSize(width: 200, height: 140)
        }
        let aspect = natural.width / natural.height
        let width = min(240, 320 * aspect)
        return CGSize(width: width, height: width / aspect)
    }

    private func load() async {
        if uiImage != nil { return }
        // 本地乐观消息直接读 pending 文件预览，不等上传。
        if let localPath = localPath,
           let data = try? Data(contentsOf: URL(fileURLWithPath: localPath)),
           let image = UIImage(data: data) {
            uiImage = image
            return
        }
        if attachment.isLocalPlaceholder {
            // 还没上传完又读不到本地文件（例如文件被清），显示失败占位。
            loadFailed = true
            return
        }
        do {
            let data = try await state.attachmentData(for: attachment)
            if let image = UIImage(data: data) {
                uiImage = image
            } else {
                loadFailed = true
            }
        } catch {
            loadFailed = true
        }
    }
}

// MARK: - 附件文件（图标 + 文件名 + 大小，点按下载后 QuickLook 预览）

struct AttachmentFileView: View {
    @EnvironmentObject private var state: AppState
    let attachment: RelayAttachment
    let localPath: String?
    var onOpen: (URL, String) -> Void

    @State private var isDownloading = false
    @State private var downloadFailed = false
    @State private var exportURL: URL?
    @State private var showExporter = false

    var body: some View {
        Button {
            open()
        } label: {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(Color.white.opacity(0.18))
                        .frame(width: 40, height: 40)
                    if isDownloading {
                        ProgressView()
                            .progressViewStyle(CircularProgressViewStyle(tint: .white))
                            .scaleEffect(0.8)
                    } else {
                        Image(systemName: "doc.fill")
                            .font(.system(size: 18))
                            .foregroundColor(.white)
                    }
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(attachment.filename)
                        .font(.subheadline)
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 200, alignment: .leading)
                    Text(downloadFailed ? "下载失败，点按重试" : "\(attachment.sizeText) · 点按预览，长按保存")
                        .font(.caption)
                        .foregroundColor(downloadFailed ? .orange : .white.opacity(0.7))
                        .lineLimit(1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .disabled(isDownloading)
        // 长按文件卡也能直接保存到「文件」，不用先进预览。
        .contextMenu {
            Button {
                saveToFiles()
            } label: {
                Label("保存到文件", systemImage: "square.and.arrow.down")
            }
        }
        .sheet(isPresented: $showExporter) {
            if let exportURL = exportURL {
                DocumentExporterView(url: exportURL, onDone: {
                    showExporter = false
                    state.log("attachment_saved", "file-card")
                    state.notice = "已保存到「文件」，去「文件」App 里看"
                }, onCancel: {
                    showExporter = false
                })
            }
        }
    }

    private func saveToFiles() {
        if let localPath = localPath,
           FileManager.default.fileExists(atPath: localPath) {
            presentExporter(source: URL(fileURLWithPath: localPath))
            return
        }
        if attachment.isLocalPlaceholder {
            downloadFailed = true
            return
        }
        isDownloading = true
        downloadFailed = false
        Task {
            do {
                let url = try await state.downloadAttachment(for: attachment)
                isDownloading = false
                presentExporter(source: url)
            } catch {
                isDownloading = false
                downloadFailed = true
            }
        }
    }

    private func presentExporter(source: URL) {
        guard let copy = AttachmentExport.prepareCopy(
            from: source, filename: attachment.filename) else {
            state.notice = "保存失败，文件读不出来，请重试"
            return
        }
        exportURL = copy
        showExporter = true
    }

    private func open() {
        // 自己刚发的乐观消息直接打开本地 pending 文件，不用等上传/下载。
        if let localPath = localPath,
           FileManager.default.fileExists(atPath: localPath) {
            onOpen(URL(fileURLWithPath: localPath), attachment.filename)
            return
        }
        if attachment.isLocalPlaceholder {
            downloadFailed = true
            return
        }
        isDownloading = true
        downloadFailed = false
        Task {
            do {
                let url = try await state.downloadAttachment(for: attachment)
                isDownloading = false
                onOpen(url, attachment.filename)
            } catch {
                isDownloading = false
                downloadFailed = true
            }
        }
    }
}

// MARK: - 点空白处收键盘（iOS 15 桥接）

/// 给聊天列表的 UIScrollView 装一个点按手势：点消息区任意空白处收回键盘，
/// 同时把 keyboardDismissMode 设为 interactive，向下拖列表也能收。
/// 手势 cancelsTouchesInView = false 且允许与其它手势同时识别，
/// 所以点图片预览、文件、重试、滚动都不受影响，只是顺带收键盘。
struct KeyboardDismissTapInstaller: UIViewRepresentable {
    var onTap: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onTap: onTap)
    }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.onTap = onTap
        // 等 SwiftUI 把 ScrollView 真正挂进层级后再找。
        DispatchQueue.main.async {
            context.coordinator.install(from: uiView)
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onTap: () -> Void
        private weak var installedScrollView: UIScrollView?
        private var tapRecognizer: UITapGestureRecognizer?

        init(onTap: @escaping () -> Void) {
            self.onTap = onTap
        }

        func install(from view: UIView) {
            guard let scrollView = findScrollView(near: view) else { return }
            scrollView.keyboardDismissMode = .interactive
            if installedScrollView === scrollView, tapRecognizer != nil {
                return
            }
            if let old = tapRecognizer {
                installedScrollView?.removeGestureRecognizer(old)
            }
            let tap = UITapGestureRecognizer(
                target: self, action: #selector(handleTap))
            tap.cancelsTouchesInView = false
            tap.delegate = self
            scrollView.addGestureRecognizer(tap)
            tapRecognizer = tap
            installedScrollView = scrollView
        }

        @objc private func handleTap() {
            onTap()
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        /// 从本视图逐级往上找祖先，在祖先的子树里找聊天列表的 UIScrollView。
        /// 只搜祖先子树，不搜整个窗口，避免误装到 sheet 里的滚动视图上。
        private func findScrollView(near view: UIView) -> UIScrollView? {
            var ancestor = view.superview
            while let current = ancestor {
                if let found = firstScrollView(in: current) {
                    return found
                }
                ancestor = current.superview
            }
            return nil
        }

        private func firstScrollView(in view: UIView) -> UIScrollView? {
            if let scrollView = view as? UIScrollView {
                return scrollView
            }
            for subview in view.subviews {
                if let found = firstScrollView(in: subview) {
                    return found
                }
            }
            return nil
        }
    }
}


// MARK: - 待发附件（先放输入区，可配说明再发）

struct PendingAttachment: Identifiable {
    let id = UUID()
    var data: Data
    var filename: String
    var mime: String

    var isImage: Bool { mime.lowercased().hasPrefix("image/") }
    var isVideo: Bool { mime.lowercased().hasPrefix("video/") }
    var kindText: String {
        if isImage { return "图片" }
        if isVideo { return "视频" }
        return "文件"
    }
}

// MARK: - 可选择复制、链接可点的对话文字

/// 长按可选择复制（全选或拖选一部分）；网址自动识别，
/// 醒目颜色+下划线，点按直接打开。
///
/// 不用 SwiftUI Text + .textSelection：v1.0.8/v1.0.9 真机上长按菜单能出、
/// 点 Copy 后粘贴却是空的（日志里 copy_button 按钮复制是正常的，坏的只是
/// 长按选择这条路）。改用不可编辑的 UITextView，系统选择/复制是成熟路径，
/// 长按菜单（复制/全选等）随 App 的 zh-Hans 本地化显示中文。
struct SelectableLinkText: View {
    let text: String
    var isUser: Bool = false
    var uiFont: UIFont = UIFont.preferredFont(forTextStyle: .body)
    var uiColor: UIColor = .white
    var maxWidth: CGFloat = 260
    var onCopy: ((Int) -> Void)?
    /// Markdown 块预构建的富文本；有它就直接用，不再按纯文本重排。
    var prebuiltAttributed: NSAttributedString? = nil

    /// 气泡内文字最大宽：屏宽减列表边距、头像/留白、气泡内边距。
    /// 375pt 屏：助手约 209、用户约 255；414pt 屏相应更宽。
    static func bubbleMaxWidth(isUser: Bool) -> CGFloat {
        let screen = UIScreen.main.bounds.width
        return max(140, isUser ? screen - 120 : screen - 166)
    }

    var body: some View {
        let size = measuredSize
        SelectableTextView(
            attributedText: attributedText, measuredSize: size,
            // 用户气泡是粉橙渐变，链接用白色+下划线才看得清；
            // 助手深色气泡用青色。颜色必须经 linkTextAttributes
            // 给 UITextView，只写进富文本会被它忽略（v1.0.18
            // 真机上链接被 tintColor 染成品牌粉、粉上加粉看不见）。
            linkColor: isUser ? .white : .systemCyan,
            // 选中色（tintColor 决定选中底色与拖动圆点）：用户气泡是
            // 粉橙渐变，用品牌粉会粉上加粉、圆点和底色全看不见
            // （2026-12-30 真机反馈），改深靛蓝与气泡拉开反差，
            // 白字在深色选中底上仍清楚；助手深色气泡保持品牌粉。
            selectionColor: isUser
                ? UIColor(red: 0.16, green: 0.12, blue: 0.55, alpha: 1)
                : UIColor(Color.brandPink),
            onCopy: onCopy)
            .frame(width: size.width, height: size.height)
    }

    private var attributedText: NSAttributedString {
        if let prebuiltAttributed = prebuiltAttributed {
            return prebuiltAttributed
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        let result = NSMutableAttributedString(string: text, attributes: [
            .font: uiFont,
            .foregroundColor: uiColor,
            .paragraphStyle: paragraph,
        ])
        guard let detector = try? NSDataDetector(
            types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return result
        }
        let nsText = text as NSString
        let matches = detector.matches(
            in: text, range: NSRange(location: 0, length: nsText.length))
        for match in matches {
            guard let link = LinkDetection.trimmedLink(
                in: nsText, matchRange: match.range) else { continue }
            result.addAttributes([
                .link: link.url,
                .foregroundColor: isUser ? UIColor.white : UIColor.systemCyan,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
            ], range: link.range)
        }
        return result
    }

    /// 按最大宽量出实际宽高：短消息气泡按内容收缩，长消息到边换行。
    private var measuredSize: CGSize {
        let rect = attributedText.boundingRect(
            with: CGSize(width: maxWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil)
        return CGSize(
            width: min(maxWidth, max(10, ceil(rect.width) + 2)),
            height: max(ceil(rect.height) + 2, ceil(uiFont.lineHeight)))
    }
}

/// 裸网址范围修正：NSDataDetector 会把紧跟网址、中间没空格的
/// 中文也吞进链接（如「https://x.xyz/lx/你看看」整段成链接），
/// 点开是错地址、整段还被染成链接色。截到第一个非 ASCII
/// 网址字符处，再去掉尾随标点。
enum LinkDetection {
    static func trimmedLink(
        in text: NSString, matchRange: NSRange
    ) -> (range: NSRange, url: URL)? {
        var length = 0
        while length < matchRange.length {
            let unit = text.character(at: matchRange.location + length)
            // 只认 ASCII 可见字符，且排除网址里不会出现的符号
            guard unit >= 0x21, unit <= 0x7E,
                  !"<>\"{}|\\^`".unicodeScalars
                    .contains(UnicodeScalar(UInt32(unit))!) else { break }
            length += 1
        }
        // 去掉尾随句读标点；右括号只有不配平时才去掉
        while length > 0 {
            let last = text.character(
                at: matchRange.location + length - 1)
            guard let scalar = UnicodeScalar(UInt32(last)) else { break }
            if ".,;:!?'\u{2026}".unicodeScalars.contains(scalar) {
                length -= 1
                continue
            }
            let pairs: [(UInt16, UInt16)] = [
                (0x28, 0x29), (0x5B, 0x5D), (0x7B, 0x7D),
            ]
            if let pair = pairs.first(where: { $0.1 == last }) {
                var opens = 0
                var closes = 0
                for offset in 0..<length {
                    let unit = text.character(
                        at: matchRange.location + offset)
                    if unit == pair.0 { opens += 1 }
                    if unit == pair.1 { closes += 1 }
                }
                if closes > opens {
                    length -= 1
                    continue
                }
            }
            break
        }
        guard length > 0 else { return nil }
        let range = NSRange(location: matchRange.location, length: length)
        guard let url = URL(string: text.substring(with: range)),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" || scheme == "mailto"
        else { return nil }
        return (range, url)
    }
}

/// 不可编辑、可选择的 UITextView 桥接：长按出系统菜单（中文），
/// 复制走系统剪贴板；点链接打开浏览器。
struct SelectableTextView: UIViewRepresentable {
    let attributedText: NSAttributedString
    let measuredSize: CGSize
    /// 链接颜色：UITextView 渲染链接只认 linkTextAttributes，
    /// 富文本里的 foregroundColor 对链接范围无效。
    var linkColor: UIColor = .systemCyan
    /// 选中底色与拖动圆点颜色（走 tintColor）。
    var selectionColor: UIColor = UIColor(Color.brandPink)
    var onCopy: ((Int) -> Void)?

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> CopyLoggingTextView {
        let textView = CopyLoggingTextView()
        textView.delegate = context.coordinator
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = false
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        // 关键（v1.0.10 真机排版全乱的根源）：不能让 UITextView 自己按
        // 最长一行报固有尺寸。它的固有宽度是整段不换行的宽度、固有高度
        // 按那个宽度算，SwiftUI 的 .frame 压不住 required 的抗压缩优先级，
        // 结果文字单行横向溢出屏外、气泡被撑成一大截空白。
        // 这里把量好的宽高喂给它：容器宽度固定为量测宽度并强制换行，
        // 固有尺寸也只报量测值（见 CopyLoggingTextView），
        // 抗压缩/拥抱优先级降到最低，完全听 SwiftUI 给的 frame。
        textView.textContainer.widthTracksTextView = false
        textView.textContainer.lineBreakMode = .byWordWrapping
        textView.measuredSize = measuredSize
        textView.textContainer.size = CGSize(
            width: measuredSize.width, height: .greatestFiniteMagnitude)
        textView.clipsToBounds = true
        textView.tintColor = selectionColor
        textView.linkTextAttributes = [
            .foregroundColor: linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]
        textView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textView.setContentHuggingPriority(.defaultLow, for: .vertical)
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        return textView
    }

    func updateUIView(_ textView: CopyLoggingTextView, context: Context) {
        textView.onCopy = onCopy
        textView.tintColor = selectionColor
        textView.linkTextAttributes = [
            .foregroundColor: linkColor,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]
        if textView.measuredSize != measuredSize {
            textView.measuredSize = measuredSize
            textView.textContainer.size = CGSize(
                width: measuredSize.width,
                height: .greatestFiniteMagnitude)
            textView.invalidateIntrinsicContentSize()
        }
        // 内容没变不重设，避免把用户正在选的范围冲掉。
        // 比完整富文本（不只是纯文字），Markdown 样式变化也要刷新。
        if context.coordinator.lastAttributed != attributedText {
            context.coordinator.lastAttributed = attributedText
            textView.attributedText = attributedText
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var lastAttributed: NSAttributedString?

        func textView(
            _ textView: UITextView,
            shouldInteractWith URL: URL,
            in characterRange: NSRange,
            interaction: UITextItemInteraction
        ) -> Bool {
            switch interaction {
            case .invokeDefaultAction:
                // 点按：直接打开。
                UIApplication.shared.open(URL)
            case .presentActions, .preview:
                // 长按链接：弹复制/打开菜单。系统这条路和下面
                // CopyLoggingTextView 自己的长按手势可能同时触发，
                // 延迟一点再弹，手势那条先弹了就靠去重跳过这条。
                guard let linkTextView = textView as? CopyLoggingTextView
                else { break }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    linkTextView.presentLinkActions(for: URL)
                }
            @unknown default:
                UIApplication.shared.open(URL)
            }
            return false
        }
    }
}

/// 复制时回调选中长度，记远程日志验证长按复制真的进了剪贴板。
///
/// 长按链接（v1.0.30 dong 要求）：整段链接高亮，松手弹出
/// 「复制链接 / 打开链接」菜单。以前长按链接只进文字选择，
/// 长下载链接折行后很难整段选准复制。长按普通文字不拦，
/// 仍是系统选择复制。
final class CopyLoggingTextView: UITextView, UIGestureRecognizerDelegate {
    var onCopy: ((Int) -> Void)?
    /// SwiftUI 侧量好的宽高；固有尺寸只报这个，不报 UITextView
    /// 自己按不换行算的尺寸，否则会把气泡撑出屏外（v1.0.10）。
    var measuredSize: CGSize = .zero

    /// 本次长按压住的链接；手指拖远了（想拖选文字）就作废。
    private var pressedLink: (url: URL, range: NSRange)?
    private var pressStart: CGPoint = .zero
    /// 链接菜单上次弹出的时间+地址：系统 presentActions 和
    /// 自己的长按手势可能同时触发，靠这个去重只弹一次。
    private var lastLinkMenu: (url: URL, at: Date)?

    override init(frame: CGRect, textContainer: NSTextContainer?) {
        super.init(frame: frame, textContainer: textContainer)
        installLinkLongPress()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        installLinkLongPress()
    }

    private func installLinkLongPress() {
        let longPress = UILongPressGestureRecognizer(
            target: self, action: #selector(handleLinkLongPress(_:)))
        longPress.minimumPressDuration = 0.45
        longPress.delegate = self
        addGestureRecognizer(longPress)
    }

    /// 和系统文字选择手势同时识别：压的不是链接时什么都不做，
    /// 系统选择照常；压的是链接时松手改弹链接菜单。
    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
    ) -> Bool {
        true
    }

    @objc private func handleLinkLongPress(
        _ gesture: UILongPressGestureRecognizer
    ) {
        let point = gesture.location(in: self)
        switch gesture.state {
        case .began:
            pressStart = point
            pressedLink = link(at: point)
            if let pressedLink = pressedLink {
                // 整段链接高亮，让 dong 看清长按的是哪条。
                selectedRange = pressedLink.range
            }
        case .changed:
            // 拖远了说明想拖选文字，不弹链接菜单。
            if hypot(point.x - pressStart.x, point.y - pressStart.y) > 24 {
                pressedLink = nil
            }
        case .ended:
            guard let pressedLink = pressedLink else { return }
            self.pressedLink = nil
            // 系统选择菜单可能刚在松手时弹出，藏掉它，只留链接菜单。
            UIMenuController.shared.hideMenu(from: self)
            presentLinkActions(for: pressedLink.url)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                UIMenuController.shared.hideMenu(from: self)
            }
        case .cancelled, .failed:
            pressedLink = nil
        default:
            break
        }
    }

    /// 触点下是不是链接：按字形位置找字符，再看 .link 属性。
    private func link(at point: CGPoint) -> (url: URL, range: NSRange)? {
        guard let text = attributedText, text.length > 0 else { return nil }
        let location = CGPoint(
            x: point.x - textContainerInset.left,
            y: point.y - textContainerInset.top)
        let glyphIndex = layoutManager.glyphIndex(
            for: location, in: textContainer)
        let glyphRect = layoutManager.boundingRect(
            forGlyphRange: NSRange(location: glyphIndex, length: 1),
            in: textContainer)
        // glyphIndex 对空白处会就近吸附，放宽一点容差后
        // 仍须落在字形附近才算压中，避免点空白也弹菜单。
        guard glyphRect.insetBy(dx: -6, dy: -6).contains(location)
        else { return nil }
        let charIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
        guard charIndex < text.length else { return nil }
        var range = NSRange(location: 0, length: 0)
        let value = text.attribute(
            .link, at: charIndex, effectiveRange: &range)
        if let url = value as? URL {
            return (url, range)
        }
        if let string = value as? String, let url = URL(string: string) {
            return (url, range)
        }
        return nil
    }

    /// 弹出链接菜单：复制链接 / 打开链接 / 取消。
    func presentLinkActions(for url: URL) {
        if let last = lastLinkMenu, last.url == url,
           Date().timeIntervalSince(last.at) < 1.2 {
            return
        }
        lastLinkMenu = (url, Date())
        let sheet = UIAlertController(
            title: url.absoluteString, message: nil,
            preferredStyle: .actionSheet)
        sheet.addAction(UIAlertAction(
            title: "复制链接", style: .default
        ) { [weak self] _ in
            UIPasteboard.general.string = url.absoluteString
            self?.selectedRange = NSRange(location: 0, length: 0)
            // 复用长按复制的回调：记日志 + 顶部「已复制」提示。
            self?.onCopy?(url.absoluteString.count)
        })
        sheet.addAction(UIAlertAction(
            title: "打开链接", style: .default
        ) { [weak self] _ in
            self?.selectedRange = NSRange(location: 0, length: 0)
            UIApplication.shared.open(url)
        })
        sheet.addAction(UIAlertAction(
            title: "取消", style: .cancel
        ) { [weak self] _ in
            self?.selectedRange = NSRange(location: 0, length: 0)
        })
        // iPad 弹框定位（本 App 只跑 iPhone，留着防崩）。
        if let popover = sheet.popoverPresentationController {
            popover.sourceView = self
            popover.sourceRect = bounds
        }
        var top = window?.rootViewController
        while let presented = top?.presentedViewController {
            top = presented
        }
        top?.present(sheet, animated: true)
    }

    override var intrinsicContentSize: CGSize {
        measuredSize == .zero ? super.intrinsicContentSize : measuredSize
    }

    override func copy(_ sender: Any?) {
        let length = selectedRange.length
        super.copy(sender)
        if length > 0 {
            onCopy?(length)
        }
    }
}

// MARK: - 多行自动换行输入框（UITextView 桥接，iOS 15）

/// 单行 TextField 打长了只会往右滚、不换行；这里用 UITextView：
/// 到边自动换行，高度随行数长（36–120pt，约 5 行），再多框内滚动。
struct GrowingTextView: UIViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    @Binding var isFocused: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UITextView {
        let textView = NoIntrinsicWidthTextView()
        textView.delegate = context.coordinator
        textView.font = UIFont.preferredFont(forTextStyle: .body)
        textView.adjustsFontForContentSizeCategory = true
        textView.textColor = .white
        textView.tintColor = UIColor(Color.brandPink)
        textView.backgroundColor = .clear
        textView.isScrollEnabled = false
        textView.textContainerInset = UIEdgeInsets(
            top: 8, left: 0, bottom: 8, right: 0)
        textView.textContainer.lineFragmentPadding = 5
        textView.textContainer.widthTracksTextView = true
        textView.textContainer.lineBreakMode = .byWordWrapping
        textView.returnKeyType = .default
        // 关键：不让 UITextView 按最长一行报固有宽度，否则长文字会把
        // 输入栏（连带整页）撑出屏外、只剩单行横向溢出（v1.0.8 真机截图）。
        textView.setContentHuggingPriority(.defaultLow, for: .horizontal)
        textView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        context.coordinator.parent = self
        if textView.text != text {
            textView.text = text
        }
        if isFocused, !textView.isFirstResponder {
            DispatchQueue.main.async { textView.becomeFirstResponder() }
        } else if !isFocused, textView.isFirstResponder {
            DispatchQueue.main.async { textView.resignFirstResponder() }
        }
        DispatchQueue.main.async {
            context.coordinator.recalculateHeight(of: textView)
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: GrowingTextView

        init(parent: GrowingTextView) {
            self.parent = parent
        }

        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text
            recalculateHeight(of: textView)
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if !parent.isFocused {
                DispatchQueue.main.async { self.parent.isFocused = true }
            }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            if parent.isFocused {
                DispatchQueue.main.async { self.parent.isFocused = false }
            }
        }

        func recalculateHeight(of textView: UITextView) {
            let width = textView.bounds.width
            guard width > 0 else { return }
            let fitting = textView.sizeThatFits(
                CGSize(width: width, height: .greatestFiniteMagnitude))
            let clamped = min(max(fitting.height, 36), 120)
            textView.isScrollEnabled = fitting.height > 120
            if abs(parent.height - clamped) > 0.5 {
                parent.height = clamped
            }
        }
    }
}


/// 固有宽度报「无」：宽度完全由 SwiftUI 给的空间决定，文字到边自动换行；
/// 高度仍由 GrowingTextView 的 sizeThatFits 计算后经 binding 给出。
final class NoIntrinsicWidthTextView: UITextView {
    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: super.intrinsicContentSize.height)
    }
}
