import SwiftUI

/// 启动页：企业协作平台 + 两张入口卡（与安卓 HomeActivity 一致）
@MainActor
struct HomeView: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject private var updater = UpdateChecker.shared

    private enum HomeDialog: String, Identifiable {
        case hostLogin, create, join, forceLogin
        var id: String { rawValue }
    }

    @State private var dialog: HomeDialog?
    /// 开通房号：App 内打开网页购买页（房号要自己买，不是管理员发的）
    @State private var showBuy = false

    // 登录
    @State private var account = ""
    @State private var password = ""

    // 创建
    @State private var roomTitle = ""
    @State private var hostNick = ""
    @State private var approveJoin = false
    @State private var createMic = true
    @State private var meetingType = 0

    // 加入
    @State private var joinRoom = ""
    @State private var joinNick = ""
    @State private var joinMic = true

    @State private var busy = false
    @State private var forcePair: (String, String)?

    /// 同一账号已有一场会真在进行时（网页端 / 手机浏览器 / 另一台设备开的），
    /// 这台手机上再点「发起会议」不新建，先问一句要不要直接进那场。
    @State private var liveNo = ""
    @State private var liveTitle = ""
    @State private var showLiveAlert = false

    var body: some View {
        content
            .animation(.easeOut(duration: 0.2), value: dialog)
            .sheet(isPresented: $showBuy) {
                BuyWebView()
            }
            .alert("这个账号已有一场会议在进行", isPresented: $showLiveAlert) {
                liveAlertActions
            } message: {
                liveAlertMessage
            }
    }

    /// 启动页主体单独抽出来，避免 body 表达式太长导致 Swift 类型检查超时
    private var content: some View {
        ZStack {
            T.splash.ignoresSafeArea()

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Spacer()
                        Text("ENTERPRISE")
                            .font(.system(size: 11, weight: .bold))
                            .kerning(2.2)
                            .foregroundColor(Color(hex: 0x12245F))
                            .padding(.horizontal, 20)
                            .frame(height: 34)
                            .background(Capsule().fill(Color.white))
                        Spacer()
                    }

                    HStack(spacing: 14) {
                        entryCard(
                            tag: "NEW",
                            tagBg: Color(hex: 0x5CC7FF),
                            title: "发起会议",
                            foot: "开始创建",
                            footColor: Color(hex: 0xBFD8FF)
                        ) {
                            openHostFlow()
                        }

                        entryCard(
                            tag: "JOIN",
                            tagBg: Color.white,
                            title: "加入会议",
                            foot: "立即加入",
                            footColor: .white
                        ) {
                            joinNick = ""
                            joinRoom = ""
                            joinMic = true
                            dialog = .join
                        }
                    }
                    .padding(.top, 46)

                    if store.isAdmin {
                        adminStealthBar
                            .padding(.top, 14)
                    }

                    Text("企业协作平台")
                        .font(.system(size: 30, weight: .bold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .multilineTextAlignment(.center)
                        .padding(.top, 54)

                    Text("Professional Team Collaboration")
                        .font(.system(size: 14))
                        .kerning(0.3)
                        .foregroundColor(Color(hex: 0xC9DBFF))
                        .frame(maxWidth: .infinity)
                        .multilineTextAlignment(.center)
                        .padding(.top, 10)

                    VStack(alignment: .leading, spacing: 16) {
                        Text("安全高效 沟通无忧")
                            .font(.system(size: 20, weight: .bold))
                            .foregroundColor(.white)

                        Text("一键开会，世界同步。\n不止是会议，更是彼此的连接。\n口袋里的会议室，随时为你开启。")
                            .font(.system(size: 16))
                            .foregroundColor(Color(hex: 0xDDE9FF))
                            .lineSpacing(8)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(22)
                    .glass(radius: 26, fill: 0.12, stroke: 0.18)
                    .padding(.top, 26)
                }
                .padding(.horizontal, 22)
                .padding(.top, 46)
                .padding(.bottom, 54)
            }

            // 底部那行版本号：只站在启动页最下面的蓝色留白里，不压内容
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                Text(updater.footText)
                    .font(.system(size: 12))
                    .kerning(0.3)
                    .foregroundColor(Color.white.opacity(0.62))
                    .padding(.vertical, 6)
                    .padding(.horizontal, 16)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        if !updater.newerVersion.isEmpty { updater.present() }
                    }
                    .padding(.bottom, 2)
            }
            .allowsHitTesting(!updater.newerVersion.isEmpty)

            if let dialog = dialog {
                DialogOverlay {
                    switch dialog {
                    case .hostLogin: hostLoginDialog
                    case .create: createDialog
                    case .join: joinDialog
                    case .forceLogin: forceLoginDialog
                    }
                }
                .transition(.opacity)
            }
        }
    }

    @ViewBuilder
    private var liveAlertActions: some View {
        Button("进入会议") { enterLive() }
        Button("开一场新的", role: .cancel) {
            prepareCreate()
            dialog = .create
        }
    }

    private var liveAlertMessage: Text {
        Text("会议号 " + liveNo + "（" + liveTitle + "）\n\n"
             + "网页端或另一台设备正在开这场会，这台手机上直接进去就行，不用再开一场新的。\n"
             + "要真正结束这场会，在会里点「结束会议」。")
    }

    // MARK: - 入口卡

    private func entryCard(tag: String,
                           tagBg: Color,
                           title: String,
                           foot: String,
                           footColor: Color,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                Text(tag)
                    .font(.system(size: 11, weight: .bold))
                    .kerning(1.3)
                    .foregroundColor(Color(hex: 0x0E2C6B))
                    .padding(.horizontal, 16)
                    .frame(height: 30)
                    .background(Capsule().fill(tagBg))

                Spacer(minLength: 8)

                Text(title)
                    .font(.system(size: 27, weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    Text(foot)
                        .font(.system(size: 13.5))
                        .foregroundColor(footColor)
                    Text("→")
                        .font(.system(size: 15))
                        .foregroundColor(footColor)
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: 186)
            .glass()
        }
        .tapScale()
    }

    // MARK: - 发起会议

    /// 管理员专用：首页「隐身模式」入口（房主账号永远不会看到这一条）
    private var adminStealthBar: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(Color(hex: 0x8B5CF6).opacity(0.24))
                    .frame(width: 38, height: 38)
                Text("◉")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundColor(Color(hex: 0xC4B5FD))
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("隐身模式")
                    .font(.system(size: 15.5, weight: .bold))
                    .foregroundColor(.white)
                Text("查看全部会议，进去旁听，会里的人看不到你")
                    .font(.system(size: 11.5))
                    .foregroundColor(Color(hex: 0xC9DBFF))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }

            Spacer(minLength: 4)

            Button {
                store.exitAdmin()
            } label: {
                Text("退出")
                    .font(.system(size: 12.5))
                    .foregroundColor(Color(hex: 0xC9DBFF))
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(Capsule().stroke(Color.white.opacity(0.35), lineWidth: 1))
            }
            .buttonStyle(.plain)

            Text("→")
                .font(.system(size: 16, weight: .bold))
                .foregroundColor(Color(hex: 0xC4B5FD))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.white.opacity(0.10))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(Color(hex: 0x8B5CF6).opacity(0.55), lineWidth: 1)
                )
        )
        .contentShape(Rectangle())
        .onTapGesture { store.goStealth() }
    }
    private func openHostFlow() {
        if store.isAdmin {
            store.showToast("管理员账号只用于巡查，不能开房。要开会请用房主账号登录。")
            return
        }
        if store.me == nil {
            // 登录态不跨进程保留，这里也不再预填上一个账号，换账号直接输新的
            account = ""
            password = ""
            dialog = .hostLogin
        } else {
            checkLiveThenCreate()
        }
    }

    /// 同账号多端算「同一个人」：已有一场会真有人在里面时不弹创建框，直接问要不要进那场。
    /// 判据是服务端 act=info 的 live（那间会此刻 LiveKit 里确实有人）。
    private func checkLiveThenCreate() {
        Task {
            let r = await Api.shared.hostInfo()
            let live = r.ok && r.i("live") == 1 && !r.s("room").isEmpty
            if live {
                liveNo = r.s("room")
                liveTitle = r.s("title").isEmpty ? "会议" : r.s("title")
                showLiveAlert = true
            } else {
                prepareCreate()
                dialog = .create
            }
        }
    }

    /// 直接进已经在进行的那场会（走「创建成功」页，会议号就是它本身）
    private func enterLive() {
        let nick = store.me?.nickname ?? store.nickname
        let created = CreatedRoom(
            room: liveNo,
            title: liveTitle,
            owner: nick,
            expire: "",
            name: nick,
            approve: false
        )
        store.lastRoom = liveNo
        withAnimation(.easeInOut(duration: 0.22)) {
            store.route = .created(created)
        }
    }

    private func prepareCreate() {
        // 每次打开创建弹窗都留空，让房主自己填（不预填上次的名称）
        hostNick = ""
        roomTitle = ""
        approveJoin = false
        createMic = true
        meetingType = 0
    }

    // MARK: - 弹窗内容

    private var hostLoginDialog: some View {
        DialogCard {
            VStack(alignment: .leading, spacing: 0) {
                DialogTitleRow(title: "房主登录") { dialog = nil }

                Text("房号需自行购买套餐开通：还没有房号就点左下角「开通房号」，选购套餐付款后自动生成房号和密码")
                    .font(.system(size: 12.5))
                    .foregroundColor(Color(hex: 0xC7D8FF))
                    .padding(.top, 6)

                DarkField(placeholder: "房主账号", text: $account)
                    .padding(.top, 20)

                DarkField(placeholder: "密码", text: $password, secure: true)
                    .padding(.top, 12)

                /* 底部：左边开通房号、右边登录（房号要自己买，App 不提供注册） */
                HStack(spacing: 12) {
                    Button {
                        showBuy = true
                    } label: {
                        Text("开通房号")
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 50)
                            .background(
                                RoundedRectangle(cornerRadius: 25, style: .continuous)
                                    .stroke(Color.white.opacity(0.55), lineWidth: 1)
                            )
                    }
                    .tapScale()

                    Button {
                        Task { await submitLogin() }
                    } label: {
                        HStack(spacing: 8) {
                            if busy { ProgressView().progressViewStyle(CircularProgressViewStyle(tint: T.brandDeep)) }
                            Text(busy ? "登录中…" : "登录")
                                .font(.system(size: 15.5, weight: .bold))
                                .foregroundColor(T.brandDeep)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 50)
                        .background(Capsule().fill(Color.white))
                    }
                    .disabled(busy)
                    .tapScale()
                }
                .padding(.top, 22)
            }
        }
    }

    private var createDialog: some View {
        DialogCard {
            VStack(alignment: .leading, spacing: 0) {
                DialogTitleRow(title: "创建会议室") { dialog = nil }

                DarkField(placeholder: "会议室名称", text: $roomTitle, maxLength: 40)
                    .padding(.top, 18)

                DarkField(placeholder: "您的昵称", text: $hostNick, maxLength: 16)
                    .padding(.top, 12)

                Text("会议类型")
                    .font(.system(size: 13))
                    .foregroundColor(Color(hex: 0xC7D8FF))
                    .padding(.top, 20)

                HStack(spacing: 8) {
                    typePill("自由发言房间", index: 0)
                    typePill("主持人模式", index: 1)
                    typePill("演讲模式", index: 2)
                }
                .padding(.top, 10)

                VStack(spacing: 10) {
                    DarkToggleRow(title: "入会时开启麦克风",
                                  subtitle: "参会者进入后默认打开麦克风",
                                  isOn: $createMic)

                    DarkToggleRow(title: "需主持人同意方可入会",
                                  subtitle: "开启后房主需要审批才能进入",
                                  isOn: $approveJoin)
                }
                .padding(.top, 16)

                Button {
                    Task { await submitCreate() }
                } label: {
                    HStack(spacing: 8) {
                        if busy { ProgressView().progressViewStyle(CircularProgressViewStyle(tint: T.brandDeep)) }
                        Text(busy ? "创建中…" : "+  确认创建")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(T.brandDeep)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background(Capsule().fill(Color.white))
                }
                .disabled(busy)
                .tapScale()
                .padding(.top, 22)
            }
        }
    }

    private func typePill(_ title: String, index: Int) -> some View {
        let on = meetingType == index
        return Button {
            meetingType = index
        } label: {
            Text(title)
                .font(.system(size: 12.5))
                .foregroundColor(on ? T.brandDeep : Color(hex: 0xDDE9FF))
                .frame(maxWidth: .infinity)
                .frame(height: 40)
                .background(
                    Group {
                        if on {
                            Capsule().fill(Color.white)
                        } else {
                            Capsule().stroke(Color.white.opacity(0.4), lineWidth: 1)
                        }
                    }
                )
        }
        .tapScale()
    }

    private var joinDialog: some View {
        DialogCard {
            VStack(alignment: .leading, spacing: 0) {
                DialogTitleRow(title: "加入会议室") { dialog = nil }

                DarkField(placeholder: "会议室 ID（6 位会议号）",
                          text: $joinRoom,
                          keyboard: .numberPad,
                          maxLength: 12)
                    .padding(.top, 18)

                DarkField(placeholder: "您的昵称", text: $joinNick, maxLength: 16)
                    .padding(.top, 12)

                DarkToggleRow(title: "入会时开启麦克风",
                              subtitle: "进入后默认打开麦克风",
                              isOn: $joinMic)
                    .padding(.top, 14)

                Button {
                    submitJoin()
                } label: {
                    Text("→  确认加入")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(T.brandDeep)
                        .frame(maxWidth: .infinity)
                        .frame(height: 52)
                        .background(Capsule().fill(Color.white))
                }
                .tapScale()
                .padding(.top, 22)
            }
        }
    }

    private var forceLoginDialog: some View {
        DialogCard {
            VStack(alignment: .leading, spacing: 0) {
                DialogTitleRow(title: "登录失败") { dialog = nil }

                Text("该账号已在其他设备登陆。要在这台手机上重新登录吗？")
                    .font(.system(size: 14))
                    .foregroundColor(.white)
                    .lineSpacing(4)
                    .padding(.top, 8)

                HStack(spacing: 12) {
                    Button {
                        dialog = nil
                    } label: {
                        Text("取消")
                            .font(.system(size: 15.5))
                            .foregroundColor(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 50)
                            .background(
                                RoundedRectangle(cornerRadius: 25, style: .continuous)
                                    .stroke(Color.white.opacity(0.55), lineWidth: 1)
                            )
                    }
                    .tapScale()

                    Button {
                        Task { await submitForceLogin() }
                    } label: {
                        Text("重新登录")
                            .font(.system(size: 15.5, weight: .bold))
                            .foregroundColor(T.brandDeep)
                            .frame(maxWidth: .infinity)
                            .frame(height: 50)
                            .background(Capsule().fill(Color.white))
                    }
                    .tapScale()
                }
                .padding(.top, 22)
            }
        }
    }

    // MARK: - 动作

    private func submitLogin() async {
        let acc = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !acc.isEmpty, !password.isEmpty else {
            store.showToast("账号和密码都要填")
            return
        }
        busy = true
        let result = await store.login(account: acc, password: password)
        busy = false

        if result.ok {
            store.showToast(result.msg)
            // 管理员：不建房、不入会，留在首页，首页会亮出「隐身模式」入口
            if store.isAdmin {
                store.showToast("管理员登录成功，可在首页进入隐身模式")
            } else {
                prepareCreate()
                dialog = .create
            }
        } else if result.needForce {
            forcePair = (acc, password)
            dialog = .forceLogin
        } else {
            store.showToast(result.msg)
        }
    }

    private func submitForceLogin() async {
        guard let pair = forcePair else { return }
        busy = true
        let result = await store.forceLogin(account: pair.0, password: pair.1)
        busy = false
        if result.ok {
            store.showToast(result.msg)
            if store.isAdmin {
                store.showToast("管理员登录成功，可在首页进入隐身模式")
            } else {
                prepareCreate()
                dialog = .create
            }
        } else {
            store.showToast(result.msg)
        }
    }

    private func submitCreate() async {
        let title = roomTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else {
            store.showToast("请填写会议室名称")
            return
        }
        busy = true
        let modeKeys = ["free", "host", "speech"]
        let mode = modeKeys[min(max(meetingType, 0), 2)]
        let result = await store.createRoom(title: title, approve: approveJoin, name: hostNick, mode: mode, wantMic: createMic)
        busy = false

        if let created = result.room {
            dialog = nil
            withAnimation(.easeInOut(duration: 0.22)) {
                store.route = .created(created)
            }
        } else if result.needLogin {
            dialog = .hostLogin
            store.showToast("登录已过期，请重新登录")
        } else {
            store.showToast(result.msg)
        }
    }

    private func submitJoin() {
        let room = joinRoom.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !room.isEmpty else {
            store.showToast("请填写会议号")
            return
        }
        let nick = joinNick.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = nick.isEmpty ? "手机用户\(Int.random(in: 100...999))" : nick
        store.lastName = name
        store.lastRoom = room
        dialog = nil
        store.goMeeting(MeetingConfig(roomNo: room, name: name, wantMic: joinMic))
    }

}
