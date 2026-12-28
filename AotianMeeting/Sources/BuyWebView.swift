import SwiftUI
import WebKit

/// 开通房号：App 内直接打开网页购买页（选套餐 → 支付 → 回显账号密码）
///
/// 房号是「自己买」的，不是管理员分配的。购买、支付、拿账号密码全走网页那一套，
/// App 只负责给它一个干净的容器，不跳外部浏览器（付款回来还得看订单页）。
struct BuyWebView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Text("开通房号")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(T.ink)

                Spacer()

                Button {
                    dismiss()
                } label: {
                    Text("关闭")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(T.brand)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(T.lite)
                        .clipShape(Capsule())
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 54)
            .background(Color.white)

            Divider()

            BuyWebContainer(url: Api.base + "buy.php?app=1")
                .background(T.bg)
        }
        .background(T.bg.ignoresSafeArea())
    }
}

private struct BuyWebContainer: UIViewRepresentable {
    let url: String

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []

        let web = WKWebView(frame: .zero, configuration: cfg)
        web.allowsBackForwardNavigationGestures = false
        web.backgroundColor = UIColor.white
        web.isOpaque = true

        if let u = URL(string: url) {
            /* 把 App 里已经登录的会话带进这个 WebView：
               页面右上角才会显示「当前登录 xxx」，而不是又让客户登录一次 */
            var cookies: [HTTPCookie] = []
            if let host = u.host {
                cookies = (HTTPCookieStorage.shared.cookies ?? []).filter { c in
                    let d = c.domain.hasPrefix(".") ? String(c.domain.dropFirst()) : c.domain
                    return !d.isEmpty && (host == d || host.hasSuffix("." + d))
                }
            }
            if cookies.isEmpty {
                load(web, u)
            } else {
                let g = DispatchGroup()
                let store = WKWebsiteDataStore.default().httpCookieStore
                for c in cookies {
                    g.enter()
                    store.setCookie(c) { g.leave() }
                }
                g.notify(queue: .main) { load(web, u) }
            }
        }
        return web
    }

    private func load(_ web: WKWebView, _ u: URL) {
        var req = URLRequest(url: u)
        req.timeoutInterval = 30
        web.load(req)
    }

    func updateUIView(_ web: WKWebView, context: Context) {}
}
