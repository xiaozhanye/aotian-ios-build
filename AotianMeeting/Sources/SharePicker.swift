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
/// 这里改成：新建的面板**真的挂进当前窗口**、保持强引用到面板弹出之后，
/// 并且等它上屏（layout 过一小会儿）再模拟点击，保证每次点都弹。
enum SharePicker {

    private static var picker: RPSystemBroadcastPickerView?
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

            let v = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 48, height: 48))
            let ext = extensionID
            if !ext.isEmpty { v.preferredExtension = ext }
            v.showsMicrophoneButton = false
            // 不能 isHidden / alpha = 0，系统会把它当成不可见，点了也不弹。
            // 2% 透明放在左上角，肉眼看不见，但对系统是"可见且可点"。
            v.alpha = 0.02
            v.backgroundColor = .clear
            // 程序化 sendActions 不需要 hit-test，关掉交互免得挡住左上角的界面按钮
            v.isUserInteractionEnabled = false
            window.addSubview(v)
            window.bringSubviewToFront(v)
            picker = v
            hostWindow = window

            // 立刻 sendActions 在第一次经常被吞：等一拍（约 0.35s）让它完成上屏再点。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                guard let button = v.subviews.compactMap({ $0 as? UIButton }).first else {
                    DiagLog.log("share_panel_no_btn", "面板里找不到按钮")
                    return
                }
                button.sendActions(for: .touchUpInside)
                DiagLog.log("share_panel_click", "已模拟点击系统面板")
            }
        }
    }

    /// 面板点完 / 共享结束时把隐形控件摘掉，别留在窗口里
    static func dismiss() {
        picker?.removeFromSuperview()
        picker = nil
        hostWindow = nil
    }

    private static func activeWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        guard let scene = active else { return nil }
        return scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first
    }
}
