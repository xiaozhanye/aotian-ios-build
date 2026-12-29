import UIKit
import ReplayKit

/// 系统屏幕广播面板（RPSystemBroadcastPickerView）。
///
/// 为什么不用 LiveKit 自带的 `BroadcastManager.shared.requestActivation()`：
/// 它内部是 `let view = RPSystemBroadcastPickerView(); view.triggerPicker()`——
/// 面板既没挂到任何窗口上，`view` 又是局部变量，函数一返回就被释放，
/// 于是「点了没反应」，用户只能再点一次（1.80/1.81 真机日志都是这样）。
///
/// 1.82 挂到窗口上 + 程序化点一次：日志里 `share_panel_click` 有了，但第一次仍然
/// 45 秒 0 帧——那一下被系统吞了。
/// 1.83 又加了个「8/16 秒补点」的自动重试：结果更糟——**补点会把已经弹出来的
/// 「应用选择」面板顶掉**，用户正在选应用的时候面板自己关了，等于怎么点都起不来。
///
/// 1.84 的结论：这个面板是系统管的，**只能由用户亲手点，程序不要代点、也不要补点**。
/// 所以我们把面板做成一枚正常可见的按钮（就是 LiveKit 官方示例的做法）：
///   点「共享屏幕」→ 这里出现一个「开始共享」按钮 + 一行说明
///   → 用户点它 → 系统弹出「应用选择」→ 选「宝付会议」→「开始直播」
/// 共享真正开始（扩展连上、收到第一帧）后这个按钮会自动撤掉，不再挡界面。
enum SharePicker {

    private static var picker: RPSystemBroadcastPickerView?
    private static var tip: UILabel?
    private static var hostWindow: UIWindow?

    /// 扩展 bundle id 来自 Info.plist 的 RTCScreenSharingExtension（cn.gzyzwk.meeting.broadcast）
    private static var extensionID: String {
        (Bundle.main.object(forInfoDictionaryKey: "RTCScreenSharingExtension") as? String) ?? ""
    }

    static var isPresenting: Bool { picker != nil }

    /// 显示「开始共享」按钮。必须在前台调用，后台调用系统不会显示任何东西。
    static func present() {
        DispatchQueue.main.async {
            guard let window = activeWindow() else {
                DiagLog.log("share_panel_no_win", "没找到前台窗口，面板弹不出来")
                return
            }
            dismiss()

            let size: CGFloat = 56
            let v = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: size, height: size))
            let ext = extensionID
            if !ext.isEmpty { v.preferredExtension = ext }
            v.showsMicrophoneButton = false
            v.alpha = 1
            v.backgroundColor = .clear
            v.isUserInteractionEnabled = true
            v.center = CGPoint(x: window.bounds.midX,
                               y: window.bounds.maxY - window.safeAreaInsets.bottom - 110)
            v.layer.cornerRadius = size / 2
            v.layer.shadowColor = UIColor.black.cgColor
            v.layer.shadowOpacity = 0.25
            v.layer.shadowRadius = 8
            v.layer.shadowOffset = CGSize(width: 0, height: 2)
            window.addSubview(v)
            window.bringSubviewToFront(v)
            picker = v
            hostWindow = window

            let label = UILabel()
            label.text = "点这里 → 选「宝付会议」→「开始直播」"
            label.font = .systemFont(ofSize: 13, weight: .semibold)
            label.textColor = .white
            label.backgroundColor = UIColor.black.withAlphaComponent(0.6)
            label.textAlignment = .center
            label.layer.cornerRadius = 8
            label.layer.masksToBounds = true
            label.numberOfLines = 1
            label.sizeToFit()
            var frame = label.frame
            frame.size.width += 20
            frame.size.height += 10
            label.frame = frame
            label.center = CGPoint(x: v.center.x, y: v.center.y - size / 2 - 20)
            label.isUserInteractionEnabled = false
            window.addSubview(label)
            window.bringSubviewToFront(label)
            tip = label

            DiagLog.log("share_panel", "开始共享按钮已显示")

            // 先替用户点一次（1.82 就有的做法）：这一下成功的话系统面板直接弹出来，
            // 用户只需要在面板里选「宝付会议」→「开始直播」。
            // 万一被系统吞掉（1.81/1.82 都遇到过第一次不弹），按钮还在屏幕上，
            // 上面那行字也会告诉用户点它——但**只点这一次，绝不再自动补点**，
            // 因为补点会把用户正在操作的「应用选择」面板顶掉。
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                guard let button = v.subviews.compactMap({ $0 as? UIButton }).first else {
                    DiagLog.log("share_panel_no_btn", "面板里找不到按钮，等用户自己点")
                    return
                }
                button.sendActions(for: .touchUpInside)
                DiagLog.log("share_panel_click", "已模拟点击系统面板（只点这一次）")
            }
        }
    }

    /// 把控件摘掉：共享开始后自动调用，避免挡住会中界面
    static func dismiss() {
        picker?.removeFromSuperview()
        picker = nil
        tip?.removeFromSuperview()
        tip = nil
        hostWindow = nil
    }

    private static func activeWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let active = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        guard let scene = active else { return nil }
        return scene.windows.first(where: { $0.isKeyWindow }) ?? scene.windows.first
    }
}
