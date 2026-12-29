import UIKit
import ReplayKit

/// 系统屏幕广播面板（RPSystemBroadcastPickerView）。
///
/// 为什么不用 LiveKit 自带的 `BroadcastManager.shared.requestActivation()`：
/// 它内部是 `let view = RPSystemBroadcastPickerView(); view.triggerPicker()`——
/// 面板既没挂到任何窗口上，`view` 又是局部变量，函数一返回就被释放。
/// iOS 17 以后这种写法经常「点了没反应」：真机日志里 1.80/1.81 都出现过
/// 「第一次点共享 → 45 秒 0 帧 → 再点一次才好」，就是这里被系统吞掉了。
///
/// 1.83 起改成「两条路都留着」：
///   ① 面板真的挂进当前窗口、保持强引用，等它上屏后自动点一次（用户点一下共享就直接弹面板）；
///   ② 这个面板本身**可见、可点**，就摆在屏幕下方中间，上面带一行说明文字。
///      自动点被系统吞掉时（1.81/1.82 都出现过），用户照着文字点一下这个按钮就行，
///      不用退出去再点一次共享。
enum SharePicker {

    private static var picker: RPSystemBroadcastPickerView?
    private static var tip: UILabel?
    private static var hostWindow: UIWindow?

    /// 扩展 bundle id 来自 Info.plist 的 RTCScreenSharingExtension（cn.gzyzwk.meeting.broadcast）
    private static var extensionID: String {
        (Bundle.main.object(forInfoDictionaryKey: "RTCScreenSharingExtension") as? String) ?? ""
    }

    /// 弹出系统面板。必须在前台调用，后台调用系统不会显示任何东西。
    static func present() {
        DispatchQueue.main.async {
            guard let window = activeWindow() else {
                DiagLog.log("share_panel_no_win", "没找到前台窗口，面板弹不出来")
                return
            }
            dismiss()

            let size: CGFloat = 64
            let v = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: size, height: size))
            let ext = extensionID
            if !ext.isEmpty { v.preferredExtension = ext }
            v.showsMicrophoneButton = false
            v.alpha = 0.92
            v.backgroundColor = .clear
            // 允许用户自己点：自动点被系统吞掉时这是唯一的补救入口
            v.isUserInteractionEnabled = true
            v.center = CGPoint(x: window.bounds.midX, y: window.bounds.maxY - window.safeAreaInsets.bottom - 92)
            window.addSubview(v)
            window.bringSubviewToFront(v)
            picker = v
            hostWindow = window

            let label = UILabel()
            label.text = "没弹出面板？点下面这个按钮开始共享"
            label.font = .systemFont(ofSize: 13, weight: .medium)
            label.textColor = .white
            label.backgroundColor = UIColor.black.withAlphaComponent(0.55)
            label.textAlignment = .center
            label.layer.cornerRadius = 8
            label.layer.masksToBounds = true
            label.numberOfLines = 1
            label.sizeToFit()
            var frame = label.frame
            frame.size.width += 20
            frame.size.height += 10
            label.frame = frame
            label.center = CGPoint(x: v.center.x, y: v.center.y - size / 2 - 22)
            window.addSubview(label)
            window.bringSubviewToFront(label)
            tip = label

            // 立刻 sendActions 在第一次经常被吞：等一拍（约 0.35s）让它完成上屏再点。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                guard let button = v.subviews.compactMap({ $0 as? UIButton }).first else {
                    DiagLog.log("share_panel_no_btn", "面板里找不到按钮，等用户自己点")
                    return
                }
                button.sendActions(for: .touchUpInside)
                DiagLog.log("share_panel_click", "已模拟点击系统面板")
            }
        }
    }

    /// 面板点完 / 共享结束时把控件摘掉，别留在窗口里
    static func dismiss() {
        picker?.removeFromSuperview()
        picker = nil
        tip?.removeFromSuperview()
        tip = nil
        hostWindow = nil
    }

    /// 等了十几秒还没见到扩展连上：再点一次面板（1.83）
    /// 1.81/1.82 的真机日志都是「第一次 45 秒 0 帧、第二次 6 秒就通」，
    /// 说明第一次那一下点被系统吞了，这里补一次重试，用户不用退出去重来。
    static func repoke() {
        DispatchQueue.main.async {
            guard let v = picker else {
                DiagLog.log("share_panel_repoke_lost", "面板已经不在窗口上，重新弹")
                present()
                return
            }
            guard let button = v.subviews.compactMap({ $0 as? UIButton }).first else {
                DiagLog.log("share_panel_repoke_nobtn", "面板里找不到按钮，等用户自己点")
                return
            }
            button.sendActions(for: .touchUpInside)
            DiagLog.log("share_panel_repoke", "再次模拟点击系统面板")
        }
    }

    private static func activeWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        guard let scene = active else { return nil }
        return scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first
    }
}
