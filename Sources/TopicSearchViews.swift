import SwiftUI
import UIKit

// 话题列表与全文搜索（v1.0.14）：毛玻璃卡片、中文界面。
// 话题：新建、改名、切换、删除（主对话不可删，删除先确认）。
// 搜索：调中继 /search，结果显示话题名+时间+摘要，点按切话题并定位高亮。

struct TopicsView: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.presentationMode) private var presentationMode

    @State private var isLoading = false
    @State private var showNewTopic = false
    @State private var newTopicName = ""
    @State private var isCreating = false
    @State private var renamingTopic: RelayTopic?
    @State private var renameDraft = ""
    @State private var topicToDelete: RelayTopic?

    var body: some View {
        NavigationView {
            ZStack {
                GlowBackground()
                ScrollView {
                    VStack(spacing: 14) {
                        if isLoading && state.topics.isEmpty {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                Text("正在拉话题列表…")
                                    .font(.footnote)
                                    .foregroundColor(.white.opacity(0.7))
                            }
                            .padding(.top, 24)
                        }
                        ForEach(state.topics) { topic in
                            topicRow(topic)
                        }
                        if !isLoading && state.topics.isEmpty {
                            Text("还没有话题列表，可能中继没连上。点右上角刷新试试。")
                                .font(.footnote)
                                .foregroundColor(.white.opacity(0.65))
                                .multilineTextAlignment(.center)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(.top, 24)
                        }
                        newTopicCard
                    }
                    .frame(maxWidth: .infinity)
                    .padding(18)
                }
            }
            .background(Color.pageBase.ignoresSafeArea())
            .navigationTitle("话题")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        Task { await reload() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .foregroundColor(.brandPink)
                    }
                    .disabled(isLoading)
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
        .task {
            // 打开期间每 5 秒自动刷新话题干活状态，不用下拉。
            await reload()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if Task.isCancelled { break }
                await state.refreshWorkState()
            }
        }
        .sheet(item: $renamingTopic) { topic in
            renameSheet(topic)
        }
        .alert(item: $topicToDelete) { topic in
            Alert(
                title: Text("删除话题「\(topic.displayName)」？"),
                message: Text("只删这个话题和它里面的消息，主对话和其他话题不受影响。删了不能恢复。主对话不可删。"),
                primaryButton: .destructive(Text("删除")) {
                    Task { await state.deleteTopic(topicId: topic.id) }
                },
                secondaryButton: .cancel(Text("取消")))
        }
    }

    private func reload() async {
        isLoading = true
        await state.refreshTopics()
        isLoading = false
    }

    private func topicRow(_ topic: RelayTopic) -> some View {
        let isCurrent = topic.id == state.currentTopicId
        return HStack(spacing: 12) {
            Image(systemName: topic.isMain ? "house.fill" : "bubble.left.and.bubble.right.fill")
                .font(.system(size: 16))
                .foregroundColor(isCurrent ? .brandPink : .white.opacity(0.7))
                .frame(width: 38, height: 38)
                .glassCircle()
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(topic.displayName)
                        .font(.headline)
                        .foregroundColor(.white)
                        .lineLimit(1)
                    if isCurrent {
                        Text("当前")
                            .font(.caption2)
                            .foregroundColor(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Theme.brandGradient))
                            .lineLimit(1)
                    }
                }
                // 2A 状态行：干活中/等你确认/干完了/空闲 + 一句详情，
                // 状态由中继算（任务+消息），这里只呈现。
                HStack(spacing: 5) {
                    Circle()
                        .fill(WorkPresentation(topic: topic).color)
                        .frame(width: 7, height: 7)
                    Text(WorkPresentation(topic: topic).lineText)
                        .font(.caption.weight(
                            WorkPresentation(topic: topic).isActive
                                ? .semibold : .regular))
                        .foregroundColor(
                            WorkPresentation(topic: topic).isActive
                                ? WorkPresentation(topic: topic).color
                                : .white.opacity(0.55))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                Text(subtitle(for: topic))
                    .font(.caption2)
                    .foregroundColor(.white.opacity(0.45))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                renameDraft = topic.displayName
                renamingTopic = topic
            } label: {
                Image(systemName: "pencil")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(.brandPink)
                    .frame(width: 36, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())
            .accessibilityLabel("改名话题 \(topic.displayName)")
            Menu {
                Button {
                    renameDraft = topic.displayName
                    renamingTopic = topic
                } label: {
                    Label("改名", systemImage: "pencil")
                }
                if topic.isMain {
                    Button {} label: {
                        Label("主对话不可删", systemImage: "lock")
                    }
                    .disabled(true)
                } else {
                    Button(role: .destructive) {
                        topicToDelete = topic
                    } label: {
                        Label("删除话题", systemImage: "trash")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 18))
                    .foregroundColor(.white.opacity(0.8))
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glass(cornerRadius: 20)
        .overlay(
            GlassShape(cornerRadius: 20)
                .strokeBorder(
                    isCurrent ? Color.brandPink.opacity(0.8) : Color.clear,
                    lineWidth: 1.5))
        .contentShape(Rectangle())
        .onTapGesture {
            state.switchTopic(to: topic.id)
            presentationMode.wrappedValue.dismiss()
        }
    }

    private func subtitle(for topic: RelayTopic) -> String {
        var parts = ["\(topic.messageCount) 条消息"]
        if topic.isMain {
            parts.append("主对话")
        }
        if let last = topic.lastMessageAt {
            parts.append("最近 \(Self.timeText(last))")
        }
        return parts.joined(separator: " · ")
    }

    static func timeText(_ timestamp: Double) -> String {
        let date = Date(timeIntervalSince1970: timestamp)
        let formatter = DateFormatter()
        if Calendar.current.isDateInToday(date) {
            formatter.dateFormat = "HH:mm"
        } else if Calendar.current.isDateInYesterday(date) {
            formatter.dateFormat = "昨天 HH:mm"
        } else {
            formatter.dateFormat = "M月d日 HH:mm"
        }
        return formatter.string(from: date)
    }

    private var newTopicCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showNewTopic {
                Text("新建话题")
                    .font(.headline)
                    .foregroundColor(.white)
                TextField("话题名可不填，发第一条消息后自动取名", text: $newTopicName)
                    .font(.body)
                    .foregroundColor(.white)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .glass(cornerRadius: 14)
                HStack(spacing: 12) {
                    Button(isCreating ? "创建中…" : "创建并切换") {
                        createTopic()
                    }
                    .font(.headline)
                    .foregroundColor(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(Theme.brandGradient))
                    .disabled(isCreating)
                    Button("取消") {
                        showNewTopic = false
                        newTopicName = ""
                    }
                    .foregroundColor(.white.opacity(0.75))
                }
            } else {
                Button {
                    showNewTopic = true
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "plus.circle.fill")
                            .foregroundColor(.brandPink)
                        Text("新建话题")
                            .font(.headline)
                            .foregroundColor(.white)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(PlainButtonStyle())
                Text("不同话题的消息分开存、分开聊，搜索能跨话题找。不填名字会先叫「新话题」，发第一条消息后自动取名；之后点话题右侧铅笔随时改名。")
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.55))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glass(cornerRadius: 20)
    }

    private func createTopic() {
        isCreating = true
        Task {
            let topic = await state.createTopic(name: newTopicName)
            isCreating = false
            if let topic = topic {
                newTopicName = ""
                showNewTopic = false
                state.switchTopic(to: topic.id)
                presentationMode.wrappedValue.dismiss()
            }
        }
    }

    private func renameSheet(_ topic: RelayTopic) -> some View {
        NavigationView {
            ZStack {
                GlowBackground()
                VStack(alignment: .leading, spacing: 14) {
                    TextField("话题名", text: $renameDraft)
                        .font(.body)
                        .foregroundColor(.white)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .glass(cornerRadius: 16)
                    Button("保存") {
                        let draft = renameDraft
                        renamingTopic = nil
                        Task {
                            await state.renameTopic(topicId: topic.id, name: draft)
                        }
                    }
                    .font(.headline)
                    .foregroundColor(.white)
                    .padding(.horizontal, 22)
                    .padding(.vertical, 11)
                    .background(Capsule().fill(Theme.brandGradient))
                    .disabled(renameDraft.trimmingCharacters(
                        in: .whitespacesAndNewlines).isEmpty)
                    Spacer()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(18)
            }
            .background(Color.pageBase.ignoresSafeArea())
            .navigationTitle("改名")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("取消") { renamingTopic = nil }
                        .foregroundColor(.brandPink)
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .preferredColorScheme(.dark)
    }
}

// MARK: - 全文搜索

struct SearchView: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.presentationMode) private var presentationMode

    @State private var query = ""
    @State private var results: [RelayMessage] = []
    @State private var isSearching = false
    @State private var errorText: String?
    @State private var hasSearched = false

    var body: some View {
        NavigationView {
            ZStack {
                GlowBackground()
                VStack(spacing: 14) {
                    searchBar
                    if let errorText = errorText {
                        Text(errorText)
                            .font(.footnote)
                            .foregroundColor(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ScrollView {
                        VStack(spacing: 12) {
                            if isSearching {
                                HStack(spacing: 8) {
                                    ProgressView()
                                        .progressViewStyle(
                                            CircularProgressViewStyle(tint: .white))
                                    Text("正在搜索…")
                                        .font(.footnote)
                                        .foregroundColor(.white.opacity(0.7))
                                }
                                .padding(.top, 20)
                            } else if hasSearched && results.isEmpty {
                                Text("没找到包含这个关键词的消息。")
                                    .font(.footnote)
                                    .foregroundColor(.white.opacity(0.65))
                                    .padding(.top, 20)
                            }
                            ForEach(results) { message in
                                resultRow(message)
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.bottom, 18)
                    }
                }
                .padding(.horizontal, 18)
                .padding(.top, 14)
            }
            .background(Color.pageBase.ignoresSafeArea())
            .navigationTitle("搜索消息")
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
        .task { await state.refreshTopics() }
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundColor(.white.opacity(0.6))
                TextField("输入关键词，跨话题搜索", text: $query)
                    .font(.body)
                    .foregroundColor(.white)
                    .submitLabel(.search)
                    .onSubmit { runSearch() }
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.white.opacity(0.5))
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity)
            .glass(cornerRadius: 18)

            Button("搜索") { runSearch() }
                .font(.headline)
                .foregroundColor(.white)
                .padding(.horizontal, 18)
                .padding(.vertical, 11)
                .background(Capsule().fill(Theme.brandGradient))
                .disabled(isSearching
                    || query.trimmingCharacters(
                        in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func resultRow(_ message: RelayMessage) -> some View {
        Button {
            presentationMode.wrappedValue.dismiss()
            state.openSearchResult(message)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(state.topicName(for: message.topicId))
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.brandPink)
                        .lineLimit(1)
                    Text(message.isUser ? "我" : "Muse")
                        .font(.caption2)
                        .foregroundColor(.white.opacity(0.55))
                        .lineLimit(1)
                    Spacer()
                    Text(TopicsView.timeText(message.createdAt))
                        .font(.caption2)
                        .foregroundColor(.white.opacity(0.5))
                        .lineLimit(1)
                }
                Text(summary(for: message))
                    .font(.subheadline)
                    .foregroundColor(.white.opacity(0.92))
                    .lineLimit(3)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glass(cornerRadius: 18)
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
    }

    private func summary(for message: RelayMessage) -> String {
        let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            return String(text.prefix(160))
        }
        if message.hasAttachments {
            let names = message.attachments.map { $0.filename }
                .joined(separator: "、")
            return "［附件］\(names)"
        }
        return "［\(message.type) 消息］"
    }

    private func runSearch() {
        let keyword = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty, !isSearching else { return }
        isSearching = true
        errorText = nil
        Task {
            do {
                results = try await state.search(query: keyword)
                hasSearched = true
            } catch {
                errorText = "搜索失败：\((error as? LocalizedError)?.errorDescription ?? "请稍后再试")"
                results = []
                hasSearched = true
            }
            isSearching = false
        }
    }
}
