import Foundation
import Combine
import UIKit
import AVFoundation
import AudioToolbox
import LiveKit

struct MeetingTile: Identifiable {
    let id: String
    let name: String
    let isMe: Bool
    let micOn: Bool
    let speaking: Bool
    let track: VideoTrack?

    var initial: String {
        let first = name.trimmingCharacters(in: .whitespacesAndNewlines).first
        return first.map { String($0).uppercased() } ?? "?"
    }
}

struct ChatItem: Identifiable {
    let id = UUID()
    let name: String
    let text: String
    let isMine: Bool
    let imageURL: URL?
    let fileURL: URL?
    let fileName: String
    /// 视频附件：会中直接内联播放，不跳浏览器
    var videoURL: URL? = nil
}

struct AuditItem: Identifiable {
    let id: Int
    let name: String
    let isMic: Bool
}

/// 会中成员的联网信息（只有房主拉得到）
struct MemberInfo {
    var ip = ""
    var geo = ""
    var device = ""
    var ua = ""
}

/// 会中逻辑：令牌、LiveKit 连接、成员宫格、聊天、屏幕共享、审批
@MainActor
final class MeetingModel: NSObject, ObservableObject {

    let cfg: MeetingConfig

    @Published var connecting = true
    @Published var connected = false
    @Published var status: String? = "正在获取入会令牌…"
    @Published var failed: String?

    /// 服务端判定「这会已经结束」或「我被踢了」时的标题；非 nil 即弹全屏提示并回首页
    @Published var kicked: String?
    /// 全屏提示下的说明文字
    @Published var kickedNote = ""

    @Published var tiles: [MeetingTile] = []
    @Published var micOn = false
    @Published var micGiven = false
    /// 会议类型带来的麦权：need_mic=1（主持人/演讲模式）时参会者要先申请上麦，房主豁免
    @Published var needMic = false
    @Published var micApproved = false
    /// free / host / speech：演讲模式参会者连申请都被拒，只能等房主让麦
    @Published var roomMode = "free"
    /// 正在等房主批的上麦申请 id（>0 表示「待批准」）
    @Published var micAskId = 0
    /// 上麦申请过程里要给用户看的一句话（视图层弹 toast）
    @Published var micTip: String?
    /// 同一公网 IP 下这场会里还有几台设备（服务端 room_token 返回的 same_ip）
    @Published var sameIpOthers = 0
    @Published var broadcasting = false
    /// 已经把系统选择器拉起来了，正在等用户确认共享
    @Published var shareWait = false
    /// 本机正在共享的画面（用于自己先看一眼，确认采到了）
    @Published var localShare: VideoTrack?
    /// 共享失败等需要提示给用户的一句话
    @Published var shareMsg: String?
    @Published var elapsed = 0

    @Published var roomTitle: String
    @Published var hostName = ""
    @Published var isHost = false

    @Published var chat: [ChatItem] = []
    /// 有人在聊天里 @ 了我：tick 变化时界面弹提示并轻震
    @Published var mentionTick = 0
    @Published var mentionWho = ""
    @Published var remoteScreen: VideoTrack?
    @Published var screenOwner = ""
    /// 远端共享画面比例（宽/高）。用来把深色卡片贴成画面比例，两侧不再留深色空档。
    /// 0 = 还不知道（按整块舞台摆）
    @Published var remoteScreenAspect: CGFloat = 0
    /// 远端共享**真实解码帧**的宽高比（由 ScreenProbe 从每一帧里读）。
    /// 这个才是摆卡片该用的比例：track.aspectRatio 有时和真实帧对不上（安卓投屏尤其明显）。
    @Published var screenFrameAspect: CGFloat = 0
    /// 只用来避免同一路共享把诊断日志刷爆
    private var screenAspectLogged: CGFloat = 0
    /// 挂在远端共享轨上的真实帧探针
    private var screenProbe: ScreenProbe?
    private weak var screenProbeTrack: VideoTrack?
    /// 这路共享是哪个端发出来的（令牌 metadata 里的 platform：web / android / ios / app）
    /// 版式方向必须按它判定：手机投屏一律竖屏、电脑投屏才是横屏，不能只凭画面比例猜。
    @Published var remoteScreenPlatform = ""
    @Published var pendingAudit: AuditItem?

    /// 成员 IP / 地区 / 设备（identity → 信息），只对房主/巡查有值
    @Published var people: [String: MemberInfo] = [:]
    /// 拉成员信息失败时的一句话
    @Published var peopleMsg: String?

    private var room: Room?
    private var roomId = 0
    private var myName: String

    /// 自己的显示名（给聊天 @ 高亮用）
    var selfName: String { myName }

    /// 可 @ 的人：会里其他人 + 所有人
    var mentionNames: [String] {
        var out: [String] = []
        if let room {
            for (_, p) in room.remoteParticipants {
                let nm = (p.name ?? p.identity?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !nm.isEmpty && !out.contains(nm) { out.append(nm) }
            }
        }
        out.append("所有人")
        return out
    }
    private var identity = ""
    private var timer: Timer?
    private var auditTask: Task<Void, Never>?
    private var broadcastSub: AnyCancellable?
    private var stopped = false
    /// 「这间会还在不在」的轮询计数与在途标记（每 8 秒问一次）
    private var aliveTick = 0
    private var aliveBusy = false

    /// 后台保活用：入会时的连接参数，断线后自己重连要用
    private var savedUrl = ""
    private var savedToken = ""
    private var savedRoomOptions: RoomOptions?
    /// 音频会话看护：切桌面、被别人 App 抢占音频后自动抢回来。
    /// iOS 判定「能不能在后台活着」看的是有没有音频在跑，
    /// 音频一被中断、App 就会在几分钟内被挂起，表现就是共享屏幕自己停。
    private var audioWatch: Timer?
    private var audioObservers: [NSObjectProtocol] = []
    /// 音频会话是否被别的 App 中断过（AVAudioSession 没有公开的 isActive，只能自己记）
    private var audioInterrupted = false
    private var reconnectTries = 0

    init(cfg: MeetingConfig) {
        self.cfg = cfg
        self.myName = cfg.name
        self.roomTitle = cfg.title
        super.init()
        /* 协助状态机在 AssistCenter 里，把它推过来的变化镜像成 @Published，
           SwiftUI 只观察 MeetingModel 一个对象，避免嵌套 ObservableObject 不刷新的坑。 */
        assist.onUpdate = { [weak self] in self?.syncAssist() }
    }

    /// 会中「协助」：iOS 只能当协助方，代码见 RemoteAssist.swift
    let assist = AssistCenter()
    @Published private(set) var assistRole: AssistCenter.Role = .none
    @Published private(set) var assistPeerName = ""
    @Published private(set) var assistIncoming: AssistCenter.Incoming?
    /// 一次性提示，View 消费后置空
    @Published var assistNote: String?

    private func syncAssist() {
        if assistRole != assist.role { assistRole = assist.role }
        if assistPeerName != assist.peerName { assistPeerName = assist.peerName }
        if assistIncoming != assist.incoming { assistIncoming = assist.incoming }
        if assistNote != assist.note { assistNote = assist.note }
    }

    // MARK: - 连接

    func start() async {
        status = "正在获取入会令牌…"

        // 音频会话必须在连会之前配好：只有 .voiceChat 模式才会启用 iOS 的
        // 硬件回声消除（AEC），否则外放时自己的喇叭声会被麦克风收回来，
        // 对方听到的就是他自己的回音。微信 / 腾讯会议都是这么做的。
        configureAudioSession()

        // 「远端优先」发送闸门：远端说话时把本地上行压到 5%，本机开口立即放开。
        // 硬件 AEC 只消得掉自己喇叭那一路，同房间另一台设备外放的残余回声靠这层补。
        AudioManager.shared.capturePostProcessingDelegate = EchoGate.shared
        EchoGate.shared.refreshHeadset()

        let r = await Api.shared.roomToken(room: cfg.roomNo, name: cfg.name, password: "")
        guard r.ok else {
            fail(r.s("msg").isEmpty ? "进不去这个会议，请核对会议号" : r.s("msg"))
            return
        }

        let url = r.s("url")
        let token = r.s("token")
        guard !url.isEmpty, !token.isEmpty else {
            fail("服务端没返回会议地址，请联系管理员")
            return
        }

        roomId = r.i("room_id")
        identity = r.s("me")
        myName = r.s("name").isEmpty ? cfg.name : r.s("name")
        DiagLog.room = cfg.roomNo
        DiagLog.uid = identity
        DiagLog.log("enter", "token ok \(myName)")
        isHost = r.s("role") == "admin"
        if !r.s("title").isEmpty { roomTitle = r.s("title") }
        hostName = r.s("owner")
        sameIpOthers = r.i("same_ip")
        // 主办人/演讲模式：need_mic=1，参会者必须申请上麦；房主自己豁免
        needMic = r.i("need_mic") == 1
        micApproved = !needMic || isHost
        roomMode = r.s("mode").isEmpty ? "free" : r.s("mode")

        status = "正在连接会议服务器…"

        let rm = Room(delegate: self)
        room = rm

        // 屏幕共享统一由我们自己发布（见 publishShareTrack），
        // 关掉 SDK 的自动发布，避免同一 source 被两条路径重复发布/互相覆盖。
        BroadcastManager.shared.shouldPublishTrack = false

        // 系统广播面板不靠 SDK 的 App Group socket，这里只借它的 picker；
        // 扩展采到的画面走 127.0.0.1 回环 TCP 回来（见 ShareReceiver）。

        // 只走 ReplayKit 系统广播（BroadcastUpload.appex）：这样共享的是「整个屏幕」，
        // 切到桌面、别的 App 都能看到。iOS 27 的进程内 ScreenCaptureKit 也关掉，
        // 免得两台机器上出现两种不同的选择面板。
        let shareOptions = ScreenShareCaptureOptions(
            dimensions: .h1080_169,
            fps: 15,
            showCursor: true,
            appAudio: false,
            useBroadcastExtension: true,      // 走系统广播 + 我们的扩展
            useScreenCaptureKit: false,       // 不用进程内采集，避免只采到自己
            includeCurrentApplication: false, // 只共享本 App 的画面 = 无限镜像，必须关掉
            excludeWindowIDs: []
        )
        /* adaptiveStream 必须关掉：1.67 之前是 true，
           而我们的自绘 layer 没法给 SDK 报「控件尺寸」（adaptiveStreamSize 只能是 .zero），
           SDK 就按最小的那层去订阅；再叠加丢包时的带宽降档，共享画面经常只到 1200×540，
           中间真正的手机内容只有两百多像素宽，铺到手机上就是一片糊。
           这是观会场景，一共就一两路视频，不差这点带宽，直接固定订阅最高层。 */
        let roomOptions = RoomOptions(
            defaultScreenShareCaptureOptions: shareOptions,
            adaptiveStream: false,
            dynacast: true
        )

        do {
            try await rm.connect(url: url,
                                 token: token,
                                 roomOptions: roomOptions)
        } catch {
            fail("连接失败：" + error.localizedDescription)
            return
        }

        // 记住连接参数：切到桌面后连接被系统掐掉时，靠这几个值自己重连回来
        savedUrl = url
        savedToken = token
        savedRoomOptions = roomOptions
        reconnectTries = 0

        /* 进会开麦：只有「房主」和「自由发言房间」才允许一进来就开。
           主持人 / 演讲模式的参会者（micApproved=false）必须先过房主那一关，
           否则会出现 1.63 之前那种自相矛盾：按钮显示「麦克风」已开，其实按模式就不该能说，
           点一下才退回去显示「申请上麦 / 仅主持人」。 */
        let autoMic = cfg.wantMic && micApproved
        do {
            _ = try await rm.localParticipant.setMicrophone(enabled: autoMic)
            micOn = autoMic
        } catch {
            micOn = false
        }

        connected = true
        connecting = false
        status = nil
        // 连上以后把 room / 身份交给协助模块，它自己用数据通道收发
        assist.attach(room: rm, myId: identity, myName: myName)
        refresh()
        startTimer()
        startAudioWatch()
        observeBroadcast()

        if isHost { startAuditPolling() }
        if chat.isEmpty { loadChatHistory() }
    }

    /// 会前配置音频会话：.playAndRecord + .voiceChat = 走系统硬件回声消除通道。
    /// 不配这一句，iOS 不会启用 voice processing，外放时必然有回音。
    private func configureAudioSession(mix: Bool = false) {
        let session = AVAudioSession.sharedInstance()
        var opts: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetooth]
        if mix {
            // 屏幕共享期间要加 .mixWithOthers：
            // 用户在抖音/视频号里刷视频时，那些 App 会独占音频把我们的会话打断，
            // 一旦被打断，我们就没有后台执行权了 → 主 App 被挂起 →
            // 帧通道停收、心跳停发 → 观众端画面定格，随后判定掉线。
            // 混音模式下两边可以同时出声，我们也就能一直在后台活着。
            opts.insert(.mixWithOthers)
        }
        // voiceChat + mixWithOthers 在部分系统版本上会报不支持，
        // 依次退到 videoChat、default，保证共享期间一定有能混音的可用配置。
        var modes: [AVAudioSession.Mode] = [.voiceChat]
        if mix { modes = [.voiceChat, .videoChat, .default] }
        for m in modes {
            do {
                try session.setCategory(.playAndRecord, mode: m, options: opts)
                try? session.setPreferredIOBufferDuration(0.01)
                try session.setActive(true)
                audioInterrupted = false
                NSLog("[AotianAudio] 音频会话已配置 playAndRecord/%@%@",
                      m.rawValue, mix ? " + mixWithOthers" : "")
                return
            } catch {
                NSLog("[AotianAudio] 配置 %@%@ 失败：%@",
                      m.rawValue, mix ? "+mix" : "", error.localizedDescription)
            }
        }
        // 全都失败：至少保证不把麦克风搞哑
        try? session.setCategory(.playAndRecord, mode: .voiceChat,
                                 options: [.defaultToSpeaker, .allowBluetooth])
        try? session.setActive(true)
        audioInterrupted = false
    }

    private func fail(_ message: String) {
        failed = message
        status = nil
        connecting = false
    }

    // MARK: - 音频会话看护 / 后台自救

    /// iOS 的后台规则是「有音频在跑才可以一直活着」。
    /// 会议里切到桌面后，只要有别的 App 抢走音频（刷视频、听歌、来电），
    /// AVAudioSession 就会被系统中断，而且**不会自己恢复**；
    /// 音频一停，App 在几分钟内被挂起 → WebRTC 心跳停 → 服务器判定断线
    /// → 屏幕共享扩展也连不上主 App，整个广播就自己停了。
    /// 这里做三件事：中断结束立刻抢回音频、每 20 秒自检一次、连接断了自动重连。
    private func startAudioWatch() {
        installAudioObservers()
        audioWatch?.invalidate()
        audioWatch = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.ensureAudioSession() }
        }
        audioWatch?.tolerance = 5
    }

    private func ensureAudioSession() {
        guard !stopped else { return }
        // 共享期间每 20 秒兜底重设一次：别的 App 抢音频后系统不会替我们恢复，
        // 会话一失效 App 就没有后台执行权了。
        if audioInterrupted || broadcasting {
            NSLog("[AotianAudio] 重新激活音频会话（共享中=%@）", broadcasting ? "是" : "否")
            configureAudioSession(mix: broadcasting)
        }
    }

    private func installAudioObservers() {
        guard audioObservers.isEmpty else { return }
        let center = NotificationCenter.default

        audioObservers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let raw = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt) ?? 0
            Task { @MainActor in
                guard let self, !self.stopped else { return }
                if raw == AVAudioSession.InterruptionType.ended.rawValue {
                    NSLog("[AotianAudio] 音频中断结束，重新激活会话")
                    self.audioInterrupted = false
                    self.configureAudioSession(mix: self.broadcasting)
                    if !self.connected { await self.autoReconnect() }
                } else {
                    NSLog("[AotianAudio] 音频被别的 App 抢走，等它结束")
                    self.audioInterrupted = true
                }
            }
        })

        audioObservers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.stopped else { return }
                self.ensureAudioSession()
                // 后台被挂起过、连接已经断了：回到前台立刻自己连回去，别让用户手动重进
                if !self.connected, self.reconnectTries < 3 {
                    await self.autoReconnect()
                }
            }
        })

        // 前后台切换是「屏享为什么会停」的头号嫌疑，单独记下来
        audioObservers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            DiagLog.log("app_bg", "主 App 进入后台")
            DiagLog.flush()
        })

        audioObservers.append(center.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            DiagLog.log("app_fg", "主 App 回到前台")
        })
    }

    /// 断线自救：用入会时那套 url/token 重新连，最多 3 次，避免死循环。
    func autoReconnect() async {
        guard !stopped, !connected, !savedUrl.isEmpty,
              let rm = room, let opts = savedRoomOptions else { return }
        reconnectTries += 1
        NSLog("[AotianAudio] 尝试重连会议（第 %d 次）", reconnectTries)
        DiagLog.log("reconnect", "第 \(reconnectTries) 次")
        configureAudioSession(mix: broadcasting)
        do {
            try await rm.connect(url: savedUrl, token: savedToken, roomOptions: opts)
            NSLog("[AotianAudio] 重连成功")
            connected = true
            status = nil
            reconnectTries = 0
            // 重连回来是全新的 session，麦克风要自己重新打开，否则别人听不到你说话
            if cfg.wantMic && micApproved { _ = try? await rm.localParticipant.setMicrophone(enabled: true) }
            refresh()
            if chat.isEmpty { loadChatHistory() }
        } catch {
            NSLog("[AotianAudio] 重连失败：%@", error.localizedDescription)
            status = "网络波动，正在重连…"
        }
    }

    // MARK: - 成员

    private func identityOf(_ p: Participant) -> String {
        p.identity?.stringValue ?? "anon"
    }

    private func displayName(_ p: Participant) -> String {
        let n = p.name ?? ""
        return n.isEmpty ? identityOf(p) : n
    }

    private func cameraTrack(_ p: Participant) -> VideoTrack? {
        for pub in p.trackPublications.values {
            if pub.source == .screenShareVideo { continue }
            if pub.kind == .video, !pub.isMuted, let track = pub.track as? VideoTrack {
                return track
            }
        }
        return nil
    }

    func refresh() {
        guard let room else { return }

        var list: [MeetingTile] = []

        let local = room.localParticipant
        list.append(MeetingTile(id: identityOf(local),
                                name: displayName(local),
                                isMe: true,
                                micOn: local.isMicrophoneEnabled(),
                                speaking: local.isSpeaking,
                                track: nil))

        var remotes: [MeetingTile] = []
        for (_, p) in room.remoteParticipants {
            remotes.append(MeetingTile(id: identityOf(p),
                                       name: displayName(p),
                                       isMe: false,
                                       micOn: p.isMicrophoneEnabled(),
                                       speaking: p.isSpeaking,
                                       track: cameraTrack(p)))
        }
        list.append(contentsOf: remotes.sorted { $0.name < $1.name })
        tiles = list

        // 远端屏幕共享（本机共享时本地没有可渲染画面）
        var found: (VideoTrack, String, String)?
        /* 正在协助某人：舞台必须锁在他的画面上，别被别人的共享抢走 */
        let forced = assist.role == .controller ? assist.peerId : ""
        if !forced.isEmpty {
            for (_, p) in room.remoteParticipants where identityOf(p) == forced {
                for pub in p.trackPublications.values where pub.source == .screenShareVideo {
                    if pub.isMuted { continue }
                    if let track = pub.track as? VideoTrack {
                        found = (track, displayName(p), platformOf(p))
                        break
                    }
                }
            }
        }
        if found == nil {
            for (_, p) in room.remoteParticipants {
                for pub in p.trackPublications.values where pub.source == .screenShareVideo {
                    if pub.isMuted { continue }
                    if let track = pub.track as? VideoTrack {
                        found = (track, displayName(p), platformOf(p))
                        break
                    }
                }
                if found != nil { break }
            }
        }
        remoteScreen = found?.0
        screenOwner = found?.1 ?? ""
        if let plat = found?.2, plat != remoteScreenPlatform { remoteScreenPlatform = plat }
        attachScreenProbe(to: remoteScreen)
        refreshScreenAspect()

        // 本机共享状态：以「自己的屏幕共享出版物」为准；广播已在跑但还没发布时也算共享中
        var mySharePub: TrackPublication?
        for pub in local.trackPublications.values where pub.source == .screenShareVideo {
            mySharePub = pub
            break
        }
        if let pub = mySharePub, !pub.isMuted, let track = pub.track as? VideoTrack {
            localShare = track
        } else {
            localShare = nil
        }
        broadcasting = localShare != nil || mySharePub != nil
    }

    // MARK: - 成员信息（房主可看 IP / 地区 / 设备，并可移出、封禁）

    /// 拉一遍成员信息；房主打开成员面板时每 5 秒刷一次
    func loadPeople() async {
        let r = await Api.shared.people(room: cfg.roomNo)
        if stopped { return }
        if !r.ok {
            people = [:]
            peopleMsg = r.s("msg").isEmpty ? "读取成员信息失败" : r.s("msg")
            return
        }
        peopleMsg = nil
        var map: [String: MemberInfo] = [:]
        for o in r.arr("people") {
            map[o.s("identity")] = MemberInfo(ip: o.s("ip"),
                                              geo: o.s("geo"),
                                              device: o.s("device"),
                                              ua: o.s("ua"))
        }
        people = map
    }

    /// 移出：只踢这一场，他还能用同一账号重新进来
    func kick(identity: String) async -> String {
        let r = await Api.shared.kick(room: cfg.roomNo, identity: identity)
        if r.ok { refresh() }
        return r.s("msg").isEmpty ? (r.ok ? "已移出该成员" : "移出失败") : r.s("msg")
    }

    /// 移出并封禁：同一昵称 / 同一身份都进不来
    func ban(identity: String, name: String) async -> String {
        let r = await Api.shared.ban(room: cfg.roomNo, identity: identity, name: name)
        if r.ok { refresh() }
        return r.s("msg").isEmpty ? (r.ok ? "已移出并封禁" : "封禁失败") : r.s("msg")
    }

    // MARK: - 麦克风

    func toggleMic() async {
        guard let room, connected else { return }
        // 主持人 / 演讲模式：参会者点麦克风先「申请上麦」，房主同意后再开。
        // 演讲模式更严：连申请都没有，只能等房主「认证让麦」
        if !micOn && needMic && !micApproved {
            if roomMode == "speech" {
                micTip = "演讲模式只有主持人能发言，需要说话请让房主「认证让麦」"
                return
            }
            Task { await askMicPermission() }
            return
        }
        let target = !micOn
        do {
            _ = try await room.localParticipant.setMicrophone(enabled: target)
            micOn = target
            if micOn { micGiven = false }
            refresh()
        } catch {
            // 静默失败时给个可见反馈由视图层提示
        }
    }

    /// 主持人 / 演讲模式的「申请上麦」：提交后每 2 秒问一次结果。
    /// 和网页端 join.php 的 requestMic/checkMicAsk 走同一套接口。
    func askMicPermission() async {
        guard connected else { return }
        if micAskId > 0 {
            micTip = "已经申请了，等房主同意"
            return
        }
        micTip = "正在申请上麦…"
        let r = await Api.shared.micRequest(roomId: roomId, name: myName, identity: identity)
        guard r.ok else {
            micTip = r.s("msg").isEmpty ? "申请失败，检查一下网络" : r.s("msg")
            return
        }
        if r.b("free") {
            micApproved = true
            await openMic()
            return
        }
        let jid = r.i("id")
        guard jid > 0 else {
            micTip = "申请失败，请稍后再点一次"
            return
        }
        micAskId = jid
        micTip = "已申请上麦，等房主同意"
        while connected && !stopped && micAskId == jid {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let s = await Api.shared.joinStatus(id: jid)
            guard s.ok else {
                micAskId = 0
                break
            }
            switch s.i("status") {
            case 1:
                micAskId = 0
                micApproved = true
                micTip = "房主已同意，正在打开麦克风"
                await openMic()
                return
            case 2:
                micAskId = 0
                micTip = "房主没有同意上麦"
                return
            default:
                break
            }
        }
        micAskId = 0
    }

    private func openMic() async {
        guard let room else { return }
        do {
            _ = try await room.localParticipant.setMicrophone(enabled: true)
            micOn = true
            micGiven = false
            refresh()
        } catch {
        }
    }

    /// 认证让麦：静音但不断线
    func giveMic() async {
        guard let room, connected else { return }
        do {
            _ = try await room.localParticipant.setMicrophone(enabled: false)
            micOn = false
            micGiven = true
            refresh()
        } catch {
        }
    }

    func restoreMic() async {
        guard let room, connected else { return }
        do {
            _ = try await room.localParticipant.setMicrophone(enabled: true)
            micOn = true
            micGiven = false
            refresh()
        } catch {
        }
    }

    // MARK: - 屏幕共享
    //
    // 链路（不依赖 App Groups，任何证书签出来都能用）：
    //   点按钮 → 主 App 在 127.0.0.1:58923 起监听，并先建一条「空」BufferCapturer 轨道
    //   → 弹系统广播面板（RPSystemBroadcastPickerView）→ 用户选「宝付会议」→「开始直播」
    //   → 系统拉起 BroadcastUpload.appex → 扩展把整屏画面缩到长边 1440，
    //      优先 VideoToolbox 硬编 H.264（不可用时回退 JPEG），经回环 TCP 发回主 App
    //   → 主 App 用 VT 硬解（JPEG 则软解）回 CVPixelBuffer 喂给轨道，发布到 LiveKit。
    //
    // 相比 LiveKit 自带的 App Group socket 方案，唯一差别是「管道」换成了 TCP，
    // 所以企业签证书不给 application-groups 也能整屏共享；扩展依旧只编码不推流，内存安全。

    /// 当前这次共享的现场信息，出错时带上，避免只看到一句“没权限”
    @Published var shareDiag = ""
    /// 共享过程的阶段提示（等待系统确认 / 已开始推流 / 失败原因）
    @Published var shareStage = ""

    private var shareReceiver: ShareReceiver?
    private var shareTrack: LocalVideoTrack?
    private var sharePub: LocalTrackPublication?
    private var sharePublishing = false
    /// 1.85：正在启动共享（面板已弹、还没出画面）。
    /// 没有这个闸门时，用户连点「共享屏幕」会同时跑起多份 startShare——
    /// 1.84 真机日志里 09:57:21 那一刻 share_begin / share_listen_ok / share_panel
    /// 各打了 3 次，就是三份流程同时在进行：三个 NWListener 都绑在 127.0.0.1:58923
    /// （allowLocalEndpointReuse = true），扩展的字节被内核分给了三个 socket，
    /// 每份都只拿到半截 H.264 流 → 谁都解不出帧，发布也失败。
    private var shareStarting = false
    /// 启动代次：每次真正开始/取消都 +1，老的那份跑到一半发现代次变了就自己退出
    private var shareGen = 0
    /// 最近一次发布失败的原始原因（带进 share_pub_fail 日志，别再只有一句“没能发布”）
    private var sharePublishError = ""
    private var shareWatch: Task<Void, Never>?
    /// 帧探针：数「真正进了 WebRTC 编码器」的帧，和收到的帧数对比定位卡顿位置
    private let shareTap = ShareTap()
    /// 自动重建轨道（自愈）的次数，一次共享最多 3 次，避免死循环
    private var shareRepubs = 0
    /// 上一次收尾的时间点：立刻再点共享时系统那边广播还没收干净，
    /// 需要等一小会儿再弹面板（1.80 真机日志里「停掉马上再点」那一次 11 秒 0 帧就是这么来的）
    private var lastShareEndAt: Date?

    func toggleScreenShare() {
        if broadcasting {
            stopShare()
        } else if shareStarting {
            // 1.85：启动过程中再点，**不再**当成“取消重来”。
            // 以前这里会把正在等画面的那份作废、再起一份新的，连点三次就有三份
            // 流程抢同一个端口，谁也收不全画面（1.84 真机日志的现场）。
            // 现在直接忽略，等面板/画面自己走完；要取消就点系统面板的取消。
            DiagLog.log("share_ignore_tap", "启动中又点了共享屏幕，已忽略（防止多份流程抢端口）")
        } else if shareWait {
            // 等待中再点一次 = 放弃等待并收尾
            shareWait = false
            shareGen += 1
            Task { await cancelPendingShare() }
        } else {
            shareStarting = true
            shareGen += 1
            let gen = shareGen
            Task { await startShare(gen: gen) }
        }
    }

    /// 采集现场诊断：包名 / 扩展是否在包里 / 帧通道是否在监听
    private func collectShareDiag() -> String {
        let bundleId = Bundle.main.bundleIdentifier ?? "-"
        var extPath = "未找到"
        if let plugins = Bundle.main.builtInPlugInsPath {
            let p = plugins + "/BroadcastUpload.appex"
            extPath = FileManager.default.fileExists(atPath: p) ? "已嵌入" : "缺失"
        }
        let df = DateFormatter()
        df.dateFormat = "MM-dd HH:mm:ss"
        let channel = shareReceiver == nil ? "未开启" : "监听中"
        return "包名 \(bundleId)｜扩展 \(extPath)｜帧通道 \(channel)｜系统 \(UIDevice.current.systemVersion)｜\(df.string(from: Date()))"
    }

    private func startShare(gen: Int) async {
        defer {
            if gen == shareGen { shareStarting = false }
        }
        guard let room, connected else {
            shareMsg = "还没连上会议，先等会议连上再共享"
            return
        }
        // 上一次收尾没跑干净（异常退出/连点）就主动清一次，
        // 以前这里直接 return，用户点了第二次没反应，只能杀掉 App 重进
        if shareReceiver != nil || sharePub != nil || shareTrack != nil {
            DiagLog.log("share_restart", "发现上次残留，先收尾再重新开始")
            await teardownShare()
        }

        // 刚停掉又马上点开始：系统那边广播还在收尾（扩展进程没退干净），
        // 这时候弹面板点了「开始直播」不会拉起扩展，表现就是「等了十几秒别人的画面还是黑的，
        // 得退出来再点第二次才成功」。等它收干净再来（只在这个很近的窗口里等）。
        if let endAt = lastShareEndAt {
            let gap = Date().timeIntervalSince(endAt)
            if gap < 6 {
                let wait = 4.0 - gap
                if wait > 0 {
                    DiagLog.log("share_cooldown", String(format: "距上次收尾 %.1fs，等 %.1fs 再弹面板", gap, wait))
                    shareStage = "上一次共享刚结束，正在准备…"
                    try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                    guard gen == shareGen else { return }
                }
            }
        }

        shareMsg = nil
        shareDiag = collectShareDiag()
        DiagLog.log("share_begin", shareDiag)

        // 扩展必须在包里，否则只剩「只采本 App」的内核采集（照镜子）
        let extOK: Bool = {
            guard let plugins = Bundle.main.builtInPlugInsPath else { return false }
            return FileManager.default.fileExists(
                atPath: plugins + "/BroadcastUpload.appex/BroadcastUpload"
            ) || FileManager.default.fileExists(atPath: plugins + "/BroadcastUpload.appex")
        }()
        guard extOK else {
            shareMsg = "这个安装包缺少屏幕共享扩展（BroadcastUpload.appex），只能采到本 App 画面。请用带扩展的包重装。"
            DiagLog.log("share_no_ext", shareDiag)
            return
        }
        DiagLog.log("share_ext_ok", shareDiag)

        // ① 先建轨道但先不发布：BufferCapturer 必须先有帧才能发布，否则发布会超时
        let track = await LocalVideoTrack.createBufferTrack(
            name: "screen",
            source: .screenShareVideo,
            options: BufferCaptureOptions(dimensions: .h1080_169, fps: 20),
            reportStatistics: true
        )
        shareTrack = track
        let capturer = track.capturer as? BufferCapturer
        // 探针挂到本地轨道上：数「真正交给 WebRTC 编码器」的帧
        shareTap.reset()
        shareRepubs = 0
        track.add(videoRenderer: shareTap)

        // ② 起回环 TCP 监听，把收到的帧喂进轨道
        let receiver = ShareReceiver()
        receiver.onFrame = { pixelBuffer, rotation in
            capturer?.capture(pixelBuffer,
                              timeStampNs: VideoCapturer.createTimeStampNs(),
                              rotation: rotation)
        }
        receiver.onConnectionChange = { [weak self] up in
            NSLog("[AotianShare] 扩展连接状态：%@", up ? "已连上" : "已断开")
            DiagLog.log("share_conn", up ? "扩展连上主 App" : "扩展断开")
            Task { @MainActor in
                guard let self else { return }
                if up {
                    // 接回来了：把「断开/停住」的提示清掉，共享继续
                    if self.shareStage.hasPrefix("画面通道短暂断开") || self.shareStage.hasPrefix("画面停住了") {
                        self.shareStage = ""
                    }
                    return
                }
                guard self.sharePub != nil else { return }
                // 扩展断开不等于共享结束。主 App 被系统挂起过、切到桌面、
                // 系统调度扩展时都会断一下，以前这里直接收摊（还发 Darwin 通知让系统停广播），
                // 用户看到的就是「切到桌面一会儿，共享自己停了」。
                // 现在给 60 秒宽限，等扩展自己连回来。
                self.shareStage = "画面通道短暂断开，正在等扩展接回来…"
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard self.sharePub != nil else { return }
                if self.shareReceiver?.isConnected == true {
                    self.shareStage = ""
                    NSLog("[AotianShare] 扩展 20 秒内已接回，共享继续")
                    return
                }
                try? await Task.sleep(nanoseconds: 40_000_000_000)
                guard self.sharePub != nil, self.shareReceiver?.isConnected != true else { return }
                NSLog("[AotianShare] 60 秒内扩展一直没回来，判定广播已结束")
                await self.teardownShare()
                self.shareMsg = "屏幕共享已停止（系统收掉了广播）"
                self.refresh()
            }
        }
        do {
            try receiver.start()
        } catch {
            shareMsg = "帧通道起不来（端口被占用？）：\(error.localizedDescription)"
            DiagLog.log("share_listen_fail", error.localizedDescription)
            shareTrack = nil
            return
        }
        shareReceiver = receiver
        DiagLog.log("share_listen_ok", "127.0.0.1:58923")
        shareDiag = collectShareDiag()

        // ③ 弹系统广播面板
        //
        // 关键：用户点完面板往往直接上滑回桌面。等首帧 + 发布这段只有几十秒，
        // 但如果没有后台任务凭据，系统会立刻把主 App 挂起，帧通道就废了，
        // 表现就是「点了开始共享，别人一直看不到画面」。
        let bg = BgBox()
        bg.id = UIApplication.shared.beginBackgroundTask(withName: "aotian-share-publish") {
            if bg.id != .invalid {
                UIApplication.shared.endBackgroundTask(bg.id)
                bg.id = .invalid
            }
        }
        defer {
            if bg.id != .invalid {
                UIApplication.shared.endBackgroundTask(bg.id)
                bg.id = .invalid
            }
        }

        shareWait = true
        shareStage = "点屏幕上出现的「开始共享」按钮 → 选「宝付会议」→「开始直播」"

        // 面板必须在前台弹；用户点了共享又立刻回桌面的话，系统会静默不显示，
        // 表现就是「点了没反应 / 白屏」，这里直接中止并给一句人话。
        guard UIApplication.shared.applicationState == .active else {
            await teardownShare()
            DiagLog.log("share_bg", "准备弹面板时已在后台，已中止")
            shareMsg = "刚才切到后台了，请回到会议界面里再点「共享屏幕」"
            return
        }
        // 1.82：换掉 LiveKit 自带的面板（不挂窗口，第一次常弹不出来，等于要点两次）
        SharePicker.present()

        // ④ 等第一帧 → 一拿到帧就发布（最长 90 秒）
        //
        // 1.84：这里**不再**程序化补点面板。1.83 的自动补点会把用户正在选的
        // 「应用选择」面板顶掉，等于怎么点都起不来（真机反馈：「变成应用选择以后更不行了」）。
        // 1.85：把「等帧」和「发布」合成一个循环——只要帧来了就当场发布，发布失败
        // 就隔一会儿重试（最多 6 次），不再像 1.84 那样等满 45 秒才试两次然后收摊。
        let deadline = Date().addingTimeInterval(90)
        var published = false
        var publishTries = 0
        var lastTry: Date = .distantPast
        var loggedFirst = false
        sharePublishError = ""
        while shareWait, Date() < deadline, gen == shareGen {
            if receiver.frames > 0 {
                if !loggedFirst {
                    loggedFirst = true
                    DiagLog.log("share_first_frame", "帧数 \(receiver.frames)")
                    // 扩展已连上、画面在来了：把「开始共享」按钮撤掉，别再挡会中界面
                    SharePicker.dismiss()
                }
                if Date().timeIntervalSince(lastTry) > 1.5 {
                    lastTry = Date()
                    publishTries += 1
                    shareStage = "已收到画面，正在发布…（第 \(publishTries) 次）"
                    published = await publishShareTrack()
                    if published { break }
                    if publishTries >= 6 { break }
                }
            }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        shareWait = false
        shareStage = ""

        guard gen == shareGen else {
            // 中途被取消（用户点了停止/重新开始），这份流程直接退场，别动别人的现场
            DiagLog.log("share_gen_abort", "启动流程被取消，已退出")
            return
        }

        guard receiver.frames > 0 else {
            await teardownShare()
            DiagLog.log("share_noframe", "90s 内 0 帧，扩展没送帧")
            shareMsg = "90 秒内没收到扩展的画面：可能你在系统面板里点了取消，或者系统没拉起扩展。\(shareDiag)"
            return
        }
        guard published else {
            await teardownShare()
            DiagLog.log("share_pub_fail", "发布 \(publishTries) 次都失败：\(sharePublishError)")
            shareMsg = "屏幕轨道没能发布进会议（\(sharePublishError)），请重试"
            return
        }

        broadcasting = true
        configureAudioSession(mix: true)
        refresh()
        ShareKeepAlive.shared.start()
        DiagLog.log("share_pub_ok", "sid \(sharePub?.sid.stringValue ?? "-")")
        shareMsg = "屏幕共享已开始，其他人现在能看到你的屏幕"
        NSLog("[AotianShare] 共享成功 sid=%@ %@", sharePub?.sid.stringValue ?? "-", shareDiag)
        startShareWatch(receiver)
    }

    /// 建轨道发布；只有拿到有效 publication（有 track、SID 非空）才算成功
    private func publishShareTrack() async -> Bool {
        guard let room, let track = shareTrack, !sharePublishing else { return false }
        sharePublishing = true
        defer { sharePublishing = false }

        do {
            // 屏幕共享按「腾讯会议口径」限码：20 帧 / 2.8Mbps 上限。
            //
            // 关键（1.81）：**关掉 simulcast**。
            // 1.80 真机在媒体节点上留下的日志是：
            //   WARN simulcast codec without mime type   track.cid 的 mime 是空的
            //   INFO falling back to alternative video codec  video/ → video/VP8
            // 也就是「声明了 2 层 simulcast 却没说清编码」，服务端只能退到 VP8，
            // 结果安卓端只解出开头一秒画面就冻住（SDP/层协商对不上）。
            // 屏幕内容本来也不需要分层（要的就是那一份原分辨率），单层最稳。
            // 关键（1.82）：**必须显式指定编码**。
            // LiveKit Swift 的 addTrack 请求里那条 simulcastCodecs 用的是
            // `videoPublishOptions.preferredCodec`，不给就是空串；服务端看到空 mime 只能
            // 打一条 `simulcast codec without mime type` 再 `falling back to alternative
            // video codec: video/ → video/VP8`。1.81 真机日志（广州节点 07:54:53）依旧如此，
            // 说明问题不在 simulcast 开关上。这里直接钉成 VP8：安卓/网页的订阅端本来就按
            // VP8 解，服务端也不用再猜。
            let opts = VideoPublishOptions(
                encoding: VideoEncoding(maxBitrate: 2_800_000, maxFps: 20),
                simulcast: false,
                preferredCodec: .vp8
            )
            let pub = try await room.localParticipant.publish(videoTrack: track, options: opts)
            guard pub.track != nil, !pub.sid.stringValue.isEmpty else {
                sharePublishError = "发布返回空 track 或空 SID"
                NSLog("[AotianShare] 发布结果无效：track 缺失或 SID 为空")
                return false
            }
            sharePub = pub
            NSLog("[AotianShare] 屏幕轨道已发布 sid=%@", pub.sid.stringValue)
            return true
        } catch {
            sharePublishError = error.localizedDescription
            DiagLog.log("share_pub_try", "发布抛错：\(error.localizedDescription)")
            NSLog("[AotianShare] 发布屏幕轨道抛错：%@", error.localizedDescription)
            return false
        }
    }

    /// 共享中盯帧（1.82）：既报诊断数字，也在「帧到了但进不了 WebRTC」时自动重建轨道。
    ///
    /// 1.81 真机留下的关键矛盾：iOS 这边 15 秒里解出 96 帧（有画面），
    /// 安卓端却在 1~2 秒后定格——说明帧到了主 App，但没被 WebRTC 编出去。
    /// 这里用 ShareTap 数「进编码器的帧」，和收到的帧一比就知道是不是这一段断的。
    private func startShareWatch(_ receiver: ShareReceiver) {
        shareWatch?.cancel()
        shareWatch = Task { [weak self] in
            var last = receiver.frames
            var stalled = 0
            var prevRx = receiver.frames
            var prevTap = 0
            var fpsRxBase = receiver.frames
            var fpsTapBase = 0
            var fpsBaseAt = Date()
            var blindChecks = 0

            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let self else { return }

                let now = receiver.frames
                let tap = self.shareTap.count
                let rxDelta = now - prevRx
                let tapDelta = tap - prevTap
                prevRx = now
                prevTap = tap

                // 每 15 秒把两个速率都打出来：外面那个是「收到多少」，里面那个是「编出去多少」
                let span = Date().timeIntervalSince(fpsBaseAt)
                if span >= 15 {
                    DiagLog.log("share_fps", String(format: "收到 %.1ffps（%.1fs 共 %d 帧）", Double(now - fpsRxBase) / span, span, now - fpsRxBase))
                    DiagLog.log("share_enc_fps", String(format: "进编码器 %.1ffps（%.1fs 共 %d 帧）", Double(tap - fpsTapBase) / span, span, tap - fpsTapBase))
                    // 1.83：把「字节 / 帧头 / 解出 / 解码出错 / 丢帧」一起报上来，
                    // 这样卡住时到底是通道死了还是硬解死了，一眼能看出来。
                    DiagLog.log("share_dec", receiver.statsText)
                    fpsRxBase = now
                    fpsTapBase = tap
                    fpsBaseAt = Date()
                }

                // 连续两个 3 秒窗口「收到了帧，编码器一帧没进」→ 重建轨道自愈
                if rxDelta > 2, tapDelta == 0 {
                    blindChecks += 1
                    DiagLog.log("share_blind", "3 秒收到 \(rxDelta) 帧、进编码器 0 帧")
                    if blindChecks >= 2 {
                        blindChecks = 0
                        if self.broadcasting, self.shareRepubs < 3 {
                            await self.selfHealShare()
                            prevRx = receiver.frames
                            prevTap = self.shareTap.count
                        }
                    }
                } else if tapDelta > 0 {
                    if blindChecks > 0 { DiagLog.log("share_blind_ok", "编码器恢复进帧") }
                    blindChecks = 0
                }

                if now == last {
                    stalled += 1
                    if stalled == 2 {
                        // 1.83：分清两种「停住」——
                        //   字节还在来 = 解不出来（由 ShareReceiver 的看门狗重置解码器 + 要关键帧）
                        //   字节也停了 = 主 App 被系统挂起/扩展被系统收了
                        let flowing = receiver.isFlowing
                        DiagLog.log("share_stall", "6 秒没有新帧｜字节在来=\(flowing ? 1 : 0)｜\(receiver.statsText)")
                        self.shareStage = flowing
                            ? "画面卡了一下，正在自动恢复…"
                            : "画面停住了：系统可能把会议 App 挂起了，回前台一下就能恢复"
                    }
                } else {
                    stalled = 0
                    if self.shareStage.hasPrefix("画面停住了") || self.shareStage.hasPrefix("画面卡了一下") {
                        self.shareStage = ""
                    }
                    last = now
                }
            }
        }
    }

    /// 帧到了却没进 WebRTC 编码器（LiveKit 的 VideoCapturer 会因为
    /// 「上一帧还没处理完」一直丢新帧，一旦卡住不会自己恢复）：
    /// 干脆换一条轨道重新发布，安卓/网页会重新订阅，画面立刻回来。
    private func selfHealShare() async {
        guard broadcasting, connected, let room, let receiver = shareReceiver, !sharePublishing else { return }
        shareRepubs += 1
        DiagLog.log("share_repub", "重建屏幕轨道（第 \(shareRepubs) 次）")

        if let pub = sharePub {
            try? await room.localParticipant.unpublish(publication: pub)
        }
        sharePub = nil
        shareTrack = nil

        let track = await LocalVideoTrack.createBufferTrack(
            name: "screen",
            source: .screenShareVideo,
            options: BufferCaptureOptions(dimensions: .h1080_169, fps: 20),
            reportStatistics: true
        )
        shareTrack = track
        let capturer = track.capturer as? BufferCapturer
        shareTap.reset()
        track.add(videoRenderer: shareTap)
        receiver.onFrame = { pixelBuffer, rotation in
            capturer?.capture(pixelBuffer,
                              timeStampNs: VideoCapturer.createTimeStampNs(),
                              rotation: rotation)
        }

        if await publishShareTrack() {
            DiagLog.log("share_repub_ok", "已重新发布 \(sharePub?.sid.stringValue ?? "-")")
        } else {
            DiagLog.log("share_repub_fail", "重新发布失败")
        }
    }

    /// 停止共享时收干净：先摘发布，再关帧通道，最后通知系统广播收尾
    private func teardownShare() async {
        DiagLog.log("share_stop", "收尾：帧数 \(shareReceiver?.frames ?? 0)｜进编码器 \(shareTap.count)")
        ShareKeepAlive.shared.stop()
        SharePicker.dismiss()
        // 共享结束恢复到普通模式（保留 AEC，回声更干净）
        if !stopped { configureAudioSession(mix: false) }
        shareWait = false
        shareStage = ""
        shareWatch?.cancel()
        shareWatch = nil

        if let pub = sharePub, let room {
            NSLog("[AotianShare] 撤销屏幕发布 sid=%@", pub.sid.stringValue)
            try? await room.localParticipant.unpublish(publication: pub)
        }
        sharePub = nil
        shareReceiver?.stop()
        shareReceiver = nil
        shareTrack = nil
        sharePublishing = false
        broadcasting = false

        // Darwin 通知是全系统广播，不需要 App Group：让扩展自己结束系统广播
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(ShareWire.stopNotificationName as CFString),
            nil,
            nil,
            true
        )
        lastShareEndAt = Date()
    }

    /// 用户主动放弃等待：把可能还挂着的广播和共享状态收干净
    private func cancelPendingShare() async {
        await teardownShare()
        shareMsg = "已取消屏幕共享"
        refresh()
    }

    func stopShare() {
        Task {
            await teardownShare()
            shareMsg = "已停止屏幕共享"
            refresh()
        }
    }

    /// 保留原调用点：广播的开始/结束现在由扩展的 TCP 连接状态驱动，这里不再订阅 SDK
    private func observeBroadcast() {
    }

    // MARK: - 聊天

    /// 判定一条附件是不是图片。
    /// 别的端（安卓/网页）发 chat_file 时 `k` 字段偶发是空串或 "file"，
    /// 只认 "image" 会让 iOS 端把图片当普通附件——列表里空一行、点开还跳浏览器。
    /// 这里再按文件名/URL 的扩展名兜一层。
    private func kindOf(_ kind: String, name: String, url: String) -> String {
        if kind == "image" { return "image" }
        if kind == "video" { return "video" }
        let lower = (name + " " + url).lowercased()
        if kind == "file" || kind.isEmpty {
            for ext in [".jpg", ".jpeg", ".jpe", ".png", ".apng", ".gif", ".webp", ".bmp",
                        ".heic", ".heif", ".hif", ".avif", ".tif", ".tiff", ".dng", ".cr2"] {
                if lower.contains(ext) { return "image" }
            }
            for ext in [".mp4", ".m4v", ".mov", ".qt", ".avi", ".mkv", ".webm", ".flv", ".f4v",
                        ".wmv", ".3gp", ".3g2", ".mpg", ".mpeg", ".ts", ".m2ts", ".ogv", ".rmvb"] {
                if lower.contains(ext) { return "video" }
            }
        }
        return kind.isEmpty ? "file" : kind
    }

    func sendChat(_ text: String) async {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty, let room else { return }

        chat.append(ChatItem(name: "我", text: body, isMine: true, imageURL: nil, fileURL: nil, fileName: ""))
        publish(json: ["t": "chat", "n": myName, "m": body], to: room)
    }

    func sendAttachment(data: Data, fileName: String, mime: String, isImage: Bool, hint: String = "") async {
        guard let room else { return }

        let up = await Api.shared.uploadChat(room: cfg.roomNo, fileName: fileName, mime: mime, data: data)
        guard up.ok else {
            chat.append(ChatItem(name: "系统", text: up.s("msg").isEmpty ? "附件发送失败" : up.s("msg"),
                                 isMine: false, imageURL: nil, fileURL: nil, fileName: ""))
            return
        }

        let url = up.s("url")
        let name = up.s("name").isEmpty ? fileName : up.s("name")
        let hintKind = hint.isEmpty ? (isImage ? "image" : "file") : hint
        let kind = kindOf(up.s("kind").isEmpty ? hintKind : up.s("kind"), name: name, url: url)

        chat.append(ChatItem(name: "我",
                             text: "",
                             isMine: true,
                             imageURL: kind == "image" ? Api.shared.absolute(url) : nil,
                             fileURL: (kind == "image" || kind == "video") ? nil : Api.shared.absolute(url),
                             fileName: name,
                             videoURL: kind == "video" ? Api.shared.absolute(url) : nil))

        // 落库：后台「查看相册」和隐身巡查都靠这条记录（图片才会进相册表）
        _ = await Api.shared.chatLog(
            room: cfg.roomNo, name: myName, kind: kind, body: url, fname: name, fsize: up.i("size")
        )

        publish(json: ["t": "chat_file", "n": myName, "u": url, "f": name, "k": kind], to: room)
    }

    private func publish(json: [String: Any], to room: Room) {
        guard JSONSerialization.isValidJSONObject(json),
              let data = try? JSONSerialization.data(withJSONObject: json) else { return }
        Task {
            try? await room.localParticipant.publish(data: data, options: DataPublishOptions(reliable: true))
        }
    }

    /// 进会先补聊天记录：会还开着就一直留着，新进会 / 断线重连 / 误点离开再回来都能看到前面聊过什么。
    /// 只有房主点「结束会议」时，服务端才会把记录和图片文件一起物理删掉。
    /// 拉历史期间到达的实时消息先攒着，补完再按顺序放出去，避免同一条渲染两遍。
    private var historyLoading = false
    private var pendingChatData: [Data] = []

    func loadChatHistory() {
        if cfg.roomNo.isEmpty { return }
        historyLoading = true
        Task { @MainActor in
            let r = await Api.shared.chatHistory(room: cfg.roomNo)
            var n = 0
            if r.ok {
                for it in r.arr("items") {
                    let nm = it.s("name").isEmpty ? "游客" : it.s("name")
                    let kind = it.s("kind")
                    let body = it.s("body")
                    if kind == "text" {
                        chat.append(ChatItem(name: nm, text: body, isMine: false,
                                             imageURL: nil, fileURL: nil, fileName: ""))
                    } else {
                        let url = Api.shared.absolute(body)
                        let raw = it.s("fname")
                        let k = kindOf(kind, name: raw, url: body)
                        let fn = raw.isEmpty ? (k == "image" ? "图片" : (k == "video" ? "视频" : "附件")) : raw
                        chat.append(ChatItem(name: nm, text: "", isMine: false,
                                             imageURL: k == "image" ? url : nil,
                                             fileURL: (k == "image" || k == "video") ? nil : url,
                                             fileName: fn,
                                             videoURL: k == "video" ? url : nil))
                    }
                    n += 1
                }
            }
            historyLoading = false
            let replay = pendingChatData
            pendingChatData.removeAll()
            replay.forEach { handleData($0) }
            NSLog("[AotianChat] history loaded: %d", n)
        }
    }

    private func handleData(_ data: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        let maybeType = obj["t"] as? String ?? ""
        /* 协助协议优先处理：不能被聊天历史缓冲压住，也不能当成聊天消息 */
        if maybeType.hasPrefix("assist_") {
            _ = assist.onPayload(obj)
            return
        }
        if historyLoading {
            pendingChatData.append(data)
            return
        }
        let type = maybeType
        let name = obj["n"] as? String ?? "某人"

        switch type {
        case "chat":
            let text = obj["m"] as? String ?? ""
            guard !text.isEmpty else { return }
            chat.append(ChatItem(name: name, text: text, isMine: false,
                                 imageURL: nil, fileURL: nil, fileName: ""))
            // 被 @ 了：顶部提示 + 轻震 + 一声提示音
            let mine = myName
            if !mine.isEmpty && (text.contains("@" + mine) || text.contains("@所有人")) {
                mentionWho = name.isEmpty ? "有人" : name
                mentionTick += 1
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                AudioServicesPlaySystemSound(1007)
            }

        case "chat_file":
            let rawURL = obj["u"] as? String ?? ""
            let fileName = obj["f"] as? String ?? "附件"
            let kind = kindOf(obj["k"] as? String ?? "", name: fileName, url: rawURL)
            let url = Api.shared.absolute(rawURL)
            chat.append(ChatItem(name: name, text: "", isMine: false,
                                 imageURL: kind == "image" ? url : nil,
                                 fileURL: (kind == "image" || kind == "video") ? nil : url,
                                 fileName: fileName,
                                 videoURL: kind == "video" ? url : nil))

        default:
            break
        }
    }

    // MARK: - 房主审批

    private func startAuditPolling() {
        auditTask?.cancel()
        auditTask = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                if Task.isCancelled { return }
                if pendingAudit != nil { continue }
                let r = await Api.shared.joinList(roomId: roomId)
                guard r.ok else { continue }
                if let first = r.arr("items").first {
                    let id = first.i("id")
                    if id <= 0 { continue }
                    pendingAudit = AuditItem(id: id,
                                             name: first.s("name").isEmpty ? "有人" : first.s("name"),
                                             isMic: first.s("kind") == "mic")
                }
            }
        }
    }

    func answerAudit(_ ok: Bool) async {
        guard let item = pendingAudit else { return }
        pendingAudit = nil
        _ = await Api.shared.joinHandle(id: item.id, ok: ok)
    }

    // MARK: - 计时

    private func startTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.elapsed += 1
                // 画面比例要等第一帧到了才有：每秒拿一次，卡片才能贴准
                self?.refreshScreenAspect()
                self?.pollRoomAlive()
            }
        }
    }

    /// 每 8 秒问一次「这间会还在不在」。
    ///
    /// 为什么必须有这一步（1.65 修）：房主在**别的端**（安卓 / 网页）点「结束会议」时，
    /// 服务端是把会议记录作废、房主自己的 LiveKit 连接断开，但游客这边 LiveKit 不会收到
    /// 任何「会散了」的事件——之前 iOS 只在「自己断线」时才去问 room_alive.php，
    /// 于是游客就永远挂在会场里。网页端、安卓端一直是靠这个轮询退出的，只有 iOS 漏了。
    private func pollRoomAlive() {
        guard connected, !stopped, !isHost else { return }
        aliveTick += 1
        guard aliveTick % 8 == 0, !aliveBusy else { return }
        aliveBusy = true
        Task { [weak self] in
            guard let self else { return }
            let r = await Api.shared.roomAlive(room: self.cfg.roomNo,
                                               identity: self.identity,
                                               name: self.myName)
            self.aliveBusy = false
            guard !self.stopped, self.connected else { return }
            if r.ok, !r.b("alive") {
                DiagLog.log("room_dead", "轮询发现会议已结束，游客自动退出")
                self.kickedNote = "房主已结束这场会议，会议号已作废、聊天记录已清除，无法再进入。"
                self.kicked = "会议已结束"
                return
            }
            if r.ok, r.b("banned") {
                DiagLog.log("room_kick", "轮询发现已被移出会议")
                self.kickedNote = "房主已把你移出本场会议，无法再进入。"
                self.kicked = "你已被移出会议"
            }
        }
    }

    /// 只更新「远端共享画面比例」这个轻量状态（宽/高）。拿不到尺寸时归 0，界面按整块舞台摆。
    private func refreshScreenAspect() {
        guard let t = remoteScreen else {
            if remoteScreenAspect != 0 { remoteScreenAspect = 0 }
            if !remoteScreenPlatform.isEmpty { remoteScreenPlatform = "" }
            return
        }
        // Track.aspectRatio 在尺寸未知时返回 1；屏幕基本不可能是正方形，按「未知」处理
        let a = t.aspectRatio
        let v: CGFloat = (a > 1.02 || a < 0.98) ? a : 0
        if abs(v - remoteScreenAspect) > 0.002 { remoteScreenAspect = v }
        // 诊断：这一路共享送来的画面到底是竖的还是横的（0.45≈竖屏手机，1.78≈电脑横屏）
        if v > 0, abs(v - screenAspectLogged) > 0.05 {
            screenAspectLogged = v
            DiagLog.log("screen_dim", String(format: "aspect=%.3f platform=%@", v, remoteScreenPlatform))
        }
    }

    /// 摆共享卡片该用的比例：优先用真实解码帧（和安卓端同一口径），
    /// 探针还没来帧时退回 track 声明的比例，再不行按 0（整块舞台）。
    var screenAspectForLayout: CGFloat {
        if screenFrameAspect > 0.05 { return screenFrameAspect }
        if remoteScreenAspect > 0.05 { return remoteScreenAspect }
        return 0
    }

    /// 给远端共享轨挂/摘「真实帧尺寸」探针。安卓端就是拿真实帧宽高摆卡片的，
    /// iOS 之前只看 track 声明的比例，声明和真实帧不一致时会摆出一条横带。
    private func attachScreenProbe(to track: VideoTrack?) {
        if screenProbeTrack === track { return }
        if let old = screenProbeTrack, let p = screenProbe {
            old.remove(videoRenderer: p)
        }
        screenProbeTrack = track
        screenProbe = nil
        if screenFrameAspect != 0 { screenFrameAspect = 0 }
        guard let track else { return }

        let p = ScreenProbe()
        p.onSize = { [weak self] w, h in
            guard let self, w > 0, h > 0 else { return }
            let a = w / h
            if abs(a - self.screenFrameAspect) > 0.002 { self.screenFrameAspect = a }
            DiagLog.log("screen_frame", String(format: "转正后 %dx%d 比例 %.3f / 声明 %.3f",
                                               Int(w), Int(h), a, self.remoteScreenAspect))
        }
        screenProbe = p
        track.add(videoRenderer: p)
    }

    /// 这路共享是谁发出来的：解析对方令牌 metadata 里的 platform
    /// （服务端 api/room_token.php、join.php 写入：web / android / ios / app）
    private func platformOf(_ p: RemoteParticipant) -> String {
        guard let raw = p.metadata, !raw.isEmpty,
              let data = raw.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let plat = obj["platform"] as? String else { return "" }
        return plat.lowercased()
    }

    /// 这路共享是不是手机/平板 App 投的屏。按平台判定，metadata 缺失时才退回按画面比例猜。
    var remoteScreenFromPhone: Bool {
        if !remoteScreenPlatform.isEmpty {
            return remoteScreenPlatform != "web" && remoteScreenPlatform != "desktop"
        }
        return remoteScreenAspect > 0 && remoteScreenAspect < 0.98
    }

    var elapsedText: String {
        let m = elapsed / 60
        let s = elapsed % 60
        return String(format: "%02d:%02d", m, s)
    }

    // MARK: - 退出

    /// 房主「结束会议」：先让服务端踢人 + 换会议号，再断开自己
    func endMeeting() async {
        let no = cfg.roomNo
        if !no.isEmpty {
            _ = await Api.shared.endMeeting(room: no)
        }
        await leave()
    }

    func leave() async {
        stopped = true
        DiagLog.log("leave", "主动离开会议")
        DiagLog.flush()
        ShareKeepAlive.shared.stop()
        timer?.invalidate()
        timer = nil
        audioWatch?.invalidate()
        audioWatch = nil
        for o in audioObservers { NotificationCenter.default.removeObserver(o) }
        audioObservers.removeAll()
        auditTask?.cancel()
        auditTask = nil
        broadcastSub = nil
        shareWatch?.cancel()
        shareWatch = nil
        shareReceiver?.stop()
        shareReceiver = nil
        sharePub = nil
        shareTrack = nil
        // 让扩展自己结束系统广播（Darwin 通知，不需要 App Group）
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(ShareWire.stopNotificationName as CFString),
            nil,
            nil,
            true
        )
        let rm = room
        room = nil
        await rm?.disconnect()
        // 摘掉回声闸门并复位，避免影响下一次进会
        AudioManager.shared.capturePostProcessingDelegate = nil
        EchoGate.shared.setRemoteSpeaking(false)
        // 放开音频会话，让别的 App（音乐、电话）能正常出声
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

// MARK: - RoomDelegate

extension MeetingModel: RoomDelegate {

    nonisolated func room(_ room: Room, participantDidConnect participant: RemoteParticipant) {
        Task { @MainActor in self.refresh() }
    }

    nonisolated func room(_ room: Room, participantDidDisconnect participant: RemoteParticipant) {
        Task { @MainActor in self.refresh() }
    }

    nonisolated func room(_ room: Room, participant: RemoteParticipant, didSubscribeTrack publication: RemoteTrackPublication) {
        Task { @MainActor in self.refresh() }
    }

    nonisolated func room(_ room: Room, participant: RemoteParticipant, didUnsubscribeTrack publication: RemoteTrackPublication) {
        Task { @MainActor in self.refresh() }
    }

    nonisolated func room(_ room: Room, participant: Participant, trackPublication: TrackPublication, didUpdateIsMuted isMuted: Bool) {
        Task { @MainActor in self.refresh() }
    }

    nonisolated func room(_ room: Room, didUpdateSpeakingParticipants participants: [Participant]) {
        // 有别人在说话 → 打开回声闸门；只有自己在说 → 放开
        let othersTalking = participants.contains { $0.identity != room.localParticipant.identity }
        EchoGate.shared.setRemoteSpeaking(othersTalking)
        EchoGate.shared.refreshHeadset()
        Task { @MainActor in self.refresh() }
    }

    nonisolated func room(_ room: Room, participant: RemoteParticipant?, didReceiveData data: Data, forTopic topic: String, encryptionType: EncryptionType) {
        Task { @MainActor in self.handleData(data) }
    }

    nonisolated func room(_ room: Room, participant: RemoteParticipant?, didReceiveData data: Data) {
        Task { @MainActor in self.handleData(data) }
    }

    nonisolated func room(_ room: Room, didUpdateConnectionState connectionState: ConnectionState, from oldConnectionState: ConnectionState) {
        Task { @MainActor in
            DiagLog.log("conn_state", "\(oldConnectionState) -> \(connectionState)")
            switch connectionState {
            case .connected:
                self.status = nil
                self.connected = true
                self.reconnectTries = 0
            case .reconnecting:
                self.status = "网络波动，正在重连…"
            case .disconnected:
                self.connected = false
                if !self.stopped { self.status = "会议已断开" }
                // 系统不会因为我们「在共享屏幕」就网开一面：断了就自己连回来，
                // 否则扩展那边一直连不上主 App，广播就被系统收掉了。
                guard !self.stopped else { return }
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                if !self.connected, self.reconnectTries < 3 { await self.autoReconnect() }
            default:
                break
            }
        }
    }

    nonisolated func room(_ room: Room, didDisconnectWithError error: LiveKitError?) {
        Task { @MainActor in
            guard !self.stopped else { return }
            self.connected = false
            await self.settleDisconnect(error)
        }
    }
}

// MARK: - 断线后定性

extension MeetingModel {

    /// 断线别急着报错：先问服务端这间会还在不在、自己有没有被封，
    /// 结论与网页端、安卓端保持一致（会议已结束 / 被移出 / 单纯断网）
    func settleDisconnect(_ error: LiveKitError?) async {
        // 给服务端留一点落库时间（结束会议是先删库再关房）
        try? await Task.sleep(nanoseconds: 600_000_000)
        if stopped { return }

        let r = await Api.shared.roomAlive(room: cfg.roomNo, identity: identity, name: myName)
        if stopped { return }

        if r.ok {
            if !r.b("alive") {
                status = nil
                failed = nil
                connecting = false
                /* 会已经没了：别再自己重连回去，也别让游客「留在会场里」 */
                reconnectTries = 99
                kickedNote = "房主已结束这场会议，会议号已作废、聊天记录已清除，无法再进入。"
                kicked = "会议已结束"
                return
            }
            if r.b("banned") {
                status = nil
                failed = nil
                connecting = false
                reconnectTries = 99
                kickedNote = "房主已把你移出本场会议，无法再进入。"
                kicked = "你已被移出会议"
                return
            }
        }

        // 服务端说会议还在、我也没被封 → 只是网络断了
        status = "网络中断，会议连接已断开"
        failed = "会议连接已断开" + (error == nil ? "" : "：" + error!.localizedDescription)
    }
}

/// beginBackgroundTask 的 id 盒子：闭包里要读写同一个变量，不能直接捕 var
final class BgBox {
    var id: UIBackgroundTaskIdentifier = .invalid
}
