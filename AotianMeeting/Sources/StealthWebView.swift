import SwiftUI
import WebKit

/// 管理员隐身会中：用网页会中页 + 隐藏参会人令牌（与网页端/安卓端同一套逻辑）
struct StealthWebView: View {
    @EnvironmentObject private var store: AppStore
    let room: String

    var body: some View {
        ZStack(alignment: .top) {
            StealthWebContainer(room: room, admSid: store.admSid)
                .ignoresSafeArea()

            HStack(spacing: 10) {
                Button {
                    store.goStealth()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 12, weight: .bold))
                        Text("会议室")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundColor(T.ink)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(T.card.opacity(0.94))
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(T.line, lineWidth: 1))
                }

                Spacer()

                HStack(spacing: 5) {
                    Image(systemName: "eye.fill")
                        .font(.system(size: 10, weight: .bold))
                    Text(room)
                        .font(.system(size: 12, weight: .heavy, design: .monospaced))
                }
                .foregroundColor(T.brand)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(T.card.opacity(0.94))
                .clipShape(Capsule())
                .overlay(Capsule().stroke(T.line, lineWidth: 1))
            }
            .padding(.horizontal, 12)
            .padding(.top, 4)
        }
        .background(T.dark.ignoresSafeArea())
    }
}

private struct StealthWebContainer: UIViewRepresentable {
    let room: String
    let admSid: String

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = []
        cfg.allowsAirPlayForMediaPlayback = true

        let web = WKWebView(frame: .zero, configuration: cfg)
        web.allowsBackForwardNavigationGestures = false
        web.scrollView.bounces = false
        web.isOpaque = false
        web.backgroundColor = UIColor(red: 0.06, green: 0.08, blue: 0.11, alpha: 1)

        guard let url = URL(string: Api.shared.auditJoinURL(room)) else { return web }
        var req = URLRequest(url: url)
        req.timeoutInterval = 30

        // 没有后台会话就直接开（服务端会按未登录处理），有就先把 PHPSESSID_adm 塞进 WebView
        let sid = admSid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sid.isEmpty else {
            web.load(req)
            return web
        }

        let props: [HTTPCookiePropertyKey: Any] = [
            .name: "PHPSESSID_adm",
            .value: sid,
            .domain: "huiyi.aotian.org",
            .path: "/",
            .secure: "TRUE",
            .expires: Date().addingTimeInterval(12 * 3600)
        ]
        if let cookie = HTTPCookie(properties: props) {
            web.configuration.websiteDataStore.httpCookieStore.setCookie(cookie) {
                DispatchQueue.main.async { web.load(req) }
            }
        } else {
            web.load(req)
        }
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}
}
