import SwiftUI

@MainActor
struct RootView: View {
    @EnvironmentObject private var store: AppStore
    @StateObject private var updater = UpdateChecker.shared

    var body: some View {
        ZStack {
            switch store.route {
            case .home:
                HomeView()
                    .transition(.opacity)
            case .created(let info):
                CreatedView(info: info)
                    .transition(.move(edge: .trailing))
            case .meeting(let cfg):
                MeetingView(cfg: cfg)
                    .transition(.opacity)
            case .stealth:
                StealthView()
                    .transition(.opacity)
            case .stealthRoom(let room):
                StealthWebView(room: room)
                    .transition(.move(edge: .trailing))
            }

            if let text = store.toast {
                VStack {
                    ToastBanner(text: text)
                        .padding(.horizontal, 24)
                    Spacer()
                }
                .zIndex(60)
                .allowsHitTesting(false)
            }
        }
        .background(T.bg.ignoresSafeArea())
        .task {
            // 远端文案/开关/参数：先读缓存，再后台刷新，后端改完不用重新装包
            AppConfig.shared.loadIfNeeded()
            await store.refreshMe()
            // 顺带查一次版本：后台改了版本号，老客户端下次打开就提示升级
            await UpdateChecker.shared.checkOnce()
        }
        .alert(updater.title, isPresented: $updater.show) {
            Button("立即升级") { updater.upgrade() }
            if !updater.force {
                Button("稍后", role: .cancel) {}
            }
        } message: {
            Text(updater.message)
        }
    }
}
