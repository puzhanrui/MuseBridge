import SwiftUI
import UIKit

struct PairingView: View {
    @EnvironmentObject private var state: AppState

    @State private var code: String?
    @State private var statusText = "正在获取配对码…"
    @State private var remainingText = ""
    @State private var isExpired = false
    @State private var attempt = 0
    @State private var relayDraft = ""
    @State private var relayError: String?

    var body: some View {
        ZStack {
            GlowBackground()
            ScrollView {
                VStack(spacing: 22) {
                    Spacer(minLength: 48)

                    Image(systemName: "sparkles")
                        .font(.system(size: 44, weight: .light))
                        .foregroundColor(.brandPink)
                        .frame(width: 92, height: 92)
                        .glassCircle()

                    VStack(spacing: 8) {
                        Text("Muse")
                            .font(.system(size: 34, weight: .semibold))
                            .foregroundColor(.white)
                        Text("先配对这台手机，之后就能在这里和 Muse 对话。")
                            .font(.subheadline)
                            .foregroundColor(.white.opacity(0.65))
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    if let notice = state.notice {
                        Text(notice)
                            .font(.footnote)
                            .foregroundColor(.orange)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity)
                            .glass(cornerRadius: 14)
                    }

                    VStack(spacing: 12) {
                        Text("配对码")
                            .font(.footnote)
                            .foregroundColor(.white.opacity(0.6))
                        if let code = code {
                            Text(code)
                                .font(.system(size: 52, weight: .bold, design: .rounded))
                                .foregroundColor(.white)
                                .tracking(8)
                                .lineLimit(1)
                                .minimumScaleFactor(0.6)
                        } else {
                            ProgressView()
                                .progressViewStyle(CircularProgressViewStyle(tint: .white))
                                .frame(height: 62)
                        }
                        Text("把这个码告诉 Muse 批准")
                            .font(.headline)
                            .foregroundColor(.white)
                        Text(statusText)
                            .font(.footnote)
                            .foregroundColor(.white.opacity(0.65))
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                        if !remainingText.isEmpty {
                            Text(remainingText)
                                .font(.caption)
                                .foregroundColor(.white.opacity(0.45))
                        }
                        if isExpired {
                            Button("重新获取配对码") {
                                attempt += 1
                            }
                            .font(.headline)
                            .foregroundColor(.white)
                            .padding(.horizontal, 22)
                            .padding(.vertical, 12)
                            .background(Capsule().fill(Theme.brandGradient))
                        }
                    }
                    .padding(.vertical, 24)
                    .padding(.horizontal, 20)
                    .frame(maxWidth: .infinity)
                    .glass(cornerRadius: 26)

                    VStack(alignment: .leading, spacing: 10) {
                        Text("中继地址")
                            .font(.footnote)
                            .foregroundColor(.white.opacity(0.6))
                        TextField(RelayClient.defaultBaseURL, text: $relayDraft)
                            .font(.footnote)
                            .foregroundColor(.white)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                            .keyboardType(.URL)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .glass(cornerRadius: 14)
                        if let relayError = relayError {
                            Text(relayError)
                                .font(.caption)
                                .foregroundColor(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Button("保存地址并重新获取配对码") {
                            saveRelayAndRestart()
                        }
                        .font(.subheadline)
                        .foregroundColor(.brandPink)
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .glass(cornerRadius: 22)

                    Spacer(minLength: 32)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 22)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            // 点空白处/向下拖收回键盘（与聊天页同一桥接，按钮照常可点）。
            .background(KeyboardDismissTapInstaller {
                UIApplication.shared.sendAction(
                    #selector(UIResponder.resignFirstResponder),
                    to: nil, from: nil, for: nil)
            })
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.pageBase.ignoresSafeArea())
        .onAppear {
            if relayDraft.isEmpty {
                relayDraft = state.relayBaseURL
            }
        }
        .task(id: attempt) {
            await runPairing()
        }
    }

    private func saveRelayAndRestart() {
        let draft = RelayClient.normalizedBaseURL(relayDraft)
        guard RelayClient.isValidBaseURL(draft) else {
            relayError = "地址要以 https:// 或 http:// 开头。"
            return
        }
        relayError = nil
        state.updateRelayBaseURL(draft)
        attempt += 1
    }

    private func runPairing() async {
        code = nil
        isExpired = false
        remainingText = ""
        statusText = "正在获取配对码…"

        let client = RelayClient(baseURLString: state.relayBaseURL)
        let start: PairStartResponse
        do {
            start = try await client.pairStart(deviceName: UIDevice.current.name)
        } catch is CancellationError {
            return
        } catch {
            statusText = error.localizedDescription
            isExpired = true
            return
        }

        code = start.code
        statusText = "等待批准中…批准后会自动进入聊天。"

        var tick = 0
        while !Task.isCancelled {
            let remaining = Int(start.expiresAt - Date().timeIntervalSince1970)
            if remaining <= 0 {
                isExpired = true
                remainingText = ""
                statusText = "配对码已过期，请重新获取。"
                return
            }
            remainingText = String(format: "配对码 %d:%02d 后过期", remaining / 60, remaining % 60)

            if tick % 3 == 0 {
                do {
                    let result = try await client.pairStatus(
                        pairId: start.pairId, claimSecret: start.claimSecret)
                    switch result.status {
                    case "approved":
                        if let token = result.deviceToken {
                            state.completePairing(deviceToken: token)
                            return
                        }
                        statusText = "已批准，但没拿到设备令牌，请重新获取配对码。"
                        isExpired = true
                        return
                    case "expired", "revoked":
                        isExpired = true
                        remainingText = ""
                        statusText = "配对码已过期，请重新获取。"
                        return
                    default:
                        break
                    }
                } catch is CancellationError {
                    return
                } catch let error as RelayError {
                    // 区分网络/HTTP/解码，不再笼统说连接失败（v1.0.1 掩盖了真因）
                    switch error {
                    case .network:
                        statusText = "连不上中继，正在重试…（网络）"
                    case .http(let status, _):
                        statusText = "中继返回错误（\(status)），正在重试…"
                    case .decode:
                        statusText = "中继返回的数据看不懂，正在重试…（解码）"
                    case .badBaseURL:
                        statusText = "中继地址不正确，请检查下方地址。"
                    }
                } catch {
                    statusText = "连接中继失败，正在重试…"
                }
            }

            tick += 1
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }
}
