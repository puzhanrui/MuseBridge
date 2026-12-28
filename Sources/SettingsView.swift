import SwiftUI
import UIKit

struct SettingsView: View {
    @EnvironmentObject private var state: AppState
    @Environment(\.presentationMode) private var presentationMode

    @State private var relayDraft = ""
    @State private var relayMessage: String?
    @State private var showUnbindConfirm = false
    @State private var showStatus = false

    private var versionText: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(version) (\(build))"
    }

    var body: some View {
        NavigationView {
            ZStack {
                GlowBackground()
                ScrollView {

                    VStack(spacing: 18) {
                        usageCard
                        statusCard
                        reminderCard
                        relayCard
                        pairingCard
                        aboutCard
                    }
                    .frame(maxWidth: .infinity)
                    .padding(18)
                }
                // 点空白处/向下拖收回键盘（与聊天页同一桥接，按钮照常可点）。
                .background(KeyboardDismissTapInstaller {
                    UIApplication.shared.sendAction(
                        #selector(UIResponder.resignFirstResponder),
                        to: nil, from: nil, for: nil)
                })
            }
            .background(Color.pageBase.ignoresSafeArea())
            .navigationTitle("设置")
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
        .sheet(isPresented: $showStatus) {
            StatusView()
                .environmentObject(state)
        }
        .onAppear {
            Task { await state.refreshUsage() }
            state.refreshNotificationStatus()
            relayDraft = state.relayBaseURL
        }
        .alert(isPresented: $showUnbindConfirm) {
            Alert(
                title: Text("解除配对？"),
                message: Text("会清掉这台手机的设备令牌和本地消息缓存，回到配对页。重新配对需要 Muse 再次批准。"),
                primaryButton: .destructive(Text("解绑")) {
                    state.unbind()
                    presentationMode.wrappedValue.dismiss()
                },
                secondaryButton: .cancel(Text("取消")))
        }
    }


    /// 用量详情卡（v1.0.26，dong 定的位置 1）：每周用量、重置时间、
    /// 不过期额度。数字由 Muse 同步到中继，带更新时间，不装实时。
    private var usageCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("用量")
                    .font(.headline)
                    .foregroundColor(.white)
                Spacer()
                if let usage = state.usage {
                    Text("\(usage.updatedText) 更新")
                        .font(.caption2)
                        .foregroundColor(.white.opacity(0.45))
                }
            }
            if let usage = state.usage {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("本周已用")
                        .font(.subheadline)
                        .foregroundColor(.white.opacity(0.8))
                    Text("\(usage.weeklyUsedPercent)%")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundColor(.white)
                    Text("还剩 \(usage.weeklyLeftPercent)%")
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.55))
                }
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.white.opacity(0.15))
                        Capsule()
                            .fill(Theme.brandGradient)
                            .frame(width: max(6, geo.size.width * usage.weeklyFraction))
                    }
                }
                .frame(height: 8)
                if !usage.weeklyResetText.isEmpty {
                    usageRow("每周重置", "\(usage.weeklyResetText)")
                }
                if !usage.extraLeftText.isEmpty {
                    usageRow("不过期额度",
                             "还剩 \(usage.extraLeftText)"
                             + (usage.extraUsedPercent.map { " · 已用 \($0)%" } ?? ""))
                }
                Text("打开 App 或发消息后会自动刷新；快用完我也会在 App 里提醒你。")
                    .font(.caption2)
                    .foregroundColor(.white.opacity(0.45))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("用量还没同步过来，打开 App 等几秒或发一条消息就会刷新。")
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.55))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glass(cornerRadius: 22)
    }

    private func usageRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
                .font(.subheadline)
                .foregroundColor(.white.opacity(0.8))
            Spacer()
            Text(value)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.white)
                .lineLimit(1)
        }
    }

    private var statusCard: some View {
        Button {
            showStatus = true
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: 18))
                    .foregroundColor(.brandPink)
                    .frame(width: 38, height: 38)
                    .glassCircle()
                VStack(alignment: .leading, spacing: 3) {
                    Text("状态")
                        .font(.headline)
                        .foregroundColor(.white)
                    Text("中继连接、附件占用、日志与 Agent2API 域名可达")
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.55))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white.opacity(0.5))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(PlainButtonStyle())
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glass(cornerRadius: 22)
    }

    private var reminderCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("后台提醒")
                    .font(.headline)
                    .foregroundColor(.white)
                Spacer()
                Toggle("", isOn: Binding(
                    get: { state.backgroundReminderEnabled },
                    set: { state.setBackgroundReminder($0) }))
                    .labelsHidden()
                    .tint(.brandPink)
            }
            Text("打开后 App 切到后台也保持连接，Muse 发来新消息会弹通知，点通知回到 App。会费一点电，不用时可以关掉。")
                .font(.caption)
                .foregroundColor(.white.opacity(0.55))
                .fixedSize(horizontal: false, vertical: true)
            Text("通知权限：\(state.notificationAuthText) · \(state.keepAliveText)")
                .font(.caption.weight(.semibold))
                .foregroundColor(.white.opacity(0.8))
                .fixedSize(horizontal: false, vertical: true)
            if state.notificationAuthText.hasPrefix("未允许") {
                Button("去系统设置开启通知") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.brandPink)
            }
            Text("说明：这是本地通知不是真推送，靠后台保活连接；系统省电或长时间不用时保活可能被停，那时打开 App 才能看到新消息。")
                .font(.caption2)
                .foregroundColor(.white.opacity(0.45))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glass(cornerRadius: 22)
    }

    private var relayCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("中继地址")
                .font(.headline)
                .foregroundColor(.white)
            TextField(RelayClient.defaultBaseURL, text: $relayDraft)
                .font(.footnote)
                .foregroundColor(.white)
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)
                .keyboardType(.URL)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .glass(cornerRadius: 14)
            Text("默认地址一般不用改。改完保存后会立刻用新地址重连；如果新地址是另一台中继，需要重新配对。")
                .font(.caption)
                .foregroundColor(.white.opacity(0.55))
                .fixedSize(horizontal: false, vertical: true)
            if let relayMessage = relayMessage {
                Text(relayMessage)
                    .font(.caption)
                    .foregroundColor(.orange)
            }
            Button("保存中继地址") {
                saveRelay()
            }
            .font(.headline)
            .foregroundColor(.white)
            .padding(.horizontal, 20)
            .padding(.vertical, 11)
            .background(Capsule().fill(Theme.brandGradient))
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glass(cornerRadius: 22)
    }

    private var pairingCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("配对")
                .font(.headline)
                .foregroundColor(.white)
            HStack(spacing: 6) {
                Circle()
                    .fill(state.isPaired ? Color.green : Color.gray)
                    .frame(width: 8, height: 8)
                Text(state.isPaired ? "已配对，设备令牌保存在钥匙串" : "未配对")
                    .font(.subheadline)
                    .foregroundColor(.white.opacity(0.8))
            }
            Button("解除配对") {
                showUnbindConfirm = true
            }
            .font(.headline)
            .foregroundColor(.red)
            .padding(.horizontal, 20)
            .padding(.vertical, 11)
            .glass(cornerRadius: 22)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glass(cornerRadius: 22)
    }

    private var aboutCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("关于")
                .font(.headline)
                .foregroundColor(.white)
            Text("Muse（MuseBridge）版本 \(versionText)")
                .font(.subheadline)
                .foregroundColor(.white.opacity(0.8))
            Text("经自建中继和 Muse 对话。后台提醒打开后切后台也能收到通知；确认卡等审批仍需回网页处理。")
                .font(.caption)
                .foregroundColor(.white.opacity(0.55))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glass(cornerRadius: 22)
    }

    private func saveRelay() {
        let draft = RelayClient.normalizedBaseURL(relayDraft)
        guard RelayClient.isValidBaseURL(draft) else {
            relayMessage = "地址要以 https:// 或 http:// 开头。"
            return
        }
        relayMessage = "已保存，正在用新地址重连。"
        state.updateRelayBaseURL(draft)
    }
}
