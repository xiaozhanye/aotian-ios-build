import Foundation
import Combine
import SwiftUI

struct Me: Equatable {
    var account: String
    var nickname: String
}

struct CreatedRoom: Equatable {
    var room: String
    var title: String
    var owner: String
    var expire: String
    var name: String
    var approve: Bool
    /// 创建时那个「入会时开启麦克风」开关：房主进这场会要不要开麦
    var wantMic: Bool = true
}

struct MeetingConfig: Equatable {
    var roomNo: String
    var name: String
    var wantMic: Bool
    var title: String = "会议室"
}

enum Route {
    case home
    case created(CreatedRoom)
    case meeting(MeetingConfig)
    /// 管理员：会议室选择（隐身模式）
    case stealth
    /// 管理员：隐身进入某一间会议室（网页会中）
    case stealthRoom(String)
}

/// 全局状态：登录态、页内路由、轻提示
@MainActor
final class AppStore: ObservableObject {
    @Published var route: Route = .home
    @Published var me: Me?
    @Published var toast: String?
    /// 当前登录的是后台管理员：不发会议、不入会，直接进「会议室选择」隐身查看全场
    @Published var isAdmin = false

    private var toastTask: Task<Void, Never>?
    private var wasLogged = false

    // 本地小存储（对齐安卓 SharedPreferences）
    private let defaults = UserDefaults.standard

    var nickname: String {
        get { defaults.string(forKey: "nickname") ?? "" }
        set { defaults.set(newValue, forKey: "nickname") }
    }

    var lastName: String {
        get { defaults.string(forKey: "lastName") ?? "" }
        set { defaults.set(newValue, forKey: "lastName") }
    }

    var lastRoom: String {
        get { defaults.string(forKey: "lastRoom") ?? "" }
        set { defaults.set(newValue, forKey: "lastRoom") }
    }

    /// 后台管理员会话 id：隐身参会要用它给网页端注入 PHPSESSID_adm
    var admSid: String {
        get { defaults.string(forKey: "admSid") ?? "" }
        set { defaults.set(newValue, forKey: "admSid") }
    }

    var adminName: String {
        get { defaults.string(forKey: "adminName") ?? "" }
        set { defaults.set(newValue, forKey: "adminName") }
    }

    // MARK: - 提示

    func showToast(_ text: String) {
        guard !text.isEmpty else { return }
        toastTask?.cancel()
        withAnimation(.easeOut(duration: 0.18)) { toast = text }
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeOut(duration: 0.2)) { self?.toast = nil }
            }
        }
    }

    // MARK: - 登录态

    /// 管理员身份落地：存会话 id、置标记，并直接进「会议室选择」
    private func applyAdmin(_ r: J) {
        let n = r.s("name").isEmpty ? "管理员" : r.s("name")
        if !r.s("adm_sid").isEmpty { admSid = r.s("adm_sid") }
        adminName = n
        isAdmin = true
        me = Me(account: n, nickname: n)
        wasLogged = true
        // 管理员登录后留在首页（首页会亮出「隐身模式」入口），不自动跳会议室选择
    }

    /// 退出管理员身份（保留普通登录态由 refreshMe 决定）
    func exitAdmin() {
        admSid = ""
        adminName = ""
        isAdmin = false
        goHome()
    }

    func refreshMe() async {
        let r = await Api.shared.me()
        // 管理员会话：不返回 user，返回 admin/adm_sid/name
        if r.ok, r.b("admin") {
            applyAdmin(r)
            return
        }
        if let user = r.obj("user"), r.ok {
            let nick = user.s("nickname").isEmpty ? user.s("account") : user.s("nickname")
            let info = Me(account: user.s("account"), nickname: nick)
            me = info
            if !nick.isEmpty { nickname = nick }
            wasLogged = true
            isAdmin = false
        } else {
            if wasLogged {
                let msg = r.s("msg").isEmpty ? "该账号已在其他设备登陆，请先退出后再登陆" : r.s("msg")
                showToast("登录已失效：" + msg)
            }
            me = nil
            wasLogged = false
            isAdmin = false
        }
    }

    func login(account: String, password: String) async -> (ok: Bool, msg: String, needForce: Bool) {
        let r = await Api.shared.login(account: account, password: password)
        if r.ok {
            if r.b("admin") {
                applyAdmin(r)
                return (true, "管理员登录成功", false)
            }
            if let u = r.obj("user") {
                let nick = u.s("nickname").isEmpty ? u.s("account") : u.s("nickname")
                me = Me(account: u.s("account"), nickname: nick)
                nickname = nick
            } else {
                await refreshMe()
            }
            wasLogged = true
            return (true, "登录成功", false)
        }
        let msg = r.s("msg").isEmpty ? "登录失败" : r.s("msg")
        return (false, msg, msg.contains("已在其他设备"))
    }

    func forceLogin(account: String, password: String) async -> (ok: Bool, msg: String) {
        let r = await Api.shared.forceLogin(account: account, password: password)
        if r.ok {
            if r.b("admin") {
                applyAdmin(r)
                return (true, "管理员已在本机登录")
            }
            if let u = r.obj("user") {
                let nick = u.s("nickname").isEmpty ? u.s("account") : u.s("nickname")
                me = Me(account: u.s("account"), nickname: nick)
                nickname = nick
            } else {
                await refreshMe()
            }
            wasLogged = true
            return (true, "已在本机登录")
        }
        return (false, r.s("msg").isEmpty ? "登录失败" : r.s("msg"))
    }

    func register(account: String, password: String, password2: String, nick: String) async -> (ok: Bool, msg: String) {
        let r = await Api.shared.register(account: account, password: password, password2: password2, nickname: nick)
        if r.ok {
            return (true, r.s("msg").isEmpty ? "注册成功，已自动登录" : r.s("msg"))
        }
        return (false, r.s("msg").isEmpty ? "注册失败" : r.s("msg"))
    }

    // MARK: - 发起会议

    func createRoom(title: String, approve: Bool, name: String, mode: String = "free", wantMic: Bool = true) async -> (room: CreatedRoom?, msg: String, needLogin: Bool) {
        let r = await Api.shared.openHost(title: title, approve: approve, name: name, mode: mode)
        if r.ok {
            let created = CreatedRoom(
                room: r.s("room"),
                title: r.s("title"),
                owner: r.s("owner"),
                expire: r.s("expire"),
                name: name,
                approve: approve,
                wantMic: wantMic
            )
            lastRoom = created.room
            if !name.isEmpty { nickname = name }
            /* 这个账号已经有一场会真在进行：服务端没换新号，把这场的号还回来了 */
            if r.i("reused") == 1 {
                showToast("这个账号已有一场会议在进行（会议号 " + created.room + "），已直接进入")
            }
            return (created, "", false)
        }
        return (nil, r.s("msg").isEmpty ? "创建失败" : r.s("msg"), r.b("need_login"))
    }

    // MARK: - 路由

    func goHome() {
        withAnimation(.easeInOut(duration: 0.2)) { route = .home }
    }

    func goMeeting(_ cfg: MeetingConfig) {
        lastRoom = cfg.roomNo
        withAnimation(.easeInOut(duration: 0.2)) { route = .meeting(cfg) }
    }

    /// 管理员：进「会议室选择」（隐身模式）
    func goStealth() {
        withAnimation(.easeInOut(duration: 0.2)) { route = .stealth }
    }

    /// 管理员：隐身进入某一间会议室
    func enterStealth(_ room: String) {
        guard !room.isEmpty else { return }
        withAnimation(.easeInOut(duration: 0.2)) { route = .stealthRoom(room) }
    }
}
