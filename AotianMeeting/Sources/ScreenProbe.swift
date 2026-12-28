import AVFoundation
import CoreGraphics
import Foundation
import LiveKit

/// 远端屏幕共享的「真实解码帧宽高」探针。
///
/// 为什么需要这个：
/// LiveKit 给到的 `track.dimensions` 是「发布端声明 / 渲染器回填」的尺寸，
/// 安卓端投屏时它经常和真正解码出来的帧不一致（声明成横的、真实帧是竖的）。
/// 安卓客户端摆共享卡片用的是 VideoSink 收到的**真实帧宽高**（`lastFrameW/H`），
/// 所以安卓端显示一直正常；iOS 之前用 `track.aspectRatio` 自己算尺寸，
/// 一旦两者不一致就会把竖屏投屏摆成中间一条横带。
///
/// 这里直接挂一个渲染器（不带任何 UI），每来一帧取一次 dimensions，
/// 和安卓端用同一口径，彻底不依赖 track 声明的比例。
final class ScreenProbe: NSObject, VideoRenderer, @unchecked Sendable {

    /// 帧尺寸变化回调（主线程）
    var onSize: ((CGFloat, CGFloat) -> Void)?

    private let lock = NSLock()
    private var lastW = 0
    private var lastH = 0

    /// 只是量尺寸，不参与自适应码流决策（交给真正的画面层 VideoView 去报）
    var isAdaptiveStreamEnabled: Bool { false }
    var adaptiveStreamSize: CGSize { .zero }

    func render(frame: VideoFrame, captureDevice: AVCaptureDevice?, captureOptions: VideoCaptureOptions?) {
        /* frame.dimensions 是**旋转前**的缓冲区尺寸，必须按 frame.rotation 转正再算比例。
           安卓投屏实测就是「2400x1080 + rotation=90」：只看原始尺寸会得到 2.222（横屏），
           竖屏手机的画面就被塞进一张横卡片里、只剩中间一条（1.60 就是这么错的）。
           转正后是 1080x2400 = 0.45，和安卓端 fitScreen 拿到的比例一致。 */
        let rawW = Int(frame.dimensions.width)
        let rawH = Int(frame.dimensions.height)
        let deg = frame.rotation.rawValue
        let swap = (deg == 90 || deg == 270)
        let w = swap ? rawH : rawW
        let h = swap ? rawW : rawH
        guard w > 0, h > 0 else { return }

        lock.lock()
        let changed = (w != lastW || h != lastH)
        lastW = w
        lastH = h
        lock.unlock()

        guard changed else { return }
        NSLog("[AotianShare] 远端共享帧 %dx%d（原始 %dx%d rot=%d）", w, h, rawW, rawH, deg)
        let cb = onSize
        DispatchQueue.main.async { cb?(CGFloat(w), CGFloat(h)) }
    }
}
