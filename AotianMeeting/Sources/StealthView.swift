import SwiftUI

/// 管理员「会议室选择」里的一行
struct StealthRoom: Identifiable {
    let id: String
    let title: String
    let owner: String
    let state: String
    let usable: Bool
    let people: Int
    let expire: String
    let visits: Int
    let hasPwd: Bool
}

/// 管理员隐身模式：列出全站会议室，选一间隐身进去（不进成员列表、不上麦、不开摄像头）
@MainActor
struct StealthView: View {
    @EnvironmentObject private var store: AppStore

    @State private var rooms: [StealthRoom] = []
    @State private var kw = ""
    @State private var loading = false
    @State private var err = ""
    @State private var total = 0
    @State private var good = 0
    @State private var off = 0
    @State private var confirmRoom: StealthRoom?

    var body: some View {
        VStack(spacing: 0) {
            header
            searchBar
            stats
            list
        }
        .background(T.bg.ignoresSafeArea())
        .task { await load() }
        .alert("隐身进入", isPresented: Binding(
            get: { confirmRoom != nil },
            set: { if !$0 { confirmRoom = nil } }
        )) {
            Button("进入") {
                if let r = confirmRoom { store.enterStealth(r.id) }
                confirmRoom = nil
            }
            Button("取消", role: .cancel) { confirmRoom = nil }
        } message: {
            Text(confirmMessage)
        }
    }

    private var confirmMessage: String {
        guard let r = confirmRoom else { return "" }
        var s = "会议号 \(r.id)"
        if r.people > 0 { s += "，当前 \(r.people) 人在会" }
        s += "。\n你将以隐身身份进入：不进成员列表、不计在线人数、不上麦、不开摄像头。"
        return s
    }

    // MARK: - 头部

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("隐身模式")
                        .font(.system(size: 21, weight: .heavy))
                        .foregroundColor(.white)
                    Text("管理员 \(store.adminName)｜全站会议室都能进，只看和听")
                        .font(.system(size: 12))
                        .foregroundColor(.white.opacity(0.88))
                }
                Spacer()
                Menu {
                    Button("刷新列表") { Task { await load() } }
                    Button("退出管理员", role: .destructive) {
                        Task {
                            _ = await Api.shared.logout()
                            store.exitAdmin()
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 34, height: 30)
                        .background(Color.white.opacity(0.18))
                        .clipShape(Capsule())
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.top, 16)
        .padding(.bottom, 20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(T.splash)
    }

    // MARK: - 搜索

    private var searchBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(T.faint)
                TextField("会议号或会议室名称", text: $kw)
                    .font(.system(size: 14))
                    .submitLabel(.search)
                    .onSubmit { Task { await load() } }
                if !kw.isEmpty {
                    Button {
                        kw = ""
                        Task { await load() }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundColor(T.faint)
                    }
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 40)
            .background(T.card)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(T.line, lineWidth: 1))

            Button {
                Task { await load() }
            } label: {
                Text(loading ? "…" : "搜索")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 60, height: 40)
                    .background(T.brand)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
            }
            .disabled(loading)
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
    }

    // MARK: - 统计

    private var stats: some View {
        HStack(spacing: 10) {
            statCard("会议室", "\(total)", T.brand)
            statCard("可进", "\(good)", T.ok)
            statCard("停用/到期", "\(off)", T.muted)
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
    }

    private func statCard(_ title: String, _ value: String, _ color: Color) -> some View {
        VStack(spacing: 4) {
            Text(value)
                .font(.system(size: 22, weight: .heavy, design: .rounded))
                .foregroundColor(color)
            Text(title)
                .font(.system(size: 11))
                .foregroundColor(T.muted)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
        .background(T.card)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(T.line, lineWidth: 1))
    }

    // MARK: - 列表

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                if !err.isEmpty {
                    Text(err)
                        .font(.system(size: 13))
                        .foregroundColor(T.danger)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                }
                if rooms.isEmpty && !loading {
                    VStack(spacing: 8) {
                        Image(systemName: "rectangle.stack.badge.person.crop")
                            .font(.system(size: 30))
                            .foregroundColor(T.faint)
                        Text(err.isEmpty ? "还没有会议室" : "没加载出来")
                            .font(.system(size: 13))
                            .foregroundColor(T.muted)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
                }
                ForEach(rooms) { room in
                    card(room)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 26)
        }
        .refreshable { await load() }
    }

    private func card(_ r: StealthRoom) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                Text(r.id)
                    .font(.system(size: 19, weight: .heavy, design: .monospaced))
                    .foregroundColor(T.ink)
                if r.hasPwd {
                    tag("有密码", T.muted, T.lite)
                }
                Spacer()
                tag(r.state, r.state == "生效中" ? T.ok : T.muted,
                    r.state == "生效中" ? Color(hex: 0xE8F7EE) : T.lite)
            }

            Text(r.title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(T.text)
                .lineLimit(1)

            HStack(spacing: 10) {
                meta("person.2.fill", "\(r.people) 人")
                meta("crown.fill", r.owner.isEmpty ? "—" : r.owner)
                meta("clock", r.expire.isEmpty ? "—" : r.expire)
                Spacer()
                meta("arrow.right.to.line", "进会 \(r.visits) 次")
            }

            Button {
                confirmRoom = r
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "eye.fill").font(.system(size: 12, weight: .bold))
                    Text("隐身进入").font(.system(size: 14, weight: .bold))
                }
                .foregroundColor(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 40)
                .background(r.usable ? T.brand : T.faint)
                .clipShape(RoundedRectangle(cornerRadius: 9))
            }
            .disabled(!r.usable)
        }
        .padding(14)
        .background(T.card)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(T.line, lineWidth: 1))
    }

    private func tag(_ text: String, _ fg: Color, _ bg: Color) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(fg)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(bg)
            .clipShape(Capsule())
    }

    private func meta(_ icon: String, _ text: String) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 10))
                .foregroundColor(T.faint)
            Text(text)
                .font(.system(size: 11))
                .foregroundColor(T.muted)
                .lineLimit(1)
        }
    }

    // MARK: - 数据

    private func load() async {
        loading = true
        err = ""
        let r = await Api.shared.rooms(q: kw.trimmingCharacters(in: .whitespacesAndNewlines))
        loading = false
        guard r.ok else {
            err = r.s("msg").isEmpty ? "列表没加载出来，检查网络后下拉重试" : r.s("msg")
            return
        }
        total = r.i("all")
        good = r.i("good")
        off = r.i("off")
        if total == 0 { total = r.arr("rooms").count }
        rooms = r.arr("rooms").map { j in
            StealthRoom(
                id: j.s("room"),
                title: j.s("title").isEmpty ? j.s("room") : j.s("title"),
                owner: j.s("owner"),
                state: j.s("state"),
                usable: j.b("usable"),
                people: j.i("people"),
                expire: j.s("expire"),
                visits: j.i("visits"),
                hasPwd: j.b("has_pwd")
            )
        }
        .filter { !$0.id.isEmpty }
    }
}
