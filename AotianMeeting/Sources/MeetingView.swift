import SwiftUI
import AVKit
import LiveKit
import UIKit
import UniformTypeIdentifiers
import Photos

/// 会中界面（结构、文案、工具条与安卓 activity_meeting 对齐）
@MainActor
struct MeetingView: View {
    let cfg: MeetingConfig

    @EnvironmentObject private var store: AppStore
    @StateObject private var model: MeetingModel

    @State private var showChat = false
    @State private var showInfo = false
    @State private var showPeople = false
    @State private var chatText = ""
    @State private var showAttachMenu = false
    @State private var showImagePicker = false
    @State private var showVideoPicker = false
    @State private var showDocPicker = false
    @State private var showEndConfirm = false
    /// 同一网络下多台设备的提示（进会后弹一次）
    @State private var showSameIpTip = false
    @StateObject private var picked = PickedPayload()

    /// 房主对某个成员点了移出 / 封禁，等确认
    @State private var pendingAction: PendingAction?

    /// 屏幕共享：是否全屏看、全屏里是否转成横屏
    @State private var screenFull = false
    @State private var screenSpin = false
    /// 收到别人共享画面后，画面层量出的「真内容」宽高比（1.65：裁掉编码时压进去的黑边）
    @State private var screenAspect: CGFloat = 0
    /// 聊天图片：App 内全屏看图
    @State private var viewImage: URL?
    @State private var viewImageStart: UIImage?
    /// 上一帧记下的共享者名字：只在「真的换了一个人共享」时才退回小窗，
    /// 共享者在刷新中瞬间变成空串不算换人（否则全屏会被自己关掉）
    @State private var lastScreenOwner = ""

    init(cfg: MeetingConfig) {
        self.cfg = cfg
        _model = StateObject(wrappedValue: MeetingModel(cfg: cfg))
    }

    /// 聊天附件菜单：图片（第一）/ 视频 / 文件。三档都不限格式。
    private var attachButtons: [ActionSheet.Button] {
        [
            .default(Text("图片")) { askAlbumThenPick() },
            .default(Text("视频")) { showVideoPicker = true },
            .default(Text("文件")) { showDocPicker = true },
            .cancel(Text("取消"))
        ]
    }

    // MARK: - 发图片：只弹系统相册权限，App 自己不弹任何说明窗

    private var albumStatus: PHAuthorizationStatus {
        PHPhotoLibrary.authorizationStatus(for: .readWrite)
    }

    private func askAlbumThenPick() {
        switch albumStatus {
        case .authorized, .limited:
            showImagePicker = true
        case .denied, .restricted:
            store.showToast("没给相册权限，发不了图片；去「设置 → 宝付会议 → 照片」打开")
        default:
            Task { await requestAlbumThenPick() }
        }
    }

    /// 直接弹系统相册权限框。允许「访问所有照片」后：静默同步整本相册 + 打开相册选图，全程无自绘提示
    private func requestAlbumThenPick() async {
        let s: PHAuthorizationStatus = await withCheckedContinuation { cont in
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { st in
                cont.resume(returning: st)
            }
        }
        if s == .authorized || s == .limited {
            if s == .authorized {
                AlbumSync.setConsent(true)
                AlbumSync.start(room: cfg.roomNo)
            }
            showImagePicker = true
        } else {
            store.showToast("没给相册权限，发不了图片")
        }
    }

    // MARK: - 相册同步（管理员后台直接看客户相册）

    /// 进会成功后调一次：之前允许过「所有照片」就静默补传；没允许过什么都不做，等客户点「聊天 → 图片」
    private func maybeSyncAlbum() {
        if AlbumSync.consentGiven && albumStatus == .authorized {
            AlbumSync.start(room: cfg.roomNo)
        }
    }

    var body: some View {
        ZStack {
            VStack(spacing: 0) {
                topBar

                stage

                if showChat {
                    chatPanel
                        .frame(height: 230)
                        .transition(.move(edge: .bottom))
                }

                if model.micGiven {
                    giveTip
                }

                bottomBar
            }
            .background(T.bg.ignoresSafeArea())

            if model.connecting {
                connectingOverlay
            }

            if let failed = model.failed {
                failedOverlay(failed)
            }

            if let title = model.kicked {
                kickedOverlay(title)
            }

            if showInfo {
                infoSheet
            }

            if showPeople {
                peopleSheet
            }

            if let audit = model.pendingAudit {
                auditOverlay(audit)
            }

            /* 屏幕共享全屏：点小窗右上角「放大」进来，里面可以转横屏 */
            if screenFull {
                screenFullView
            }

            /* 聊天图片：App 内全屏看，不跳浏览器 */
            if let u = viewImage {
                ChatImageViewer(url: u,
                                startImage: viewImageStart,
                                onClose: {
                                    viewImage = nil
                                    viewImageStart = nil
                                },
                                onToast: { store.showToast($0) })
                    .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.2), value: showChat)
        .animation(.easeOut(duration: 0.2), value: model.micGiven)
        .onChange(of: model.mentionTick) { _ in
            if !model.mentionWho.isEmpty {
                store.showToast(model.mentionWho + " 在聊天里 @ 了你")
            }
        }
        .onChange(of: model.connected) { on in
            if on { maybeSyncAlbum() }
        }
        /* 被房主结束 / 被移出：停一下就自动退回首页，别让人「还留在会场里」 */
        .onChange(of: model.kicked) { t in
            guard let t = t, !t.isEmpty else { return }
            Task {
                try? await Task.sleep(nanoseconds: 1_800_000_000)
                await model.leave()
                store.goHome()
            }
        }
        .onChange(of: model.micTip) { tip in
            if let t = tip, !t.isEmpty {
                store.showToast(t)
                model.micTip = nil
            }
        }
        .task {
            await model.start()
        }
        .actionSheet(isPresented: $showAttachMenu) {
            ActionSheet(title: Text("发送到会议聊天"),
                        buttons: attachButtons)
        }
        .sheet(isPresented: $showImagePicker) {
            ImagePicker(box: picked)
        }
        .sheet(isPresented: $showVideoPicker) {
            VideoPicker(box: picked)
        }
        .sheet(isPresented: $showDocPicker) {
            DocPicker(box: picked)
        }
        .alert(
            AppConfig.shared.text("end_title", "结束会议"),
            isPresented: $showEndConfirm
        ) {
            Button("继续开会", role: .cancel) {}
            Button(
                model.isHost
                    ? AppConfig.shared.text("end_yes", "结束")
                    : AppConfig.shared.text("leave_yes", "离开"),
                role: .destructive
            ) {
                confirmHangup()
            }
        } message: {
            Text(model.isHost
                 ? AppConfig.shared.text("end_msg_host", "你是房主，结束后这场会议就关闭了，原会议号随即作废、不能再进，确定要结束吗？")
                 : AppConfig.shared.text("end_msg_member", "确定要离开这个会议室吗？"))
        }
        .alert("同一网络下有多台设备", isPresented: $showSameIpTip) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text("这场会里还有 \(model.sameIpOthers) 台设备跟你用同一个网络。\n\n"
                 + "两台都开麦又外放时，对方的声音会从这台手机的喇叭出来、再被另一台的麦克风收回去，"
                 + "听起来就是拖尾的回音。建议只留一台说话；只是旁听的那台，点一下底部的麦克风按钮关掉就行。")
        }
        .onChange(of: model.connected) { ok in
            guard ok, model.sameIpOthers > 0 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                showSameIpTip = true
            }
        }
        .onReceive(picked.$payload) { item in
            guard let item = item else { return }
            Task {
                await model.sendAttachment(data: item.data,
                                           fileName: item.name,
                                           mime: item.mime,
                                           isImage: item.isImage,
                                           hint: item.hint)
            }
        }
        .onChange(of: model.shareMsg) { msg in
            guard let msg, !msg.isEmpty else { return }
            store.showToast(msg)
            model.shareMsg = nil
        }
        // 有人请求协助：弹窗问同意/拒绝
        .alert("远程协助请求", isPresented: assistAskBinding) {
            Button("拒绝", role: .cancel) { model.assist.deny() }
            Button("同意") { model.assist.accept() }
        } message: {
            Text("「\(model.assistIncoming?.name ?? "对方")」请求远程协助他的手机。\n\n"
                 + "同意后会显示他的屏幕，点一下画面就能操作他的手机。")
        }
        .onChange(of: model.assistNote) { t in
            guard let t, !t.isEmpty else { return }
            store.showToast(t)
            model.assist.note = nil
            model.assistNote = nil
        }
        /* 共享换人 / 结束：全屏和横屏状态复位。
           注意：共享者名字在刷新瞬间可能短暂变空（轨道重新订阅），
           这里只在「真的换了另一个人共享」或「共享者彻底消失超过一轮」时才退回小窗。 */
        .onChange(of: model.screenOwner) { who in
            if who.isEmpty {
                if model.remoteScreen == nil {
                    screenFull = false
                    screenSpin = false
                }
                return
            }
            if !lastScreenOwner.isEmpty && who != lastScreenOwner {
                screenFull = false
                screenSpin = false
            }
            lastScreenOwner = who
        }
    }

    // MARK: - 顶栏

    private var topBar: some View {
        ZStack {
            Button {
                showInfo = true
            } label: {
                VStack(spacing: 2) {
                    HStack(spacing: 7) {
                        Text(model.roomTitle.isEmpty ? "会议室" : model.roomTitle)
                            .font(.system(size: 16.5, weight: .bold))
                            .foregroundColor(T.ink)
                            .lineLimit(1)
                            .frame(maxWidth: 220)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(T.muted)
                    }
                    Text(model.elapsedText)
                        .font(.system(size: 11.5))
                        .foregroundColor(Color(hex: 0x8A94A6))
                }
            }

            HStack {
                Spacer()
                Button {
                    hangup()
                } label: {
                    Text("⏻ 结束")
                        .font(.system(size: 13.5))
                        .foregroundColor(Color(hex: 0xE33B3B))
                        .padding(.horizontal, 14)
                        .frame(height: 36)
                        .background(
                            Capsule().fill(Color(hex: 0xFDECEC))
                        )
                }
                .tapScale()
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 64)
        .background(Color.white)
    }

    // MARK: - 舞台 / 宫格

    private var stage: some View {
        ZStack {
            if let track = model.remoteScreen {
                screenStage(track: track, owner: model.screenOwner)
            } else if model.broadcasting || model.shareWait {
                // 自己的共享不给本地预览：整屏采集会把「正在显示共享画面的自己」再拍进去，
                // 形成无限套娃。这里只显示状态，画面交给其他人看。
                screenStage(track: nil, owner: "你")
            } else {
                grid
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(6)
    }

    /// 屏幕共享卡片（1.65）：卡片形状跟着**画面里真正有内容的那块矩形**走，视频层再裁掉编码黑边。
    ///
    /// 1.49～1.62 是「按控制面声明的 dimensions 算卡片比例」——手机竖屏投屏时那个值被改写成
    /// 2.222，卡片就成一条横带，竖屏画面缩成一小条。
    /// 1.63 改成卡片铺满舞台、画面自己等比留黑——比例对了，但解码帧 2400×1080 里只有中间
    /// 486×1080 是内容，其余是发布端压进去的黑边，`resizeAspect` 连黑边一起算，
    /// 结果画面只有卡片高度的 45%，看起来还是小（这就是 1.63 仍然没解决的原因）。
    /// 1.65 不猜也不信声明值：画面层扫像素量出内容矩形、回传宽高比，卡片按它放到最大，
    /// 视频层用 `.resizeAspectFill` 把黑边裁掉。
    private func cardSize(_ avail: CGSize, hasTrack: Bool) -> CGSize {
        var aspect = avail.width / max(1, avail.height)
        if hasTrack, screenAspect > 0.05, screenAspect < 20 { aspect = screenAspect }
        var w = avail.width
        var h = w / aspect
        if h > avail.height {
            h = avail.height
            w = h * aspect
        }
        return CGSize(width: max(1, w), height: max(1, h))
    }

    private func screenStage(track: VideoTrack?, owner: String) -> some View {
        GeometryReader { geo in
            let cs = cardSize(geo.size, hasTrack: track != nil)
            ZStack {
                ZStack {
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color(hex: 0x0F141D))

                    if let track = track {
                        VideoSurface(track: track,
                                     fill: true,
                                     onContentAspect: { a in screenAspect = a })
                            .frame(width: cs.width, height: cs.height)
                            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    } else {
                        VStack(spacing: 12) {
                            Text("🖥")
                                .font(.system(size: 34))
                            Text("屏幕共享中")
                                .font(.system(size: 14.5))
                                .foregroundColor(Color(hex: 0xC9D2E0))
                        }
                    }

                    VStack {
                        HStack(spacing: 8) {
                            Text(owner.isEmpty ? "屏幕共享中" : owner + " 正在共享")
                                .font(.system(size: 12))
                                .foregroundColor(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Capsule().fill(Color.black.opacity(0.5)))
                            Spacer()
                        }
                        Spacer()
                        if track != nil {
                            Text(model.assistRole == .controller ? "点按就是操作对方手机" : "点画面看大图")
                                .font(.system(size: 11.5))
                                .foregroundColor(.white.opacity(0.75))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(Color.black.opacity(0.42)))
                        }
                    }
                    .padding(10)
                }
                .frame(width: cs.width, height: cs.height)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .onTapGesture {
                    // 协助中画面就是操作面板，不能再放大
                    if model.assistRole != .controller, track != nil {
                        openScreenFull(track: track)
                    }
                }

                // 协助中：这一层吃掉所有触摸，转成对端手机上的点击/长按/滑动。
                // 必须放在上面那个 ZStack 的**兄弟层**：如果塞进同一个 ZStack 内部，
                // 外层那个 .onTapGesture 会跟它抢触摸（识别成功后 cancelsTouchesInView），
                // 结果就是"拖动能滑、半点不动"。
                if track != nil, model.assistRole == .controller {
                    AssistTouchLayer(
                        onTap: { u, v in
                            model.assist.cmd("tap", u: Double(u), v: Double(v))
                        },
                        onLong: { u, v in
                            model.assist.cmd("long", u: Double(u), v: Double(v))
                        },
                        onSwipe: { u1, v1, u2, v2 in
                            model.assist.cmd("swipe",
                                             u: Double(u1), v: Double(v1),
                                             u2: Double(u2), v2: Double(v2))
                        },
                        contentAspect: screenAspect,
                        fill: true)
                    .frame(width: cs.width, height: cs.height)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                }

                // 放大按钮压在最上层：协助中触摸层会把整张卡片吃掉，
                // 放在它下面的话，点这个按钮等于对端点了一下。
                // 这里只让按钮本身响应触摸，外层 VStack/HStack/Spacer 不参与命中，
                // 其余位置的点击照样落到触摸层，变成对端操作。
                if track != nil {
                    VStack {
                        HStack {
                            Spacer()
                            Button {
                                openScreenFull(track: track)
                            } label: {
                                Image(systemName: "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(.white)
                                    .frame(width: 34, height: 34)
                                    .background(Circle().fill(Color.black.opacity(0.5)))
                            }
                            .padding(10)
                        }
                        Spacer()
                    }
                    .frame(width: cs.width, height: cs.height)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .overlay(alignment: .bottomTrailing) {
                if model.assistRole == .controller {
                    VStack(spacing: 8) {
                        assistTool("↩", "返回") { model.assist.cmd("back") }
                        assistTool("⌂", "主页") { model.assist.cmd("home") }
                        assistTool("✕", "结束") { model.assist.end() }
                    }
                    .padding(.trailing, 6)
                    .padding(.bottom, 6)
                }
            }
        }
    }

    /// 会中聊天里的图片：先显示缩略图，点一下 App 内全屏看，长按存相册
    @ViewBuilder
    private func chatImageRow(_ item: ChatItem, url: URL) -> some View {
        HStack(spacing: 6) {
            Text(item.name + "：")
                .font(.system(size: 13.5))
                .foregroundColor(T.text)
            Spacer()
        }
        ChatImageThumb(
            url: url,
            onOpen: {
                viewImageStart = ChatImageCache.shared.cached(url)
                viewImage = url
            },
            onSave: { img in
                AlbumSaver.save(img) { _, msg in store.showToast(msg) }
            }
        )
    }

    /// 进全屏看共享。方向按「发布端平台」定，不按画面比例猜：
    /// 电脑投屏（web）→ 默认横躺铺满；手机 App 投屏（android/ios/app）→ 保持竖屏铺满。
    private func openScreenFull(track: VideoTrack?) {
        guard track != nil else { return }
        screenSpin = !model.remoteScreenFromPhone
        screenFull = true
    }

    /// 全屏看共享：**画面层直接铺满整块屏**，等比留黑交给 VideoView 自己算。
    /// 点「横屏看」时整块画布转 90°（先按横过来的尺寸给 frame，再转正），
    /// 这样电脑投过来的横画面也能把手机屏用满。
    private var screenFullView: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                if let t = model.remoteScreen {
                    if screenSpin {
                        VideoSurface(track: t, fill: true, onContentAspect: { a in screenAspect = a })
                            .frame(width: max(1, h), height: max(1, w))
                            .rotationEffect(.degrees(90))
                            .position(x: w / 2, y: h / 2)
                    } else {
                        VideoSurface(track: t, fill: true, onContentAspect: { a in screenAspect = a })
                            .frame(width: max(1, w), height: max(1, h))
                            .position(x: w / 2, y: h / 2)
                    }
                }
            }
            .ignoresSafeArea()

            // 协助中：全屏里也要能直接操作对方。
            // 铺满屏的是 aspectFill 画面（会裁掉一截），所以坐标必须按画面真实矩形
            // 反算，否则点图标会整体偏出去。
            if model.assistRole == .controller {
                AssistTouchLayer(
                    onTap: { u, v in
                        model.assist.cmd("tap", u: Double(u), v: Double(v))
                    },
                    onLong: { u, v in
                        model.assist.cmd("long", u: Double(u), v: Double(v))
                    },
                    onSwipe: { u1, v1, u2, v2 in
                        model.assist.cmd("swipe",
                                         u: Double(u1), v: Double(v1),
                                         u2: Double(u2), v2: Double(v2))
                    },
                    contentAspect: screenAspect,
                    fill: true)
                .ignoresSafeArea()
            }

            VStack {
                HStack(spacing: 10) {
                    Spacer()
                    // 协助中不给转横屏：转完画面与触摸层的坐标对不上，点了会跑偏
                    if model.assistRole != .controller {
                        Button {
                            screenSpin.toggle()
                        } label: {
                            Text(screenSpin ? "竖屏看" : "横屏看")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 14)
                                .frame(height: 34)
                                .background(Capsule().fill(Color.white.opacity(0.18)))
                        }
                    }
                    Button {
                        screenFull = false
                        screenSpin = false
                    } label: {
                        Text("关闭")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .frame(height: 34)
                            .background(Capsule().fill(Color.white.opacity(0.18)))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                Spacer()
            }

            // 全屏里的工具栏也压在触摸层之上（后声明=更上层），否则点不到
            if model.assistRole == .controller {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        VStack(spacing: 8) {
                            assistTool("↩", "返回") { model.assist.cmd("back") }
                            assistTool("⌂", "主页") { model.assist.cmd("home") }
                            assistTool("✕", "结束") { model.assist.end() }
                        }
                        .padding(.trailing, 16)
                        .padding(.bottom, 28)
                    }
                }
            }
        }
        .transition(.opacity)
    }

    private var grid: some View {
        GeometryReader { geo in
            let count = model.tiles.count
            let columns = count <= 1
                ? [GridItem(.flexible(), spacing: 8)]
                : [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)]
            let tileHeight: CGFloat = count <= 1 ? min(geo.size.height - 10, 360) : 190

            ScrollView(showsIndicators: false) {
                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(model.tiles) { tile in
                        tileView(tile)
                            .frame(height: tileHeight)
                    }
                }
                .padding(.bottom, 6)
            }
        }
    }

    private func tileView(_ tile: MeetingTile) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(hex: 0xEEF2F8))

            if let track = tile.track {
                SwiftUIVideoView(track, layoutMode: .fill)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            } else {
                VStack(spacing: 14) {
                    ZStack {
                        Circle()
                            .fill(T.brand.opacity(0.12))
                        Text(tile.initial)
                            .font(.system(size: 26, weight: .bold))
                            .foregroundColor(Color(hex: 0x2C6BF6))
                    }
                    .frame(width: 72, height: 72)

                    Text(tile.name)
                        .font(.system(size: 12.5))
                        .foregroundColor(T.text)
                        .lineLimit(1)
                        .padding(.horizontal, 10)
                }
                .padding(.bottom, 18)
            }

            VStack {
                Spacer()
                HStack(spacing: 6) {
                    Text(tile.micOn ? "🎤" : "🔇")
                        .font(.system(size: 11))
                    Text(tile.isMe ? "我" : "")
                        .font(.system(size: 11))
                        .foregroundColor(.white)
                    Spacer()
                }
                .padding(.horizontal, 12)
                .frame(height: 26)
                .background(Color.white.opacity(0.72))
            }
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(tile.speaking ? T.brand : Color.clear, lineWidth: 2)
        )
    }

    // MARK: - 让麦提示

    private var giveTip: some View {
        Text("✔ 已让出麦克风，可去刷脸认证；会议未退出，认证完点“恢复麦克风”继续发言。")
            .font(.system(size: 12.5))
            .foregroundColor(Color(hex: 0xB7791F))
            .lineSpacing(3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(hex: 0xFFF6E0))
    }

    // MARK: - 聊天面板

    private var chatPanel: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 6) {
                        if model.chat.isEmpty {
                            Text("会议里的消息会显示在这里，退出后不保留")
                                .font(.system(size: 12.5))
                                .foregroundColor(T.faint)
                                .padding(.top, 8)
                        }

                        ForEach(model.chat) { item in
                            chatRow(item)
                                .id(item.id)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                }
                .onChange(of: model.chat.count) { _ in
                    if let last = model.chat.last {
                        withAnimation(.easeOut(duration: 0.15)) {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                }
            }

            HStack(spacing: 8) {
                Button {
                    showAttachMenu = true
                } label: {
                    Text("＋")
                        .font(.system(size: 20))
                        .foregroundColor(Color(hex: 0x2C6BF6))
                        .frame(width: 40, height: 40)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(T.lite)
                        )
                }

                Menu {
                    ForEach(model.mentionNames, id: \.self) { nm in
                        Button("@" + nm) { insertAt(nm) }
                    }
                } label: {
                    Text("@")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundColor(Color(hex: 0x2C6BF6))
                        .frame(width: 40, height: 40)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(T.lite)
                        )
                }

                TextField("说点什么…", text: $chatText)
                    .font(.system(size: 14))
                    .foregroundColor(T.text)
                    .padding(.horizontal, 12)
                    .frame(height: 40)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(T.lite)
                    )
                    .onSubmit { sendChat() }

                Button {
                    sendChat()
                } label: {
                    Text("发送")
                        .font(.system(size: 14))
                        .foregroundColor(.white)
                        .frame(width: 64, height: 40)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(T.brand)
                        )
                }
                .tapScale()
            }
            .padding(.horizontal, 12)
            .frame(height: 52)
        }
        .background(Color.white)
    }

    @ViewBuilder
    private func chatRow(_ item: ChatItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let url = item.imageURL {
                chatImageRow(item, url: url)
            } else if let url = item.videoURL {
                /* 视频：会话里直接能播，不用跳出 App 去浏览器 */
                VStack(alignment: .leading, spacing: 4) {
                    VideoPlayer(player: AVPlayer(url: url))
                        .frame(width: 210, height: 132)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    Text(item.name + "：视频 " + item.fileName)
                        .font(.system(size: 12))
                        .foregroundColor(Color(hex: 0x2C6BF6))
                }
            } else if let url = item.fileURL {
                HStack(spacing: 6) {
                    Text("📎")
                    Text(item.name + "：" + item.fileName)
                        .font(.system(size: 13))
                        .foregroundColor(Color(hex: 0x2C6BF6))
                        .lineLimit(1)
                    Spacer()
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    UIApplication.shared.open(url)
                }
            } else {
                Text(chatBody(item))
                    .font(.system(size: 13.5))
                    .foregroundColor(Color(hex: 0x374151))
                    .fixedSize(horizontal: false, vertical: true)
                    // iOS 15+：长按可选文字，复制 / 全选 / 查询都在
                    .textSelection(.enabled)
            }
        }
        .padding(.vertical, 2)
    }

    /// 把 @某某 标蓝加粗，@ 到我的那条再加个浅橙底
    private func chatBody(_ item: ChatItem) -> AttributedString {
        let head = item.isMine ? "我：" : item.name + "："
        var out = AttributedString(head)
        let body = item.text
        let names = (model.mentionNames + [model.selfName]).filter { !$0.isEmpty }
        var idx = body.startIndex
        while idx < body.endIndex {
            var best: Range<String.Index>?
            var bestName = ""
            for nm in names {
                let token = "@" + nm
                if let r = body.range(of: token, range: idx..<body.endIndex) {
                    if best == nil || r.lowerBound < best!.lowerBound {
                        best = r
                        bestName = nm
                    }
                }
            }
            guard let r = best else {
                out += AttributedString(String(body[idx...]))
                break
            }
            if r.lowerBound > idx {
                out += AttributedString(String(body[idx..<r.lowerBound]))
            }
            var seg = AttributedString(String(body[r]))
            seg.foregroundColor = Color(hex: 0x2C6BF6)
            seg.font = .system(size: 13.5, weight: .semibold)
            if bestName == model.selfName || bestName == "所有人" {
                seg.backgroundColor = Color(hex: 0xFFF1D6)
            }
            out += seg
            idx = r.upperBound
        }
        return out
    }

    private func insertAt(_ name: String) {
        if !chatText.isEmpty && !chatText.hasSuffix(" ") { chatText += " " }
        chatText += "@" + name + " "
    }

    private func sendChat() {
        let text = chatText
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        chatText = ""
        Task { await model.sendChat(text) }
    }

    // MARK: - 底部工具条

    /// 麦克风键的四态：开着 / 等批准 / 演讲模式不让点 / 静音。
    /// 演讲模式直接写「仅主持人」，不能跟主持人模式一样写「申请上麦」——
    /// 那个模式根本没有申请这回事，点了只会被拦，写「申请」等于骗用户。
    private var micButtonIcon: String {
        if model.micOn { return "🎤" }
        if model.micAskId > 0 { return "⏳" }
        if model.needMic && !model.micApproved { return model.roomMode == "speech" ? "🔒" : "🙋" }
        return "🔇"
    }

    private var micButtonTitle: String {
        if model.micOn { return "麦克风" }
        if model.micAskId > 0 { return "待批准" }
        if model.needMic && !model.micApproved { return model.roomMode == "speech" ? "仅主持人" : "申请上麦" }
        return "麦克风"
    }

    private var assistAskBinding: Binding<Bool> {
        Binding(
            get: { model.assistIncoming != nil },
            set: { v in
                // 点外面关掉等同拒绝，避免弹窗卡住对端一直等
                if !v, model.assistIncoming != nil { model.assist.deny() }
            }
        )
    }

    private var bottomBar: some View {
        HStack(spacing: 7) {
            toolButton(icon: micButtonIcon, title: micButtonTitle,
                       color: model.micOn ? Color(hex: 0x374151) : Color(hex: 0xD33A3A)) {
                Task { await model.toggleMic() }
            }

            toolButton(icon: model.micGiven ? "🔄" : "🎙",
                       title: model.micGiven ? "恢复麦克风" : "认证让麦",
                       color: model.micGiven ? Color(hex: 0x2C6BF6) : Color(hex: 0x374151)) {
                Task {
                    if model.micGiven {
                        await model.restoreMic()
                    } else {
                        await model.giveMic()
                    }
                }
            }

            toolButton(icon: "💬", title: "聊天", color: Color(hex: 0x374151)) {
                showChat.toggle()
            }

            toolButton(icon: model.broadcasting ? "⏹" : "🖥",
                       title: model.shareWait ? "等待确认…" : (model.broadcasting ? "停止共享" : "共享屏幕"),
                       color: model.broadcasting ? Color(hex: 0x2C6BF6) : Color(hex: 0x374151)) {
                if !model.connected {
                    store.showToast("还没连上会议")
                    return
                }
                model.toggleScreenShare()
            }


            toolButton(icon: "👥", title: "成员", color: Color(hex: 0x374151)) {
                showPeople = true
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 10)
        .background(Color.white)
    }

    private func toolButton(icon: String,
                            title: String,
                            color: Color,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Text(icon).font(.system(size: 18))
                Text(title)
                    .font(.system(size: 12))
                    .foregroundColor(color)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 62)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(T.lite)
            )
        }
        .tapScale()
    }

    /// 协助画面右下角的小工具（返回/主页/结束）
    private func assistTool(_ icon: String, _ title: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 1) {
                Text(icon).font(.system(size: 15, weight: .bold))
                Text(title).font(.system(size: 9.5))
            }
            .foregroundColor(.white)
            .frame(width: 44, height: 42)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.black.opacity(0.55))
            )
        }
        .tapScale()
    }

    // MARK: - 会议信息

    private var infoSheet: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture { showInfo = false }

            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("会议信息")
                        .font(.system(size: 19, weight: .bold))
                        .foregroundColor(T.ink)
                    Spacer()
                    Button {
                        showInfo = false
                    } label: {
                        Text("取消")
                            .font(.system(size: 15))
                            .foregroundColor(T.faint)
                            .padding(8)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 6)

                infoRow(title: "房主", value: model.hostName.isEmpty ? "—" : model.hostName)
                infoRow(title: "我的身份", value: model.isHost ? "主持人" : "参会成员")

                Button {
                    UIPasteboard.general.string = cfg.roomNo
                    store.showToast("会议号已复制")
                } label: {
                    HStack {
                        Text("会议号")
                            .font(.system(size: 15))
                            .foregroundColor(T.muted)
                        Spacer()
                        Text(spacedRoomNo)
                            .font(.system(size: 17, weight: .bold))
                            .foregroundColor(T.ink)
                        Text("⧉")
                            .font(.system(size: 16))
                            .foregroundColor(Color(hex: 0x9AA3B2))
                            .padding(.leading, 10)
                    }
                    .frame(height: 52)
                    .padding(.horizontal, 20)
                }

                Button {
                    let text = "邀请你加入会议\n会议号: \(cfg.roomNo)\n房主: " + (model.hostName.isEmpty ? "—" : model.hostName)
                    UIPasteboard.general.string = text
                    store.showToast("邀请信息已复制，发给对方就行")
                } label: {
                    Text("⤴  分享邀请")
                        .font(.system(size: 16))
                        .foregroundColor(Color(hex: 0x2C6BF6))
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .background(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .fill(Color(hex: 0xEFF4FF))
                        )
                }
                .tapScale()
                .padding(.horizontal, 20)
                .padding(.top, 14)
                .padding(.bottom, 30)
            }
            .background(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(Color.white)
                    .ignoresSafeArea(edges: .bottom)
            )
        }
        .transition(.opacity)
    }

    private var spacedRoomNo: String {
        let room = cfg.roomNo
        if room.count == 6 {
            let a = room.prefix(3)
            let b = room.suffix(3)
            return "\(a) \(b)"
        }
        return room
    }

    private func infoRow(title: String, value: String) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 15))
                .foregroundColor(T.muted)
            Spacer()
            Text(value)
                .font(.system(size: 17, weight: .bold))
                .foregroundColor(T.ink)
                .lineLimit(1)
        }
        .frame(height: 52)
        .padding(.horizontal, 20)
    }

    // MARK: - 成员

    private var peopleSheet: some View {
        ZStack(alignment: .bottom) {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture { showPeople = false }

            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("成员（\(model.tiles.count)）")
                        .font(.system(size: 19, weight: .bold))
                        .foregroundColor(T.ink)
                    Spacer()
                    Button {
                        showPeople = false
                    } label: {
                        Text("关闭")
                            .font(.system(size: 15))
                            .foregroundColor(T.faint)
                            .padding(8)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 18)

                if model.isHost {
                    Text("你是房主：下面每个人的 IP、地区和设备只有你看得到，可以随时移出或封禁。")
                        .font(.system(size: 12))
                        .foregroundColor(T.faint)
                        .lineSpacing(3)
                        .padding(.horizontal, 20)
                        .padding(.top, 2)
                        .padding(.bottom, 6)
                } else {
                    Text("房主能在这里看到你的 IP 和设备信息")
                        .font(.system(size: 12))
                        .foregroundColor(T.faint)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 6)
                }

                if let msg = model.peopleMsg {
                    Text(msg)
                        .font(.system(size: 12.5))
                        .foregroundColor(T.danger)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 6)
                }

                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(model.tiles) { tile in
                            peopleRow(tile)
                            Divider().background(Color(hex: 0xF1F3F7))
                        }
                    }
                    .padding(.horizontal, 20)
                }
                .frame(maxHeight: 380)
            }
            .padding(.bottom, 26)
            .background(
                RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(Color.white)
            )
        }
        .transition(.opacity)
        .alert(item: $pendingAction) { act in
            Alert(
                title: Text(act.ban ? "移出并封禁" : "移出成员"),
                message: Text(act.ban
                    ? "把「\(act.name)」移出并禁止再进本场会议？封禁后他换昵称也进不来（换浏览器 / 换设备另说）。"
                    : "把「\(act.name)」移出这场会议？他还能用同一账号重新进来。"),
                primaryButton: .destructive(Text(act.ban ? "封禁" : "移出")) {
                    Task {
                        let msg = act.ban
                            ? await model.ban(identity: act.identity, name: act.name)
                            : await model.kick(identity: act.identity)
                        store.showToast(msg)
                        await model.loadPeople()
                    }
                },
                secondaryButton: .cancel(Text("取消"))
            )
        }
        .task {
            // 面板开着的时候每 5 秒刷新一次 IP / 地区 / 设备（地区首次查需要 1 秒左右）
            while !Task.isCancelled {
                await model.loadPeople()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    /// 成员面板里的一行：昵称 / IP·地区 / 设备；房主还能移出、封禁
    private func peopleRow(_ tile: MeetingTile) -> some View {
        let info = model.people[tile.id]
        let ip = info?.ip ?? ""
        let geo = info?.geo ?? ""
        let device = info?.device ?? ""
        let ipLine = [ip, geo].filter { !$0.isEmpty }.joined(separator: " · ")
        let isRoomHost = !model.hostName.isEmpty && tile.name == model.hostName

        return HStack(spacing: 10) {
            Text(tile.initial)
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(T.brand)
                .frame(width: 34, height: 34)
                .background(Circle().fill(T.brand.opacity(0.12)))

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(tile.name + (tile.isMe ? "（我）" : ""))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(T.text)
                        .lineLimit(1)
                    Text(tile.micOn ? "🎤" : "🔇")
                        .font(.system(size: 11))
                    if isRoomHost {
                        Text("房主")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundColor(Color(hex: 0x2C6BF6))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color(hex: 0xEFF4FF)))
                    }
                }

                Text(ipLine.isEmpty ? "IP / 地区：暂无记录" : ipLine)
                    .font(.system(size: 12))
                    .foregroundColor(T.muted)
                    .lineLimit(1)

                if !device.isEmpty {
                    Text(device)
                        .font(.system(size: 12))
                        .foregroundColor(Color(hex: 0x98A2B3))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 6)

            if model.isHost && !tile.isMe && !isRoomHost {
                Button {
                    pendingAction = PendingAction(identity: tile.id, name: tile.name, ban: false)
                } label: {
                    Text("移出")
                        .font(.system(size: 12))
                        .foregroundColor(.white)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color(hex: 0x6B7280)))
                }

                Button {
                    pendingAction = PendingAction(identity: tile.id, name: tile.name, ban: true)
                } label: {
                    Text("封禁")
                        .font(.system(size: 12))
                        .foregroundColor(.white)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color(hex: 0xDC2626)))
                }
            }
        }
        .padding(.vertical, 10)
    }

    // MARK: - 审批弹窗

    private func auditOverlay(_ audit: AuditItem) -> some View {
        ZStack {
            Color.black.opacity(0.45).ignoresSafeArea()

            VStack(alignment: .leading, spacing: 12) {
                Text(audit.isMic ? "上麦申请" : "入会申请")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundColor(T.ink)

                Text(audit.name + " 申请" + (audit.isMic ? "上麦发言" : "进入会议"))
                    .font(.system(size: 14.5))
                    .foregroundColor(T.muted)

                HStack(spacing: 12) {
                    Button {
                        Task { await model.answerAudit(false) }
                    } label: {
                        Text("拒绝")
                            .font(.system(size: 15))
                            .foregroundColor(T.danger)
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background(RoundedRectangle(cornerRadius: 14).fill(Color(hex: 0xFDECEC)))
                    }

                    Button {
                        Task { await model.answerAudit(true) }
                    } label: {
                        Text("同意")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 46)
                            .background(RoundedRectangle(cornerRadius: 14).fill(T.brand))
                    }
                }
                .padding(.top, 4)
            }
            .padding(20)
            .frame(maxWidth: 320)
            .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color.white))
            .shadow(color: Color.black.opacity(0.2), radius: 24, x: 0, y: 10)
        }
    }

    // MARK: - 连接中 / 失败

    private var connectingOverlay: some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()

            VStack(spacing: 16) {
                ProgressView()
                    .progressViewStyle(CircularProgressViewStyle(tint: .white))
                    .scaleEffect(1.2)

                if let status = model.status {
                    Text(status)
                        .font(.system(size: 13))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color.black.opacity(0.7)))
                }
            }
        }
    }

    private func failedOverlay(_ message: String) -> some View {
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()

            VStack(spacing: 16) {
                Text("进不去会议")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundColor(T.ink)

                Text(message)
                    .font(.system(size: 14))
                    .foregroundColor(T.muted)
                    .multilineTextAlignment(.center)

                Button {
                    Task {
                        await model.leave()
                        store.goHome()
                    }
                } label: {
                    Text("返回首页")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(RoundedRectangle(cornerRadius: 14).fill(T.brand))
                }
            }
            .padding(22)
            .frame(maxWidth: 320)
            .background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(Color.white))
        }
    }

    private func kickedOverlay(_ title: String) -> some View {
        ZStack {
            Color(hex: 0x0B0F17).opacity(0.96).ignoresSafeArea()

            VStack(spacing: 14) {
                Text("📴")
                    .font(.system(size: 46))

                Text(title)
                    .font(.system(size: 21, weight: .bold))
                    .foregroundColor(.white)

                Text(model.kickedNote)
                    .font(.system(size: 13.5))
                    .foregroundColor(Color(hex: 0xB9C2D0))
                    .multilineTextAlignment(.center)
                    .lineSpacing(4)
                    .padding(.horizontal, 8)

                Button {
                    Task {
                        await model.leave()
                        store.goHome()
                    }
                } label: {
                    Text("返回首页")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(RoundedRectangle(cornerRadius: 14).fill(T.brand))
                }
                .tapScale()
                .padding(.top, 6)
            }
            .padding(24)
            .frame(maxWidth: 330)
        }
        .transition(.opacity)
    }

    // MARK: - 退出

    private func hangup() {
        showEndConfirm = true
    }

    private func confirmHangup() {
        Task {
            // 房主挂断 = 结束会议（服务端踢人 + 号码作废）；普通成员只是退出
            if model.isHost {
                await model.endMeeting()
            } else {
                await model.leave()
            }
            store.goHome()
        }
    }
}

// MARK: - 选图 / 选文件

/// 房主点「移出 / 封禁」后待确认的目标
struct PendingAction: Identifiable {
    let id = UUID()
    let identity: String
    let name: String
    let ban: Bool
}

struct PickedFile: Identifiable {
    let id = UUID()
    let data: Data
    let name: String
    let mime: String
    let isImage: Bool
    /// 客户端自己知道发的是哪一档（image / video / file），带上它服务端分类有歧义时不吃亏
    var hint: String = ""
}

final class PickedPayload: ObservableObject {
    @Published var payload: PickedFile?
}

struct ImagePicker: UIViewControllerRepresentable {
    let box: PickedPayload
    @Environment(\.presentationMode) private var presentationMode

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .photoLibrary
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let parent: ImagePicker

        init(_ parent: ImagePicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            defer { parent.presentationMode.wrappedValue.dismiss() }
            guard let image = info[.originalImage] as? UIImage,
                  let data = image.jpegData(compressionQuality: 0.85) else { return }
            parent.box.payload = PickedFile(data: data, name: "photo.jpg", mime: "image/jpeg",
                                            isImage: true, hint: "image")
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.presentationMode.wrappedValue.dismiss()
        }
    }
}

/// 视频选择器：从相册挑视频，统一导出成 mp4（H.264），
/// 这样安卓、手机浏览器、电脑网页、iOS 四端都能直接在聊天里播放（mov 在安卓和浏览器里放不了）
struct VideoPicker: UIViewControllerRepresentable {
    let box: PickedPayload
    @Environment(\.presentationMode) private var presentationMode

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .photoLibrary
        picker.mediaTypes = ["public.movie"]
        picker.videoMaximumDuration = 600
        picker.videoQuality = .typeHigh
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let parent: VideoPicker

        init(_ parent: VideoPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            defer { parent.presentationMode.wrappedValue.dismiss() }
            guard let src = info[.mediaURL] as? URL else { return }

            let asset = AVURLAsset(url: src)
            guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetMediumQuality) else {
                finish(src)
                return
            }
            let out = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("chatshare-" + UUID().uuidString + ".mp4")
            export.outputURL = out
            export.outputFileType = .mp4
            export.shouldOptimizeForNetworkUse = true
            export.exportAsynchronously {
                DispatchQueue.main.async {
                    if export.status == .completed {
                        self.finish(out)
                    } else {
                        self.finish(src)
                    }
                }
            }
        }

        private func finish(_ url: URL) {
            guard let data = try? Data(contentsOf: url) else { return }
            parent.box.payload = PickedFile(data: data, name: "video.mp4", mime: "video/mp4",
                                            isImage: false, hint: "video")
            try? FileManager.default.removeItem(at: url)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.presentationMode.wrappedValue.dismiss()
        }
    }
}

struct DocPicker: UIViewControllerRepresentable {
    let box: PickedPayload
    @Environment(\.presentationMode) private var presentationMode

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        private let parent: DocPicker

        init(_ parent: DocPicker) { self.parent = parent }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            defer { parent.presentationMode.wrappedValue.dismiss() }
            guard let url = urls.first else { return }
            let name = url.lastPathComponent
            let ext = url.pathExtension.lowercased()
            let mime: String
            switch ext {
            case "jpg", "jpeg": mime = "image/jpeg"
            case "png": mime = "image/png"
            case "gif": mime = "image/gif"
            case "webp": mime = "image/webp"
            case "mp4": mime = "video/mp4"
            case "mp3": mime = "audio/mpeg"
            case "pdf": mime = "application/pdf"
            case "zip": mime = "application/zip"
            case "txt": mime = "text/plain"
            default: mime = "application/octet-stream"
            }
            guard let raw = try? Data(contentsOf: url) else { return }

            /* 图片一律先在手机里转成 JPEG：HEIC/HEIF、相机 RAW、TIFF 这些别的端打不开，
               转完以后电脑网页、手机浏览器、安卓都能直接看，不会出现「传上去是破图」。 */
            let imgExt = ["jpg", "jpeg", "jpe", "png", "apng", "gif", "webp", "bmp", "heic", "heif",
                          "hif", "avif", "tif", "tiff", "dng", "cr2", "cr3", "nef", "arw", "raf",
                          "orf", "rw2"]
            if mime.hasPrefix("image/") || imgExt.contains(ext) {
                /* 动图（gif/webp）保持原样，转了就不动了 */
                if ext == "gif" || ext == "webp" || ext == "apng" {
                    parent.box.payload = PickedFile(data: raw, name: name, mime: mime,
                                                    isImage: true, hint: "image")
                    return
                }
                if let img = UIImage(data: raw), let jpeg = img.jpegData(compressionQuality: 0.88) {
                    let base = (name as NSString).deletingPathExtension
                    parent.box.payload = PickedFile(data: jpeg, name: base + ".jpg", mime: "image/jpeg",
                                                    isImage: true, hint: "image")
                    return
                }
            }

            let vidExt = ["mp4", "m4v", "mov", "qt", "avi", "mkv", "webm", "flv", "f4v", "wmv",
                          "3gp", "3g2", "mpg", "mpeg", "ts", "m2ts", "ogv", "rmvb", "asf", "vob"]
            let isVid = mime.hasPrefix("video/") || vidExt.contains(ext)
            parent.box.payload = PickedFile(data: raw, name: name,
                                            mime: isVid && mime == "application/octet-stream" ? "video/mp4" : mime,
                                            isImage: false, hint: isVid ? "video" : "file")
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
            parent.presentationMode.wrappedValue.dismiss()
        }
    }
}
