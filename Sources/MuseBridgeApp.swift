import SwiftUI

@main
struct MuseBridgeApp: App {
    @StateObject private var state = AppState()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(state)
                .preferredColorScheme(.dark)
                // 分享扩展打开 musebridge://share 时导入分享内容。
                .onOpenURL { url in
                    state.handleShareURL(url)
                }
                .task {
                    await state.bootstrap()
                }
                .onChange(of: scenePhase) { phase in
                    switch phase {
                    case .active:
                        state.handleForeground()
                    case .background:
                        state.handleBackground()
                    default:
                        break
                    }
                }
        }
    }
}

struct ContentView: View {
    @EnvironmentObject private var state: AppState

    var body: some View {
        if state.isPaired {
            ChatView()
        } else {
            PairingView()
        }
    }
}
