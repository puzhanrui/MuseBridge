import SwiftUI

struct ChatView: View {
    @EnvironmentObject private var state: AppState

    @State private var draft = ""
    @State private var showSettings = false
    @State private var showPlusNotice = false
    @FocusState private var inputFocused: Bool

    private var canSend: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        ZStack {
            GlowBackground()
            VStack(spacing: 0) {
                header
                messageList
                inputBar
            }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView()
                .environmentObject(state)
        }
        .alert(isPresented: $showPlusNotice) {
            Alert(
                title: Text("第二版支持"),
                message: Text("图片、文件和语音将在第二版支持，这一版先发文字。"),
                dismissButton: .default(Text("好")))
        }
    }

    // MARK: - 顶部

    private var header: some View {
        ZStack {
            VStack(spacing: 4) {
                Text("Muse")
                    .font(.system(size: 26, weight: .semibold))
                    .foregroundColor(.white)
                HStack(spacing: 6) {
                    Circle()
                        .fill(state.connectionState.dotColor)
                        .frame(width: 8, height: 8)
                    Text(state.connectionState.label)
                        .font(.footnote)
                        .foregroundColor(.white.opacity(0.75))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 4)
                .glass(cornerRadius: 14)
            }

            HStack {
                Spacer()
                Button {
                    showSettings = true
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 20))
                        .foregroundColor(.white)
                        .frame(width: 46, height: 46)
                        .glass(cornerRadius: 23)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 10)
        .padding(.bottom, 12)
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
                                .padding(.top, 4)
                        }
                        MessageRow(message: message)
                            .id(message.id)
                    }
                    Color.clear
                        .frame(height: 1)
                        .id("bottom")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .onAppear {
                scrollToBottom(proxy, animated: false)
            }
            .onChange(of: state.messages) { _ in
                scrollToBottom(proxy, animated: true)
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
            Text("回复会在这里出现；Muse 处理时也会把进度发过来。")
                .font(.footnote)
                .foregroundColor(.white.opacity(0.6))
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .padding(.horizontal, 20)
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
        HStack(spacing: 10) {
            Button {
                showPlusNotice = true
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundColor(.white)
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(Color.white.opacity(0.10)))
                    .overlay(Circle().stroke(Theme.glassStroke, lineWidth: 1))
            }

            TextField("发消息给 Muse", text: $draft)
                .font(.body)
                .foregroundColor(.white)
                .submitLabel(.send)
                .focused($inputFocused)
                .onSubmit { sendDraft() }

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
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .glass(cornerRadius: 32)
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
        .padding(.top, 6)
    }

    private func sendDraft() {
        guard canSend else { return }
        state.send(text: draft)
        draft = ""
        inputFocused = true
    }
}

// MARK: - 单条消息

struct MessageRow: View {
    @EnvironmentObject private var state: AppState
    let message: RelayMessage

    var body: some View {
        if message.isProgress {
            progressRow
        } else if message.isUser {
            userRow
        } else {
            assistantRow
        }
    }

    private var progressRow: some View {
        HStack(spacing: 8) {
            ProgressView()
                .progressViewStyle(CircularProgressViewStyle(tint: .white.opacity(0.8)))
                .scaleEffect(0.7)
            Text(message.text)
                .font(.caption)
                .foregroundColor(.white.opacity(0.75))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .glass(cornerRadius: 16)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    private var userRow: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack {
                Spacer(minLength: 56)
                Text(displayText)
                    .font(.body)
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    .background(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .fill(Theme.brandGradient))
                    .overlay(
                        RoundedRectangle(cornerRadius: 22, style: .continuous)
                            .stroke(Color.white.opacity(0.35), lineWidth: 1))
                    .onTapGesture {
                        state.retry(message: message)
                    }
            }
            if !message.statusText.isEmpty {
                HStack(spacing: 4) {
                    if message.status == "replied" || message.status == "delivered" {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                    }
                    Text(message.statusText)
                        .font(.caption2)
                }
                .foregroundColor(message.status == "failed" ? .orange : .white.opacity(0.55))
                .padding(.trailing, 4)
            }
        }
    }

    private var assistantRow: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "sparkles")
                .font(.system(size: 16))
                .foregroundColor(.brandPink)
                .frame(width: 36, height: 36)
                .glass(cornerRadius: 18)

            VStack(alignment: .leading, spacing: 4) {
                Text(displayText)
                    .font(.body)
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    .glass(cornerRadius: 22)
                Text(timeText)
                    .font(.caption2)
                    .foregroundColor(.white.opacity(0.45))
                    .padding(.leading, 4)
            }

            Spacer(minLength: 40)
        }
    }

    private var displayText: String {
        switch message.type {
        case "text", "progress":
            return message.text
        case "image":
            return message.text.isEmpty ? "［图片，第二版支持查看］" : "［图片］\(message.text)"
        case "file":
            return message.text.isEmpty ? "［文件，第二版支持查看］" : "［文件］\(message.text)"
        case "voice":
            return message.text.isEmpty ? "［语音，第二版支持播放］" : "［语音］\(message.text)"
        default:
            return message.text.isEmpty ? "［暂不支持的消息类型：\(message.type)］" : message.text
        }
    }

    private var timeText: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: message.createdDate)
    }
}
