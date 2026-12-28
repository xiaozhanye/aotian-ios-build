import Foundation
import SwiftUI
import UIKit
import LiveKit

/// iOS 侧的会中「协助」状态机。
///
/// iOS 只能当协助方（CONTROLLER）：系统不允许 App 向别的 App 注入触摸，
/// 所以「被别人远程操作」在 iPhone 上做不到；看对方屏幕、操作对方安卓手机是可以的。
///
/// 状态变化通过 `onUpdate` 回调交给 MeetingModel 转成 @Published，
/// 这样 SwiftUI 只观察 MeetingModel 一个对象，不用在嵌套 ObservableObject 之间转发。
@MainActor
final class AssistCenter {

    enum Role { case none, controller }

    struct Incoming: Equatable {
        let id: String
        let name: String
    }

    private(set) var role: Role = .none { didSet { poke() } }
    private(set) var peerId = "" { didSet { poke() } }
    private(set) var peerName = "" { didSet { poke() } }
    private(set) var incoming: Incoming? { didSet { poke() } }
    /// 一次性提示，UI 转成 toast 后置空
    var note: String? { didSet { poke() } }

    var onUpdate: (() -> Void)?

    private weak var room: Room?
    private var myId = ""
    private var myName = ""

    private func poke() { onUpdate?() }

    func attach(room: Room?, myId: String, myName: String) {
        self.room = room
        self.myId = myId
        self.myName = myName
    }

    private func send(_ json: [String: Any]) {
        guard let room,
              JSONSerialization.isValidJSONObject(json),
              let d = try? JSONSerialization.data(withJSONObject: json) else { return }
        Task {
            try? await room.localParticipant.publish(data: d,
                                                     options: DataPublishOptions(reliable: true))
        }
    }

    /// 收到数据：返回 true 表示属于协助协议，已处理（不要再当聊天解析）
    func onPayload(_ obj: [String: Any]) -> Bool {
        let t = obj["t"] as? String ?? ""
        guard t.hasPrefix("assist_") else { return false }
        let from = obj["id"] as? String ?? ""
        let to = obj["to"] as? String ?? ""
        let nm = obj["n"] as? String ?? "对方"

        switch t {
        case "assist_req":
            guard to == myId else { return true }
            if role != .none {
                // 已经在协助别人，直接回绝，免得两路控制打起来
                send(["t": "assist_deny", "id": myId, "n": myName, "to": from])
                return true
            }
            incoming = Incoming(id: from, name: nm)

        case "assist_meta":
            guard to == myId, from == peerId else { return true }
            note = "已连上，直接点画面就能操作对方手机"

        case "assist_ok":
            // iOS 不会作为被协助方，忽略
            break

        case "assist_deny":
            guard to == myId else { return true }
            note = "\(nm) 拒绝了远程协助请求"

        case "assist_cmd":
            // iOS 不执行指令（不能注入触摸）
            break

        case "assist_ack":
            // 只有失败才提示，成功不打扰
            guard to == myId, from == peerId else { return true }
            if (obj["ok"] as? Bool) == false {
                note = "这次点击没落到对方屏幕上，可以再点一次"
            }

        case "assist_end":
            guard to == myId else { return true }
            if peerId.isEmpty || from == peerId {
                reset()
                note = (obj["why"] as? String) ?? "远程协助已结束"
            }

        default:
            break
        }
        return true
    }

    func accept() {
        guard let inc = incoming else { return }
        incoming = nil
        role = .controller
        peerId = inc.id
        peerName = inc.name
        send(["t": "assist_ok", "id": myId, "n": myName, "to": inc.id])
        note = "已同意，等「\(inc.name)」允许屏幕录制后就能操作"
    }

    func deny() {
        guard let inc = incoming else { return }
        incoming = nil
        send(["t": "assist_deny", "id": myId, "n": myName, "to": inc.id])
    }

    func end(_ why: String = "已结束远程协助") {
        if !peerId.isEmpty {
            send(["t": "assist_end", "id": myId, "to": peerId, "why": why])
        }
        reset()
        note = why
    }

    func reset() {
        role = .none
        peerId = ""
        peerName = ""
    }

    /// 发送一条手势指令；u/v 为画面内的归一化比例（0～1）
    func cmd(_ a: String,
             u: Double? = nil, v: Double? = nil,
             u2: Double? = nil, v2: Double? = nil) {
        guard role == .controller, !peerId.isEmpty else { return }
        var j: [String: Any] = ["t": "assist_cmd", "id": myId, "to": peerId, "a": a]
        if let u { j["x"] = u }
        if let v { j["y"] = v }
        if let u2 { j["x2"] = u2 }
        if let v2 { j["y2"] = v2 }
        send(j)
    }
}

/// 覆盖在对方共享画面上的透明触摸层：点击 / 长按 / 滑动 → 归一化比例。
/// 用 UIKit 的 touches 而不是 SwiftUI DragGesture，长按与滑动判定更稳。
struct AssistTouchLayer: UIViewRepresentable {
    let onTap: (CGFloat, CGFloat) -> Void
    let onLong: (CGFloat, CGFloat) -> Void
    let onSwipe: (CGFloat, CGFloat, CGFloat, CGFloat) -> Void
    /// 画面内容的真实宽高比（宽/高，由 VideoSurface 扫像素量出来）；<=0 表示还没测出来
    var contentAspect: CGFloat = 0
    /// 画面在容器里是裁满（true）还是等比留黑（false）
    var fill: Bool = true

    func makeUIView(context: Context) -> AssistTouchUIView {
        let v = AssistTouchUIView()
        v.backgroundColor = .clear
        v.isMultipleTouchEnabled = false
        v.onTap = onTap
        v.onLong = onLong
        v.onSwipe = onSwipe
        v.contentAspect = contentAspect
        v.fill = fill
        return v
    }

    func updateUIView(_ uiView: AssistTouchUIView, context: Context) {
        uiView.onTap = onTap
        uiView.onLong = onLong
        uiView.onSwipe = onSwipe
        uiView.contentAspect = contentAspect
        uiView.fill = fill
    }
}

final class AssistTouchUIView: UIView {

    var onTap: ((CGFloat, CGFloat) -> Void)?
    var onLong: ((CGFloat, CGFloat) -> Void)?
    var onSwipe: ((CGFloat, CGFloat, CGFloat, CGFloat) -> Void)?
    var contentAspect: CGFloat = 0
    var fill: Bool = true

    private var start: CGPoint = .zero
    private var longTimer: Timer?
    private var longFired = false
    private let moveTolerance: CGFloat = 12

    /// 容器坐标 → 对方屏幕上的归一化比例。
    ///
    /// 不能直接用「点在容器里的百分比」：共享画面是 aspectFill 铺在卡片/全屏上的，
    /// 左右（或上下）会被裁掉一截，照容器百分比算出来的点会整体往外偏，
    /// 表现为「明明点在图标上，对方却在别处点了一下」。
    /// 这里先按内容宽高比把画面真实显示矩形算出来，再把点反算回去，裁掉的部分夹到 0/1。
    private func norm(_ p: CGPoint) -> (CGFloat, CGFloat) {
        let cw = max(1, bounds.width)
        let ch = max(1, bounds.height)
        var dw = cw
        var dh = ch
        var ox: CGFloat = 0
        var oy: CGFloat = 0
        if contentAspect > 0.01 {
            let s = fill ? max(cw / contentAspect, ch) : min(cw / contentAspect, ch)
            dw = max(1, contentAspect * s)
            dh = max(1, s)
            ox = (cw - dw) / 2
            oy = (ch - dh) / 2
        }
        let u = (p.x - ox) / dw
        let v = (p.y - oy) / dh
        return (min(max(u, 0), 1), min(max(v, 0), 1))
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touches.first else { return }
        start = t.location(in: self)
        longFired = false
        longTimer?.invalidate()
        longTimer = Timer.scheduledTimer(withTimeInterval: 0.52, repeats: false) { [weak self] _ in
            guard let self, !self.longFired else { return }
            self.longFired = true
            let (u, v) = self.norm(self.start)
            self.onLong?(u, v)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let t = touches.first else { return }
        let p = t.location(in: self)
        if abs(p.x - start.x) > moveTolerance || abs(p.y - start.y) > moveTolerance {
            longTimer?.invalidate()
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        longTimer?.invalidate()
        guard let t = touches.first else { return }
        if longFired {
            longFired = false
            return
        }
        let p = t.location(in: self)
        if hypot(p.x - start.x, p.y - start.y) > 18 {
            let (u1, v1) = norm(start)
            let (u2, v2) = norm(p)
            onSwipe?(u1, v1, u2, v2)
        } else {
            let (u, v) = norm(p)
            onTap?(u, v)
        }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        longTimer?.invalidate()
        // 触摸被上层手势抢走（SwiftUI 父视图的 TapGesture 会 cancelsTouchesInView）时，
        // 只要没长按过、位移也在点击范围内，就把这一次点击补发出去，别让用户白点。
        if !longFired, let t = touches.first {
            let p = t.location(in: self)
            if hypot(p.x - start.x, p.y - start.y) <= 18 {
                longFired = true
                let (u, v) = norm(p)
                onTap?(u, v)
                return
            }
        }
        longFired = false
    }
}
