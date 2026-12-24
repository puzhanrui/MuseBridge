import SwiftUI
import UIKit

// 「我的提问」右侧定位（v1.0.16，dong 批准 A+B 结合）：
// A 右边缘圆点轨：每个圆点是当前话题里 dong 的一个问题，滑动预览、松手定位；
// B 右侧抽屉：点圆点轨顶部入口或长按圆点轨展开，整列问题带时间、可搜索过滤。

struct MyQuestion: Identifiable {
    let message: RelayMessage
    var id: Int { message.id }

    /// 提问标题：文字优先；纯附件用附件说明占位。
    var title: String {
        let text = message.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { return text }
        if let first = message.attachments.first {
            let kind = first.isImage ? "图片" : "文件"
            let extra = message.attachments.count > 1 ? " 等 \(message.attachments.count) 个" : ""
            return "［\(kind)］\(first.filename)\(extra)"
        }
        return "［空消息］"
    }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter
    }()
    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter
    }()

    var timeText: String {
        let date = message.createdDate
        if Calendar.current.isDateInToday(date) {
            return "今天 \(Self.timeFormatter.string(from: date))"
        }
        if Calendar.current.isDateInYesterday(date) {
            return "昨天 \(Self.timeFormatter.string(from: date))"
        }
        return Self.dayFormatter.string(from: date)
    }
}

// MARK: - A 圆点轨

struct QuestionRailView: View {
    let questions: [MyQuestion]
    let currentId: Int?
    /// 正在滑动预览的问题 id（nil 表示没在滑）。
    @Binding var scrubbingId: Int?
    let onLocate: (MyQuestion) -> Void
    let onOpenDrawer: () -> Void

    /// 长按已打开抽屉时，松手不再定位，避免两个动作叠加。
    @State private var drawerOpenedByLongPress = false

    var body: some View {
        VStack(spacing: 6) {
            // 顶部入口：点按展开 B 抽屉列表。
            Button {
                onOpenDrawer()
            } label: {
                Image(systemName: "list.bullet")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.white.opacity(0.9))
                    .frame(width: 28, height: 28)
                    .glassCircle()
                    .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())
            .accessibilityLabel("我的提问列表")

            GeometryReader { geo in
                ZStack {
                    // 圆点按比例分布在整条轨道上，问题再多也不溢出。
                    ForEach(Array(questions.enumerated()), id: \.element.id) { index, question in
                        let isCurrent = question.id == currentId
                        let isScrubbing = question.id == scrubbingId
                        Circle()
                            .fill(isScrubbing || isCurrent
                                  ? AnyShapeStyle(Theme.brandGradient)
                                  : AnyShapeStyle(Color.white.opacity(0.35)))
                            .frame(width: isScrubbing ? 11 : (isCurrent ? 9 : 5),
                                   height: isScrubbing ? 11 : (isCurrent ? 9 : 5))
                            .position(x: geo.size.width / 2,
                                      y: dotY(index: index, height: geo.size.height))
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard !questions.isEmpty else { return }
                            let index = indexAt(y: value.location.y, height: geo.size.height)
                            let id = questions[index].id
                            if scrubbingId != id { scrubbingId = id }
                        }
                        .onEnded { value in
                            defer {
                                scrubbingId = nil
                                drawerOpenedByLongPress = false
                            }
                            guard !drawerOpenedByLongPress, !questions.isEmpty else { return }
                            let index = indexAt(y: value.location.y, height: geo.size.height)
                            onLocate(questions[index])
                        }
                )
                .simultaneousGesture(
                    LongPressGesture(minimumDuration: 0.45)
                        .onEnded { _ in
                            drawerOpenedByLongPress = true
                            scrubbingId = nil
                            onOpenDrawer()
                        }
                )
            }
            // 触摸区收窄到 20pt（圆点仍居中）：贴右边缘滚动时
            // 手指不容易误触圆点轨触发定位（v1.0.20）。
            .frame(width: 20)
            .frame(maxHeight: .infinity)
        }
        .padding(.vertical, 10)
        .frame(width: 28)
    }

    private func dotY(index: Int, height: CGFloat) -> CGFloat {
        guard questions.count > 1 else { return height / 2 }
        let inset: CGFloat = 8
        let usable = max(1, height - inset * 2)
        return inset + usable * CGFloat(index) / CGFloat(questions.count - 1)
    }

    private func indexAt(y: CGFloat, height: CGFloat) -> Int {
        guard questions.count > 1 else { return 0 }
        let inset: CGFloat = 8
        let usable = max(1, height - inset * 2)
        let ratio = min(1, max(0, (y - inset) / usable))
        return min(questions.count - 1, max(0, Int((ratio * CGFloat(questions.count - 1)).rounded())))
    }
}

/// 滑动圆点轨时浮出的毛玻璃预览卡。
struct QuestionPreviewCard: View {
    let question: MyQuestion
    let index: Int
    let total: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(question.title)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.white)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            Text("\(question.timeText) · 第 \(index + 1)/\(total) 个提问")
                .font(.caption2)
                .foregroundColor(.white.opacity(0.65))
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(width: 220, alignment: .leading)
        .glass(cornerRadius: 16)
    }
}

// MARK: - B 右侧抽屉

struct MyQuestionsDrawer: View {
    let questions: [MyQuestion]
    let currentId: Int?
    let topicName: String
    let onClose: () -> Void
    let onLocate: (MyQuestion) -> Void

    @State private var filter = ""
    @State private var dragOffset: CGFloat = 0

    private var filtered: [MyQuestion] {
        let keyword = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !keyword.isEmpty else { return questions }
        return questions.filter { $0.title.localizedCaseInsensitiveContains(keyword) }
    }

    var body: some View {
        GeometryReader { geo in
            let drawerWidth = min(304, geo.size.width * 0.8)
            ZStack(alignment: .trailing) {
                // 左侧压暗区：点按关闭。
                Color.black.opacity(0.45)
                    .ignoresSafeArea()
                    .onTapGesture { onClose() }

                VStack(spacing: 0) {
                    header
                    searchField
                    if filtered.isEmpty {
                        emptyHint
                    } else {
                        ScrollView {
                            LazyVStack(spacing: 8) {
                                ForEach(filtered) { question in
                                    questionRow(question)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 12)
                        }
                    }
                }
                .frame(width: drawerWidth)
                .frame(maxHeight: .infinity)
                .background(
                    Color(red: 0.09, green: 0.08, blue: 0.14).opacity(0.92)
                        .ignoresSafeArea()
                )
                .overlay(
                    Rectangle()
                        .fill(Color.white.opacity(0.14))
                        .frame(width: 1),
                    alignment: .leading
                )
                .offset(x: dragOffset)
                .gesture(
                    DragGesture(minimumDistance: 24)
                        .onChanged { value in
                            // 只跟随向右拖（关闭方向），左拖不动。
                            dragOffset = max(0, value.translation.width)
                        }
                        .onEnded { value in
                            if value.translation.width > 70 {
                                onClose()
                            } else {
                                withAnimation(.easeOut(duration: 0.2)) { dragOffset = 0 }
                            }
                        }
                )
            }
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("我的提问")
                    .font(.headline)
                    .foregroundColor(.white)
                    .lineLimit(1)
                Text("\(topicName) · 共 \(questions.count) 个")
                    .font(.caption2)
                    .foregroundColor(.white.opacity(0.6))
                    .lineLimit(1)
            }
            Spacer()
            Button {
                onClose()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.white.opacity(0.85))
                    .frame(width: 32, height: 32)
                    .glassCircle()
                    .contentShape(Rectangle())
            }
            .buttonStyle(PlainButtonStyle())
            .accessibilityLabel("关闭我的提问")
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, 10)
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14))
                .foregroundColor(.white.opacity(0.55))
            TextField("搜索我的提问", text: $filter)
                .font(.subheadline)
                .foregroundColor(.white)
                .disableAutocorrection(true)
            if !filter.isEmpty {
                Button {
                    filter = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.white.opacity(0.5))
                }
                .buttonStyle(PlainButtonStyle())
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .glass(cornerRadius: 14)
        .padding(.horizontal, 14)
        .padding(.bottom, 4)
    }

    private var emptyHint: some View {
        VStack(spacing: 10) {
            Image(systemName: "questionmark.circle")
                .font(.system(size: 30, weight: .light))
                .foregroundColor(.brandPink)
            Text(filter.isEmpty ? "这个话题里还没有你的提问" : "没有搜到匹配的提问")
                .font(.footnote)
                .foregroundColor(.white.opacity(0.65))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 24)
        .padding(.top, 40)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    private func questionRow(_ question: MyQuestion) -> some View {
        let isCurrent = question.id == currentId
        return Button {
            onLocate(question)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Circle()
                    .fill(isCurrent
                          ? AnyShapeStyle(Theme.brandGradient)
                          : AnyShapeStyle(Color.white.opacity(0.35)))
                    .frame(width: isCurrent ? 9 : 6, height: isCurrent ? 9 : 6)
                    .padding(.top, 6)
                VStack(alignment: .leading, spacing: 3) {
                    Text(question.title)
                        .font(.subheadline)
                        .foregroundColor(.white)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(question.timeText)
                        .font(.caption2)
                        .foregroundColor(.white.opacity(0.55))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            // 抽屉卡片数量多，用便宜版毛玻璃，翻动抽屉不掉帧；
            // 当前卡片只留一圈淡淡的粉边，不再是扎眼的红框。
            .cheapGlass(cornerRadius: 16)
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .strokeBorder(Color.brandPink.opacity(isCurrent ? 0.45 : 0), lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
    }
}
