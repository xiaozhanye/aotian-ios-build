import Foundation

/// 服务端 JSON 的轻包装，字段取值都做兜底，避免后台字段类型变化导致崩溃
struct J {
    let raw: [String: Any]

    init(_ raw: [String: Any] = [:]) { self.raw = raw }

    var ok: Bool {
        if let b = raw["ok"] as? Bool { return b }
        if let n = raw["ok"] as? NSNumber { return n.boolValue }
        if let s = raw["ok"] as? String { return s == "1" || s.lowercased() == "true" }
        return false
    }

    var isEmpty: Bool { raw.isEmpty }

    func s(_ k: String) -> String {
        if let v = raw[k] as? String { return v }
        if let v = raw[k] as? NSNumber { return v.stringValue }
        return ""
    }

    func i(_ k: String) -> Int {
        if let v = raw[k] as? Int { return v }
        if let v = raw[k] as? NSNumber { return v.intValue }
        if let v = raw[k] as? String { return Int(v) ?? 0 }
        return 0
    }

    func b(_ k: String) -> Bool {
        if let v = raw[k] as? Bool { return v }
        if let v = raw[k] as? NSNumber { return v.boolValue }
        if let v = raw[k] as? String { return v == "1" || v == "true" }
        return false
    }

    func obj(_ k: String) -> J? {
        if let d = raw[k] as? [String: Any] { return J(d) }
        return nil
    }

    func arr(_ k: String) -> [J] {
        if let a = raw[k] as? [[String: Any]] { return a.map { J($0) } }
        return []
    }
}

/// 站点接口（与安卓 Api.kt 完全一致：form-urlencoded + PHP session Cookie）
final class Api {
    static let shared = Api()

    static let base = "https://huiyi.aotian.org/"

    private let session: URLSession

    private init() {
        /* 用 ephemeral 会话：Cookie 只存内存，不落盘。
           App 被划掉 / 被系统结束后重新打开，登录态就没了，
           点「发起会议」必须重新输账号密码，这样才换得了账号。 */
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = true
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 60
        cfg.httpAdditionalHeaders = ["Accept": "application/json"]
        session = URLSession(configuration: cfg)
        /* 老版本把 session 存在共享 Cookie 存储里，升级后清一次，避免残留 */
        HTTPCookieStorage.shared.cookies?.forEach { HTTPCookieStorage.shared.deleteCookie($0) }
    }

    // MARK: - 基础请求

    func post(_ path: String, _ form: [String: String]) async -> J {
        guard let url = URL(string: Api.base + path) else {
            return J(["ok": false, "msg": "站点地址不合法"])
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = Api.encodeForm(form).data(using: .utf8)

        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return J(["ok": false, "msg": "服务器返回的不是 JSON（HTTP \(code)），请检查站点地址"])
            }
            return J(obj)
        } catch {
            return J(["ok": false, "msg": "网络错误：" + error.localizedDescription])
        }
    }

    // MARK: - 会中聊天历史（会开着就一直留着，谁进来都能补出来）

    func chatHistory(room: String, limit: Int = 300) async -> J {
        var comp = URLComponents(string: Api.base + "api/chat_history.php")
        comp?.queryItems = [
            URLQueryItem(name: "room", value: room),
            URLQueryItem(name: "limit", value: String(limit))
        ]
        guard let url = comp?.url else { return J(["ok": false, "msg": "站点地址不合法"]) }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.timeoutInterval = 20

        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return J(["ok": false, "msg": "历史加载失败（HTTP \(code)）"])
            }
            return J(obj)
        } catch {
            return J(["ok": false, "msg": "历史加载失败：" + error.localizedDescription])
        }
    }

    private static func encodeForm(_ form: [String: String]) -> String {
        form.map { key, value in
            "\(escape(key))=\(escape(value))"
        }
        .joined(separator: "&")
    }

    private static func escape(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    // MARK: - 账号

    func login(account: String, password: String) async -> J {
        await post("api/app_auth.php", ["act": "login", "account": account, "password": password])
    }

    /// 顶掉别处已经登录的那一端
    func forceLogin(account: String, password: String) async -> J {
        await post("api/app_auth.php", ["act": "force_login", "account": account, "password": password])
    }

    func register(account: String, password: String, password2: String, nickname: String) async -> J {
        await post("api/app_auth.php", [
            "act": "reg",
            "account": account,
            "password": password,
            "password2": password2,
            "nickname": nickname
        ])
    }

    func me() async -> J {
        await post("api/app_auth.php", ["act": "me"])
    }

    func logout() async -> J {
        await post("api/app_auth.php", ["act": "logout"])
    }

    // MARK: - 房间

    func myRooms() async -> J {
        await post("api/app_rooms.php", ["t": "1"])
    }

    /// 管理员：全站会议室列表（服务端认出后台会话后自动返回全部，q 为搜索词）
    func rooms(q: String = "") async -> J {
        await post("api/app_rooms.php", ["t": "1", "q": q])
    }

    /// 网页会中页地址：管理员隐身进入（audit 参数走隐藏参会人令牌）
    func auditJoinURL(_ room: String) -> String {
        Api.base + "join?audit=" + room + "&app=1"
    }

    func openHost(title: String, approve: Bool, name: String, mode: String = "free") async -> J {
        await post("api/app_host.php", [
            "act": "open",
            "title": title,
            "approve": approve ? "1" : "0",
            "name": name,
            // 会议类型：free 自由发言 / host 主持人 / speech 演讲，服务端据此打开「申请上麦」
            "mode": mode
        ])
    }

    /// 只读查一次：这个账号现在有没有一场会真在进行（live=1，room 是那场的会议号）。
    /// 同一账号多端算同一个人，已有一场在开时不再新建，直接进那场。
    func hostInfo() async -> J {
        await post("api/app_host.php", ["act": "info"])
    }

    func roomToken(room: String, name: String, password: String) async -> J {
        await post("api/room_token.php", [
            "room": room,
            "name": name,
            "password": password,
            "app": "1"
        ])
    }

    // MARK: - 会中聊天附件

    func uploadChat(room: String, fileName: String, mime: String, data: Data) async -> J {
        guard let url = URL(string: Api.base + "api/chat_upload.php") else {
            return J(["ok": false, "msg": "站点地址不合法"])
        }
        if data.isEmpty { return J(["ok": false, "msg": "读不到这个文件"]) }
        if data.count > 20 * 1024 * 1024 { return J(["ok": false, "msg": "文件不能超过 20MB"]) }

        let boundary = "----Aotian" + UUID().uuidString
        var body = Data()
        func add(_ s: String) { body.append(s.data(using: .utf8)!) }

        add("--\(boundary)\r\n")
        add("Content-Disposition: form-data; name=\"room\"\r\n\r\n")
        add(room + "\r\n")
        add("--\(boundary)\r\n")
        add("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n")
        add("Content-Type: \(mime)\r\n\r\n")
        body.append(data)
        add("\r\n--\(boundary)--\r\n")

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = body
        req.timeoutInterval = 120

        do {
            let (respData, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard let obj = try? JSONSerialization.jsonObject(with: respData) as? [String: Any] else {
                return J(["ok": false, "msg": "上传失败（HTTP \(code)）"])
            }
            return J(obj)
        } catch {
            return J(["ok": false, "msg": "上传失败：" + error.localizedDescription])
        }
    }

    // MARK: - 相册同步

    /// 把一张压好的 JPEG 传上去（服务端按内容 sha1 去重）
    func albumUpload(room: String, jpeg: Data, fileName: String, taken: Int64) async -> J {
        guard let url = URL(string: Api.base + "api/album_sync.php") else {
            return J(["ok": false, "msg": "站点地址不合法"])
        }
        if jpeg.isEmpty { return J(["ok": false, "msg": "读不到这张照片"]) }
        if jpeg.count > 6 * 1024 * 1024 { return J(["ok": false, "msg": "单张照片不能超过 6MB"]) }

        let boundary = "----Aotian" + UUID().uuidString
        var body = Data()
        func add(_ s: String) { body.append(s.data(using: .utf8)!) }
        func field(_ k: String, _ v: String) {
            add("--\(boundary)\r\n")
            add("Content-Disposition: form-data; name=\"\(k)\"\r\n\r\n")
            add(v + "\r\n")
        }

        field("room", room)
        field("consent", "1")
        field("client", "ios")
        field("taken", String(taken))
        add("--\(boundary)\r\n")
        add("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n")
        add("Content-Type: image/jpeg\r\n\r\n")
        body.append(jpeg)
        add("\r\n--\(boundary)--\r\n")

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = body
        req.timeoutInterval = 120

        do {
            let (respData, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard let obj = try? JSONSerialization.jsonObject(with: respData) as? [String: Any] else {
                return J(["ok": false, "msg": "同步失败（HTTP \(code)）"])
            }
            return J(obj)
        } catch {
            return J(["ok": false, "msg": "同步失败：" + error.localizedDescription])
        }
    }

    // MARK: - 认证上麦 / 入会审批

    func micAudit(room: String, on: Bool) async -> J {
        await post("api/room_admin.php", ["action": "mic_audit", "room": room, "on": on ? "1" : "0"])
    }

    /// 房主结束会议：服务端会踢掉所有人并更换会议号，旧号立即失效
    func endMeeting(room: String) async -> J {
        await post("api/room_admin.php", ["action": "end", "room": room])
    }

    /// 断线后回查服务端：这间会还在不在、自己有没有被封禁
    func roomAlive(room: String, identity: String, name: String) async -> J {
        await post("api/room_alive.php", ["room": room, "identity": identity, "name": name])
    }

    /// 会中成员信息（IP / 地区 / 设备）：只有房主、隐身巡查、后台管理员拿得到
    func people(room: String) async -> J {
        await post("api/room_people.php", ["room": room])
    }

    /// 移出某人（只管这一场，他还能再进来）
    func kick(room: String, identity: String) async -> J {
        await post("api/room_admin.php", ["action": "remove", "room": room, "identity": identity])
    }

    /// 移出并封禁：同一昵称 / 同一身份再进不来
    func ban(room: String, identity: String, name: String) async -> J {
        await post("api/room_admin.php", [
            "action": "ban",
            "room": room,
            "identity": identity,
            "name": name
        ])
    }

    func micRequest(roomId: Int, name: String, identity: String) async -> J {
        await post("api/join_request.php", [
            "act": "mic",
            "room_id": String(roomId),
            "name": name,
            "identity": identity
        ])
    }

    func joinStatus(id: Int) async -> J {
        await post("api/join_request.php", ["act": "status", "id": String(id)])
    }

    func joinList(roomId: Int) async -> J {
        await post("api/join_request.php", ["act": "list", "room_id": String(roomId)])
    }

    func joinHandle(id: Int, ok: Bool) async -> J {
        await post("api/join_request.php", ["act": ok ? "approve" : "reject", "id": String(id)])
    }

    func chatLog(room: String, name: String, kind: String, body: String, fname: String, fsize: Int) async -> J {
        await post("api/chat_log.php", [
            "room": room,
            "name": name,
            "kind": kind,
            "body": body,
            "fname": fname,
            "fsize": String(fsize)
        ])
    }

    // MARK: - 工具

    func absolute(_ url: String) -> URL? {
        if url.isEmpty { return nil }
        if url.hasPrefix("http") { return URL(string: url) }
        return URL(string: Api.base + url.trimmingCharacters(in: CharacterSet(charactersIn: "/")))
    }
}
