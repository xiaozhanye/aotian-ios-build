import AVFoundation
import SwiftUI
import LiveKit
import UIKit

/// 屏幕共享画面层：**自己拿解码出来的像素来画**，不依赖 LiveKit `VideoView` 的几何计算。
///
/// 为什么不用 `VideoView`（1.45～1.62 反复回归的第一层根因）：
/// `VideoView` 摆画面用的是 `track.dimensions`，而它在收到帧后会把 dimensions 改写成
/// 「解码帧宽高」。发布端声明的是竖屏 1080×2400（0.450），实际解码帧却是 2400×1080（2.222），
/// 于是渲染层被裁成一条横带，竖屏画面在里面等比缩，成了「大黑卡中间一小条」。
///
/// 为什么 1.63 换成 AVSampleBufferDisplayLayer 之后**看起来还是小**（第二层根因，1.65 修）：
/// 解码帧是 2400×1080 的横画布，而里面真正有内容的只有中间那一竖条（约 486×1080），
/// 左右是发布端编码时就压进去的纯黑边。`.resizeAspect` 是「整块画布等比放进来」，
/// 于是画布被缩到卡片宽 402pt → 高只有 181pt，内容也就只有 81×181pt。
/// 也就是说：只要不把「画进去的黑边」裁掉，画面永远只有卡片高度的 45%。
///
/// 1.65 的做法：
///   1) 首帧直接扫像素，量出真正有内容的矩形（bbox），算出内容宽高比；
///   2) 把内容宽高比回传给 SwiftUI，卡片按这个比例在舞台里放到最大；
///   3) 视频层用 `.resizeAspectFill`，把编码时压进去的黑边裁掉。
/// 全程不用任何「声明值」，只信解码出来的像素。
struct VideoSurface: UIViewRepresentable {

    let track: VideoTrack
    /// true = 裁满容器（把画布里的黑边裁掉）；false = 整块画布等比可见
    var fill: Bool = false
    /// 回传「内容矩形」的真实宽高比（已按帧旋转转正）
    var onContentAspect: ((CGFloat) -> Void)? = nil

    func makeUIView(context: Context) -> ShareVideoView {
        let v = ShareVideoView()
        v.onContentAspect = onContentAspect
        return v
    }

    func updateUIView(_ uiView: ShareVideoView, context: Context) {
        uiView.gravity = fill ? .resizeAspectFill : .resizeAspect
        uiView.onContentAspect = onContentAspect
        uiView.attach(track)
    }

    static func dismantleUIView(_ uiView: ShareVideoView, coordinator: ()) {
        uiView.detach()
    }
}

/// 直接把 `VideoFrame` 画出来的视图（AVSampleBufferDisplayLayer 支持 NV12/I420/BGRA，零拷贝）。
final class ShareVideoView: UIView, VideoRenderer, @unchecked Sendable {

    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }

    private var displayLayer: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }

    private let lock = NSLock()
    private var angle: CGFloat = 0
    private var drawCount = 0
    private var lastMeasured = -999
    private var analyzedSize: CGSize = .zero
    /// 一个量出来的「内容宽高比」只算一个样本，够几个样本再取中位数：
    /// 头一两帧可能是关键帧/灰帧，单次测量容易被带偏（1.65 就是这么被带偏的）
    private var samples: [CGFloat] = []
    private var reportedAspect: CGFloat = 0
    private var dumps = 0
    private weak var attached: VideoTrack?

    private static let ci = CIContext(options: [.useSoftwareRenderer: false])

    var onContentAspect: ((CGFloat) -> Void)?

    var gravity: AVLayerVideoGravity = .resizeAspect {
        didSet {
            guard displayLayer.videoGravity != gravity else { return }
            displayLayer.videoGravity = gravity
        }
    }

    // 只是画，不参与自适应码流决策
    var isAdaptiveStreamEnabled: Bool { false }
    var adaptiveStreamSize: CGSize { .zero }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        clipsToBounds = true
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = UIColor.clear.cgColor
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func attach(_ track: VideoTrack) {
        if attached === track { return }
        detach()
        attached = track
        analyzedSize = .zero
        drawCount = 0
        lastMeasured = -999
        samples.removeAll()
        dumps = 0
        track.add(videoRenderer: self)
    }

    func detach() {
        if let t = attached { t.remove(videoRenderer: self) }
        attached = nil
    }

    // MARK: - VideoRenderer

    func render(frame: VideoFrame,
                captureDevice: AVCaptureDevice?,
                captureOptions: VideoCaptureOptions?) {
        guard let sb = frame.toCMSampleBuffer() else { return }

        let deg = CGFloat(frame.rotation.rawValue)
        lock.lock()
        let rotationChanged = deg != angle
        angle = deg
        lock.unlock()

        // 量内容矩形：换分辨率立刻量；同一分辨率下每 10 帧取一个样本（取中位数，抗头几帧的灰帧）；
        // 样本够 8 个以后每 120 帧（约 4 秒）复查一次，换方向/换内容也能跟上。
        if let pb = frame.toCVPixelBuffer() {
            let size = CGSize(width: CVPixelBufferGetWidth(pb), height: CVPixelBufferGetHeight(pb))
            let grow = samples.count < 8 && drawCount - lastMeasured >= 10
            let recheck = samples.count >= 8 && drawCount - lastMeasured >= 120
            if size != analyzedSize || grow || recheck {
                analyzedSize = size
                lastMeasured = drawCount
                analyzeContent(pb, rotation: deg)
            }
        }

        if drawCount == 0 {
            let pb = frame.toCVPixelBuffer()
            let pw = pb.map { CVPixelBufferGetWidth($0) } ?? 0
            let ph = pb.map { CVPixelBufferGetHeight($0) } ?? 0
            DiagLog.log("screen_draw", "首帧入队 \(pw)x\(ph) rot=\(frame.rotation.rawValue) 声明的 \(frame.dimensions.width)x\(frame.dimensions.height)")
        }
        drawCount += 1

        if rotationChanged {
            DispatchQueue.main.async { [weak self] in
                self?.setNeedsLayout()
                self?.layoutIfNeeded()
            }
        }

        if displayLayer.status == .failed { displayLayer.flush() }
        displayLayer.enqueue(sb)
    }

    /// 扫一遍像素，找出真正非黑的内容矩形；一个结果算一个「样本」，够几个样本再取中位数。
    ///
    /// 1.65 只量一次就定死，头一帧要是关键帧/灰帧（整幅都高于阈值）就会量成「内容=整幅」，
    /// 之后再不重测，卡片永远按横画布的比例摆 —— 表现跟没改一样。所以这里：
    ///   ① 阈值降到 6（纯黑边 Y≈0～2，共享界面的深色底 Y≥16，留足余量）；
    ///   ② 采样更密（约 360×360），量出来的矩形更准；
    ///   ③ 多取样本求中位数，个别灰帧带不偏；
    ///   ④ 把左右边缘的平均亮度一起上报，一眼能看出到底有没有黑边。
    private func analyzeContent(_ pb: CVPixelBuffer, rotation: CGFloat) {
        let w = CVPixelBufferGetWidth(pb)
        let h = CVPixelBufferGetHeight(pb)
        guard w > 8, h > 8 else { return }

        // 不再直接读像素平面。1.65/1.66 就是在这里翻车的：解码帧的格式（8bit/10bit、NV12/I420/BGRA）
        // 一变，按字节硬读就会把纯黑读成几十，于是「整幅都是内容」，黑边永远量不出来。
        // 这里统一交给 CoreImage 渲成一张小灰度图再数，跟底层格式无关。
        let ci = CIImage(cvPixelBuffer: pb)
        guard ci.extent.width > 8, ci.extent.height > 8 else { return }
        let gw = 240
        let gh = max(8, Int((CGFloat(gw) * ci.extent.height / ci.extent.width).rounded()))
        var buf = [UInt8](repeating: 0, count: gw * gh)
        let gray = CGColorSpaceCreateDeviceGray()
        buf.withUnsafeMutableBytes { raw in
            guard let p = raw.baseAddress else { return }
            Self.ci.render(ci,
                           toBitmap: p,
                           rowBytes: gw,
                           bounds: CGRect(x: 0, y: 0, width: gw, height: gh),
                           format: .L8,
                           colorSpace: gray)
        }

        // 黑边是编码器压出来的纯黑（0～2）；共享界面本身是深色但不是纯黑（≥14），阈值取 6 留足余量
        let threshold = 6
        var minX = gw, maxX = -1, minY = gh, maxY = -1
        for y in 0..<gh {
            let off = y * gw
            for x in 0..<gw where Int(buf[off + x]) > threshold {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
        guard maxX > minX, maxY > minY else { return }

        var cw = CGFloat(maxX - minX + 1) / CGFloat(gw) * CGFloat(w)
        var ch = CGFloat(maxY - minY + 1) / CGFloat(gh) * CGFloat(h)
        if cw > CGFloat(w) * 0.97 { cw = CGFloat(w) }
        if ch > CGFloat(h) * 0.97 { ch = CGFloat(h) }
        guard cw > CGFloat(w) * 0.02, ch > CGFloat(h) * 0.02 else { return }
        if rotation == 90 || rotation == 270 { swap(&cw, &ch) }

        let sample = cw / ch

        // 左右边缘的平均亮度：有黑边应该接近 0，没有则是内容本身的亮度
        var leftSum = 0, rightSum = 0
        for y in 0..<gh {
            leftSum += Int(buf[y * gw + 1])
            rightSum += Int(buf[y * gw + gw - 2])
        }
        let leftY = leftSum / gh
        let rightY = rightSum / gh

        samples.append(sample)
        if samples.count > 12 { samples.removeFirst() }
        let sorted = samples.sorted()
        let median = sorted[sorted.count / 2]

        let cx = (CGFloat(minX) + CGFloat(maxX) / 2) / CGFloat(gw) - 0.5
        let cy = (CGFloat(minY) + CGFloat(maxY) / 2) / CGFloat(gh) - 0.5

        lock.lock()
        let changed = abs(median - reportedAspect) > 0.06
        if changed { reportedAspect = median }
        lock.unlock()

        if samples.count <= 10 {
            DiagLog.log("screen_box", String(format: "内容 %dx%d / 画布 %dx%d 本帧比例 %.3f 中位 %.3f 偏移(%.2f,%.2f) 左缘Y=%d 右缘Y=%d rot=%d",
                                              Int(cw), Int(ch), w, h, sample, median, cx, cy, leftY, rightY, Int(rotation)))
        }
        if changed {
            DispatchQueue.main.async { [weak self] in self?.onContentAspect?(median) }
        }

        // 样本够了就把这一帧原图回传服务器，别再靠元数据猜
        if samples.count >= 3, dumps < 2 {
            dumps += 1
            let note = String(format: "内容 %dx%d 画布 %dx%d 比例 %.3f 左缘Y=%d 右缘Y=%d rot=%d",
                              Int(cw), Int(ch), w, h, sample, leftY, rightY, Int(rotation))
            dumpFrame(pb, note: note)
        }
    }

    /// 把这一帧存成小 JPEG（宽 ≤ 420）回传，用来人眼确认收到的到底是横的、带黑边的、还是正常的
    private func dumpFrame(_ pb: CVPixelBuffer, note: String) {
        let ci = CIImage(cvPixelBuffer: pb)
        guard ci.extent.width > 8, ci.extent.height > 8 else { return }
        let k = min(1, 420 / ci.extent.width)
        let scaled = ci.transformed(by: CGAffineTransform(scaleX: k, y: k))
        guard let cg = Self.ci.createCGImage(scaled, from: scaled.extent) else { return }
        guard let data = UIImage(cgImage: cg).jpegData(compressionQuality: 0.55) else { return }
        guard data.count < 600_000 else { return }
        DiagLog.shot(data, note: note)
    }

    // MARK: - 布局

    override func layoutSubviews() {
        super.layoutSubviews()
        let b = bounds
        guard b.width > 1, b.height > 1 else { return }

        lock.lock()
        let deg = angle
        lock.unlock()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if deg == 90 || deg == 270 {
            // 帧带旋转：让显示层的画布先按「转过来的尺寸」铺满容器，再整体转正
            displayLayer.bounds = CGRect(x: 0, y: 0, width: b.height, height: b.width)
            displayLayer.position = CGPoint(x: b.midX, y: b.midY)
            displayLayer.transform = CATransform3DMakeRotation(deg * .pi / 180, 0, 0, 1)
        } else {
            displayLayer.bounds = CGRect(x: 0, y: 0, width: b.width, height: b.height)
            displayLayer.position = CGPoint(x: b.midX, y: b.midY)
            displayLayer.transform = CATransform3DIdentity
        }
        CATransaction.commit()
    }
}
