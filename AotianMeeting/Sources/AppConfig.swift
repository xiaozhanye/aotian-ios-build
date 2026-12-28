import Foundation

/// 服务端下发的文案 / 开关 / 参数（与安卓共用同一套 api/app_config.php）
///
/// 目的：后端改一句提示、调一个参数，iOS 不用重新打包上架。
/// 做法：本地 UserDefaults 存一份缓存，启动先读缓存；再带 ETag 静默刷新，304 就直接跳过。
@MainActor
final class AppConfig {

    static let shared = AppConfig()

    private var texts: [String: String] = [:]
    private var flags: [String: Bool] = [:]
    private var params: [String: Int] = [:]

    private var loading = false
    private let cacheKey = "app_config_json"
    private let etagKey = "app_config_etag"

    private init() {
        loadCache()
    }

    // MARK: - 取值（一律带默认值兜底，后台没配也照常可用）

    func text(_ key: String, _ def: String) -> String {
        let v = texts[key] ?? ""
        return v.isEmpty ? def : v
    }

    func flag(_ key: String, _ def: Bool) -> Bool {
        flags[key] ?? def
    }

    func num(_ key: String, _ def: Int) -> Int {
        let n = params[key] ?? def
        return n > 0 ? n : def
    }

    // MARK: - 加载 / 刷新

    /// 首页出现时调一次即可：缓存先用，网络慢慢刷
    func loadIfNeeded() {
        guard !loading else { return }
        loading = true
        Task {
            await refresh()
            loading = false
        }
    }

    private func loadCache() {
        guard let data = UserDefaults.standard.data(forKey: cacheKey),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        apply(obj)
    }

    private func apply(_ conf: [String: Any]) {
        if let t = conf["texts"] as? [String: Any] {
            texts = t.compactMapValues { $0 as? String }
        }
        if let f = conf["flags"] as? [String: Any] {
            flags = f.compactMapValues { v in
                if let b = v as? Bool { return b }
                return (v as? NSNumber)?.boolValue
            }
        }
        if let p = conf["params"] as? [String: Any] {
            params = p.compactMapValues { ($0 as? NSNumber)?.intValue }
        }
    }

    private func refresh() async {
        guard let url = URL(string: Api.base + "api/app_config.php") else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 6
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let etag = UserDefaults.standard.string(forKey: etagKey), !etag.isEmpty {
            req.setValue("\"\(etag)\"", forHTTPHeaderField: "If-None-Match")
        }
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse else { return }
            if http.statusCode == 304 { return }
            guard http.statusCode == 200 else { return }
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let conf = obj["config"] as? [String: Any] else { return }
            apply(conf)
            if let d = try? JSONSerialization.data(withJSONObject: conf) {
                UserDefaults.standard.set(d, forKey: cacheKey)
            }
            UserDefaults.standard.set(obj["etag"] as? String ?? "", forKey: etagKey)
        } catch {
            // 网络不好就继续用缓存，绝不影响开会
        }
    }
}
