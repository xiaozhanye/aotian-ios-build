import AVFoundation
import CoreGraphics
import Foundation
import LiveKit

/// 「帧到底进没进 WebRTC」探针。
///
/// 挂到本地屏幕轨道上：LiveKit 的 VideoCapturer 只有在帧真的交给 WebRTC
/// 编码器之前才 notify rendererDelegates，所以这里的计数＝进了编码器的帧数。
///
/// 和 `ShareReceiver.frames`（从扩展收到的帧数）一比，就能分清卡在哪一段：
///   - 两边都在涨：链路是通的，问题在服务端/接收端
///   - 收到涨、这里不涨：帧被 WebRTC 层丢掉了（1.82 的自愈就是针对这种情况重建轨道）
///   - 两边都不涨：扩展/系统侧没画面
final class ShareTap: NSObject, VideoRenderer, @unchecked Sendable {

    private let lock = NSLock()
    private var n = 0
    private var at: Date?

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return n
    }

    var lastFrameAt: Date? {
        lock.lock()
        defer { lock.unlock() }
        return at
    }

    func reset() {
        lock.lock()
        n = 0
        at = nil
        lock.unlock()
    }

    // 只是数帧，不参与自适应码流决策
    var isAdaptiveStreamEnabled: Bool { false }
    var adaptiveStreamSize: CGSize { .zero }

    func render(frame: VideoFrame,
                captureDevice: AVCaptureDevice?,
                captureOptions: VideoCaptureOptions?) {
        lock.lock()
        n += 1
        at = Date()
        lock.unlock()
    }
}
