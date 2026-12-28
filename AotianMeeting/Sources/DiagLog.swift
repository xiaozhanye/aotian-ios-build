import Foundation
import UIKit

/// 会中关键节点上报（屏幕共享链路、断线重连、前后台切换）。
///
/// 为什么需要它：iOS 上出了问题只能靠 LiveKit 服务端日志猜，
/// 「扩展连上主 App 没有」「首帧到了没有」「屏幕轨发布没有」这些
/// 只有 App 自己知道。这里把它们发到 api/client_log.php，
/// 后台「链路诊断」页直接能看到，不用连 Xcode。
///
/// 设计原则：只发事件、合并成批、失败静默，绝不阻塞会中流程。
enum DiagLog {

    /// 进会时设置，随事件一起上报
    static var room = ""
    static var uid = ""

    private static let q = DispatchQueue(label: "cn.gzyzwk.meeting.diaglog")
    private static var buf: [[String: Any]] = []
    private static var timer: DispatchSourceTimer?

    private static let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 8
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    /// 记一条事件。tag 保持短小（如 share_begin / share_pub），msg 放诊断细节
    static func log(_ tag: String, _ msg: String = "") {
        q.async {
            buf.append(["t": String(tag.prefix(24)), "m": String(msg.prefix(200))])
            if buf.count >= 40 {
                flushLocked()
            } else {
                armLocked()
            }
        }
    }

    /// 立即把攒着的发出去（离开会议时调用，别把最后几条丢掉）
    static func flush() {
        q.async { flushLocked() }
    }

    /// 把「收到的共享画面」这一帧原图回传，存到服务端 storage/screenshots/。
    ///
    /// 为什么需要：画面小这件事查了十几轮，服务端只能看到尺寸和比例这些「元数据」，
    /// 到底是黑边没裁掉、帧被转了 90°、还是内容真的只有那么大，光靠元数据争不清。
    /// 直接把 iOS 拿到的这一帧存下来，看一眼就有结论，不再靠猜。
    static func shot(_ jpeg: Data, note: String) {
        let ver = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? ""
        let body: [String: Any] = [
            "room": room,
            "uid": uid,
            "ver": ver,
            "os": "ios " + UIDevice.current.systemVersion,
            "note": String(note.prefix(160)),
            "img": jpeg.base64EncodedString(),
        ]
        guard JSONSerialization.isValidJSONObject(body),
              let data = try? JSONSerialization.data(withJSONObject: body),
              let url = URL(string: Api.base + "api/screen_pix.php") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        session.dataTask(with: req).resume()
    }

    // 以下都在 q 上执行

    private static func armLocked() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 1.2)
        t.setEventHandler { flushLocked() }
        t.resume()
        timer = t
    }

    private static func flushLocked() {
        timer?.cancel()
        timer = nil
        guard !buf.isEmpty else { return }
        let ev = buf
        buf.removeAll(keepingCapacity: true)
        send(ev)
    }

    private static func send(_ ev: [[String: Any]]) {
        let ver = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? ""
        let body: [String: Any] = [
            "room": room,
            "uid": uid,
            "ver": ver,
            "os": "ios " + UIDevice.current.systemVersion,
            "ev": ev,
        ]
        guard JSONSerialization.isValidJSONObject(body),
              let data = try? JSONSerialization.data(withJSONObject: body),
              let url = URL(string: Api.base + "api/client_log.php") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        session.dataTask(with: req).resume()
    }
}
