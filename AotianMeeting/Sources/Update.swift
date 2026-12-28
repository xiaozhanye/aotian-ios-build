import Foundation
import SwiftUI
import UIKit

/// App 内升级提示（与安卓 Update.kt 同一套逻辑）
///
/// 每次冷启动查一次 `api/app_version.php?platform=ios`：
///   后台「客户端设置」里填的 iOS 最新版本号 → 与本机 CFBundleShortVersionString 比较，
///   低了就弹窗；点「立即升级」直接打开 OTA 清单（itms-services），
///   系统走覆盖安装，不用先删旧 App。
@MainActor
final class UpdateChecker: ObservableObject {

    static let shared = UpdateChecker()

    @Published var show = false
    @Published var title = ""
    @Published var message = ""
    @Published var force = false

    /// 启动页底部那行版本号用：已查过（查到结果了）／后台版本比本机新
    @Published var checkDone = false
    @Published var newerVersion = ""

    private var otaURL: URL?
    /// 同一次运行只弹一次，避免每次回首页都提醒
    private var checked = false

    private init() {}

    /// 本机版本号，如 1.29
    private var localVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? ""
    }

    /// 启动页底部那行：
    ///   版本 1.29 · 已是最新
    ///   版本 1.29 · 有新版本需要更新（用户点了「稍后」也保持这句，点一下能再弹）
    ///   没查到（断网）就只显示「版本 1.29」
    var footText: String {
        var s = "版本 \(localVersion)"
        if !newerVersion.isEmpty {
            s += " · 有新版本需要更新"
        } else if checkDone {
            s += " · 已是最新"
        }
        return s
    }

    /// 底部那行被点时再弹一次升级窗（用户之前点了「稍后」）
    func present() {
        guard otaURL != nil else { return }
        show = true
    }

    private func parts(_ v: String) -> [Int] {
        v.trimmingCharacters(in: .whitespaces)
            .split(whereSeparator: { $0 == "." || $0 == "-" || $0 == "_" })
            .map { Int($0) ?? 0 }
    }

    /// 远端版本是否比本机新（按点分数字比，1.10 > 1.9）
    private func isNewer(_ remote: String, than local: String) -> Bool {
        if remote.isEmpty { return false }
        if local.isEmpty { return true }
        let a = parts(remote), b = parts(local)
        for i in 0 ..< max(a.count, b.count) {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    /// 冷启动调一次
    func checkOnce() async {
        if checked { return }
        checked = true

        let j = await Api.shared.post("api/app_version.php", [
            "platform": "ios",
            "t": String(Int(Date().timeIntervalSince1970 * 1000))
        ])
        guard j.ok else { return }

        let ver = j.s("version").trimmingCharacters(in: .whitespaces)
        guard !ver.isEmpty else { return }
        checkDone = true
        guard isNewer(ver, than: localVersion) else { return }
        newerVersion = ver

        var ota = j.s("ota").trimmingCharacters(in: .whitespaces)
        if ota.isEmpty {
            ota = "itms-services://?action=download-manifest&url="
                + "https%3A%2F%2Fhuiyi.aotian.org%2Fdownload%2Fplist.php"
        }
        guard let url = URL(string: ota) else { return }

        let note = j.s("note").trimmingCharacters(in: .whitespaces)
        let minVer = j.s("min").trimmingCharacters(in: .whitespaces)
        let must = !minVer.isEmpty && isNewer(minVer, than: localVersion)

        let body = note.isEmpty
            ? "点「立即升级」会直接覆盖安装，账号、房间、聊天记录都不会丢。"
            : note

        otaURL = url
        force = must
        title = "发现新版本 \(ver)"
        message = "当前版本 \(localVersion)，最新版本 \(ver)。\n\n"
            + (must ? "这个版本需要升级后才能继续使用。\n\n" : "")
            + body
        show = true
    }

    func upgrade() {
        guard let otaURL else { return }
        UIApplication.shared.open(otaURL, options: [:], completionHandler: nil)
    }
}
