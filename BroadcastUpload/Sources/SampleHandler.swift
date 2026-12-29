import Foundation
import ReplayKit
import CoreMedia
import CoreImage
import CoreVideo
import CoreGraphics
import ImageIO
import Network
import VideoToolbox

/// ReplayKit「广播上传扩展」（NSExtensionPointIdentifier = com.apple.broadcast-services-upload）。
///
/// 链路：系统把整屏画面按 CMSampleBuffer 喂进 processSampleBuffer
///      → 缩到长边 ≤1440，**优先走 VideoToolbox 硬编 H.264**
///      → 通过本机回环 TCP（127.0.0.1:58923）发给主 App
///      → 主 App 用 VT 硬解回 CVPixelBuffer，喂给 BufferCapturer 发布到 LiveKit。
///
/// 硬编不可用（个别机型 / 会话建不起来）时，自动回退到老的 JPEG 路径，
/// 但保留长边 1440 + 帧率上限，不会再像以前那样白烧 CPU。
///
/// 不再依赖 App Groups：企业签证书经常只给 keychain、不给 application-groups，
/// App Group 一旦缺失，扩展和主 App 之间就没有任何共享容器可用。
final class SampleHandler: RPBroadcastSampleHandler {

    /// 连接管理队列
    private let connectQueue = DispatchQueue(label: "cn.gzyzwk.meeting.share.ext.connect")
    /// 编码队列：只做编码，不阻塞系统喂帧的线程
    private let workQueue = DispatchQueue(label: "cn.gzyzwk.meeting.share.ext.work")
    /// 保护 isReady / isEncoding / isStopped / lastSentNs
    private let lock = NSLock()

    private var connection: NWConnection?
    private var isReady = false
    private var isStopped = false
    private var isEncoding = false
    private var retryCount = 0
    /// 上一帧发出的时间戳（纳秒），做帧率上限用
    private var lastSentNs: Int64 = 0

    /// 软件渲染：扩展被后台调度时 GPU 上下文不可靠，软渲染更稳（**只给 JPEG 回退用**）
    private let ciContext = CIContext(options: [.useSoftwareRenderer: true])
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    /// 缩放的硬件通道（VideoToolbox 像素搬运，比 CIImage 软渲染快一个量级）。
    /// VTPixelTransferSession 从 iOS 16 起才有，低版本系统自动退回软渲染。
    private var hardwareScalerBox: AnyObject?
    private let transferLock = NSLock()
    /// 长边上限：再大也只是徒增带宽和编码耗时
    private let maxEdge: CGFloat = 1440
    /// 帧率上限：系统喂 60fps 也只发这么多，省 CPU 也省带宽（与主 App 发布轨的 20fps 对齐）
    private let fpsCap: Int = 20

    /// H.264 硬编
    private let encoder = ShareH264Encoder(bitrate: 3_000_000, fps: 20)
    private var h264Failures = 0
    private var h264Disabled = false

    // MARK: - 统计（1.82）
    //
    // 卡顿时到底是「系统没喂帧」「编码/发送跟不上」还是「发过去了主 App 没进 WebRTC」，
    // 光看主 App 收到的帧数分不清。这里在扩展里数清楚，每 5 秒通过控制帧报给主 App。
    private var statsTimer: DispatchSourceTimer?
    private var statRecv = 0        // processSampleBuffer 收到多少帧
    private var statBusy = 0        // 上一帧还在处理，直接丢掉的帧数
    private var statSent = 0        // 真正写进 TCP 的帧数
    private var statEncFail = 0     // 硬编失败次数
    private var statKey = 0         // 其中关键帧（IDR）多少
    private var statWindowStart = Date()
    /// 主 App 要求「马上补一个 IDR」的标志（1.83）
    private var forceKeyOnce = false
    /// 上一次答应关键帧请求的时间（1.85：1 秒内只答应一次，避免每帧都变 IDR）
    private var lastForceKeyAt: Date?

    override init() {
        super.init()
        observeStopNotification()
        encoder.onFrame = { [weak self] frame in
            self?.sendH264(frame)
        }
        NSLog("[AotianShare] 扩展启动（H.264 硬编 + 回环 TCP，端口 %d）", Int(ShareWire.port))
    }

    // MARK: - 生命周期

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        /* 关键：扩展进程会被系统复用（上一次广播结束后进程不一定会退出）。
           上一次结束时 markStopped() 把 isStopped 置了 true，如果不在这里复位，
           这一次 broadcastStarted 里 connect() 会被 stopped 判断挡掉，
           主 App 一个帧都收不到——表现就是「第一次点共享别人看不到，停掉再点第二次才好」。 */
        lock.lock()
        isStopped = false
        isReady = false
        isEncoding = false
        retryCount = 0
        lastSentNs = 0
        forceKeyOnce = false
        let old = connection
        connection = nil
        lock.unlock()
        old?.cancel()

        // 每次开始都重新给硬编一次机会（上次可能是热保护/后台调度导致的临时失败）
        encoder.invalidate()
        h264Failures = 0
        h264Disabled = false

        NSLog("[AotianShare] 系统广播已开始，准备连接主 App")
        startStats()
        connect()
    }

    override func broadcastFinished() {
        NSLog("[AotianShare] 系统广播已结束")
        stopStats()
        encoder.invalidate()
        markStopped()
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video else { return }
        lock.lock()
        statRecv += 1
        lock.unlock()
        // 上一帧还在编码/发送就丢掉这帧，避免扩展里堆积内存被系统杀掉
        guard beginEncoding() else {
            lock.lock()
            statBusy += 1
            lock.unlock()
            return
        }
        workQueue.async { [weak self] in
            guard let self else { return }
            defer { self.endEncoding() }
            self.sendFrame(sampleBuffer)
        }
    }

    // MARK: - 连接

    private func connect() {
        connectQueue.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let stopped = self.isStopped
            self.lock.unlock()
            guard !stopped else { return }
            guard let port = NWEndpoint.Port(rawValue: ShareWire.port) else { return }

            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            let conn = NWConnection(host: "127.0.0.1", port: port, using: parameters)
            self.connection = conn

            conn.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.lock.lock()
                    self.isReady = true
                    self.retryCount = 0
                    self.lock.unlock()
                    NSLog("[AotianShare] 扩展已连上主 App 帧通道")
                case let .failed(error):
                    NSLog("[AotianShare] 连接主 App 失败：%@", error.localizedDescription)
                    self.scheduleRetry()
                case .cancelled:
                    self.lock.lock()
                    self.isReady = false
                    self.lock.unlock()
                case .waiting:
                    self.lock.lock()
                    self.isReady = false
                    self.lock.unlock()
                default:
                    break
                }
            }
            conn.start(queue: self.connectQueue)
            // 1.83：连上之后同时监听主 App 的反向控制包（目前只有「补一个关键帧」）
            self.receiveControl(on: conn)
        }
    }

    /// 主 App 发来 4 字节 "AOTK" 就表示「解码器卡住了，赶紧补一个 IDR」
    ///
    /// 1.85：只有真的收到这 4 个字节才算——1.83/1.84 是「收到任何字节都算」，
    /// 解码器那边一卡就会连着发请求，结果每一帧都被打成 IDR（真机日志里
    /// 「发96帧(关键帧96)」），码率瞬间爆掉，主 App 那边反而更解不出来。
    private func receiveControl(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty, data.range(of: Data("AOTK".utf8)) != nil {
                self.lock.lock()
                let now = Date()
                let tooSoon = self.lastForceKeyAt.map { now.timeIntervalSince($0) < 1.0 } ?? false
                if !tooSoon {
                    self.lastForceKeyAt = now
                    self.forceKeyOnce = true
                }
                self.lock.unlock()
                NSLog("[AotianShare] 收到主 App 的关键帧请求（%d 字节）", data.count)
            }
            if isComplete || error != nil { return }
            self.receiveControl(on: conn)
        }
    }

    /// 主 App 可能比扩展晚起来（或端口还没监听），退避重连
    private func scheduleRetry() {
        lock.lock()
        isReady = false
        let attempt = retryCount
        retryCount = attempt + 1
        let stopped = isStopped
        let conn = connection
        connection = nil
        lock.unlock()

        conn?.cancel()
        guard !stopped else { return }
        // 主 App 切到桌面、被系统挂起时，这里一定会连不上。
        // 以前是 30 秒（60 次）就 finishBroadcastWithError，用户看到的现象就是
        // 「切到桌面一会儿，屏幕共享自己停了」——停的不是系统，是我们自己主动收的广播。
        // 现在改成一直等（上限 2 小时），主 App 一回到前台画面就自动接上。
        guard attempt < 14400 else {
            NSLog("[AotianShare] 连续 2 小时连不上主 App，结束广播")
            finishWithError("长时间连不上会议 App 的画面通道，请回到会议里重新点共享。")
            return
        }
        if attempt % 60 == 0 {
            NSLog("[AotianShare] 还在等主 App 回来（第 %d 次重试）", attempt)
        }
        let delay: TimeInterval = attempt < 20 ? 0.5 : 1.0
        connectQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.connect()
        }
    }

    // MARK: - 发送帧

    private func sendFrame(_ sampleBuffer: CMSampleBuffer) {
        lock.lock()
        let ready = isReady
        let conn = connection
        lock.unlock()
        guard ready, conn != nil else { return }
        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let rotation = Self.rotation(of: sampleBuffer)
        // 尺寸直接问像素缓冲，不建 CIImage：以前每帧都建一次 CIImage 再软渲染缩放，
        // 一帧要上百毫秒，整条链路只有 6fps（1.80 真机日志 27 秒才 169 帧就是这个原因）。
        let srcW = CVPixelBufferGetWidth(imageBuffer)
        let srcH = CVPixelBufferGetHeight(imageBuffer)
        guard srcW > 1, srcH > 1 else { return }

        let scale = min(1.0, maxEdge / CGFloat(max(srcW, srcH)))
        // H.264 要求偶数宽高，一并按 2 对齐（JPEG 回退时也无害）
        let width = max(2, Int((CGFloat(srcW) * scale).rounded()) / 2 * 2)
        let height = max(2, Int((CGFloat(srcH) * scale).rounded()) / 2 * 2)
        guard width > 1, height > 1 else { return }

        let stamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let timestampNs = Int64(stamp.seconds * Double(NSEC_PER_SEC))
        guard passPacing(timestampNs) else { return }

        if !h264Disabled,
           let buffer = makeScaledBuffer(imageBuffer, width: width, height: height) {
            lock.lock()
            let wantKey = forceKeyOnce
            forceKeyOnce = false
            lock.unlock()
            do {
                try encoder.encode(buffer,
                                   presentationTime: stamp,
                                   timestampNs: timestampNs,
                                   rotation: rotation,
                                   forceKey: wantKey)
                return
            } catch {
                h264Failures += 1
                lock.lock()
                statEncFail += 1
                lock.unlock()
                NSLog("[AotianShare] H.264 编码失败（第 %d 次）：%@", h264Failures, "\(error)")
                if h264Failures >= 3 {
                    h264Disabled = true
                    encoder.invalidate()
                    NSLog("[AotianShare] 硬编连续失败，回退 JPEG 编码")
                }
            }
        }

        sendJPEG(imageBuffer, width: width, height: height, rotation: rotation, timestampNs: timestampNs)
    }

    /// 帧率上限：太密的帧直接丢掉（返回 false = 这帧不发）
    private func passPacing(_ timestampNs: Int64) -> Bool {
        let minGap = Int64(1_000_000_000 / max(1, fpsCap))
        lock.lock()
        let last = lastSentNs
        lock.unlock()
        if last > 0, timestampNs > last, timestampNs - last < minGap { return false }
        lock.lock()
        lastSentNs = timestampNs
        lock.unlock()
        return true
    }

    /// 硬编路径：收到 VT 回调就封成 v2 帧发出去
    private func sendH264(_ frame: ShareH264Encoder.Frame) {
        lock.lock()
        let ready = isReady
        let conn = connection
        lock.unlock()
        guard ready, let conn else { return }

        let header = ShareWire.FrameHeader(codec: ShareWire.codecH264,
                                           keyframe: frame.isKeyframe,
                                           width: frame.width,
                                           height: frame.height,
                                           rotation: frame.rotation,
                                           timestampNs: frame.timestampNs,
                                           payloadSize: frame.payload.count)
        var data = header.encode()
        data.append(frame.payload)
        lock.lock()
        statSent += 1
        if frame.isKeyframe { statKey += 1 }
        lock.unlock()
        conn.send(content: data, completion: .contentProcessed { error in
            if let error {
                NSLog("[AotianShare] 发帧失败：%@", error.localizedDescription)
            }
        })
    }

    /// 把源画面缩到目标尺寸（硬编输入；也是 JPEG 回退的缩放步骤）
    ///
    /// 走 VideoToolbox 的 VTPixelTransferSession：纯像素搬运 + 硬件缩放，
    /// 一帧几毫秒；失败才退回老的 CIImage 软渲染（慢，但至少能出画面）。
    private func makeScaledBuffer(_ source: CVPixelBuffer, width: Int, height: Int) -> CVPixelBuffer? {
        guard let buffer = makeTargetBuffer(width: width, height: height) else { return nil }

        if #available(iOS 16.0, *), let scaler = hardwareScaler(),
           scaler.scale(source, to: buffer) {
            return buffer
        }
        // 硬缩放不可用（iOS 15 或建会话失败）：退回 CIImage 软渲染
        return makeScaledBufferCI(source, width: width, height: height)
    }

    @available(iOS 16.0, *)
    private func hardwareScaler() -> HardwareScaler? {
        transferLock.lock()
        defer { transferLock.unlock() }
        if let box = hardwareScalerBox as? HardwareScaler { return box }
        let scaler = HardwareScaler()
        hardwareScalerBox = scaler
        return scaler
    }

    private func makeTargetBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault,
                                  width,
                                  height,
                                  kCVPixelFormatType_32BGRA,
                                  attrs as CFDictionary,
                                  &buffer) == kCVReturnSuccess,
              let buffer else { return nil }
        return buffer
    }

    /// 老的软件缩放（JPEG 回退 / VT 搬运失败时兜底）
    private func makeScaledBufferCI(_ source: CVPixelBuffer, width: Int, height: Int) -> CVPixelBuffer? {
        guard let buffer = makeTargetBuffer(width: width, height: height) else { return nil }

        let image = CIImage(cvPixelBuffer: source)
        guard image.extent.width > 1 else { return nil }
        let scale = CGFloat(width) / image.extent.width
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        ciContext.render(scaled,
                         to: buffer,
                         bounds: CGRect(x: 0, y: 0, width: width, height: height),
                         colorSpace: colorSpace)
        return buffer
    }

    /// JPEG 回退路径（跟 1.78 一样，只是多了一层帧率上限）
    private func sendJPEG(_ imageBuffer: CVPixelBuffer,
                          width: Int,
                          height: Int,
                          rotation: Int,
                          timestampNs: Int64) {
        let source = CIImage(cvPixelBuffer: imageBuffer)
        let extent = source.extent
        guard extent.width > 1, extent.height > 1 else { return }
        let scale = CGFloat(width) / extent.width
        let output = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))

        let quality = 0.72
        guard let jpeg = ciContext.jpegRepresentation(
            of: output,
            colorSpace: colorSpace,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: quality]
        ) else { return }

        lock.lock()
        let ready = isReady
        let conn = connection
        lock.unlock()
        guard ready, let conn else { return }

        let header = ShareWire.FrameHeader(codec: ShareWire.codecJPEG,
                                           keyframe: true,
                                           width: width,
                                           height: height,
                                           rotation: rotation,
                                           timestampNs: timestampNs,
                                           payloadSize: jpeg.count)
        var data = header.encode()
        data.append(jpeg)

        lock.lock()
        statSent += 1
        statKey += 1
        lock.unlock()
        conn.send(content: data, completion: .contentProcessed { error in
            if let error {
                NSLog("[AotianShare] 发帧失败：%@", error.localizedDescription)
            }
        })
    }

    // MARK: - 统计上报（1.82）

    private func startStats() {
        statsTimer?.cancel()
        lock.lock()
        statRecv = 0
        statBusy = 0
        statSent = 0
        statEncFail = 0
        statKey = 0
        forceKeyOnce = false
        statWindowStart = Date()
        lock.unlock()

        let t = DispatchSource.makeTimerSource(queue: workQueue)
        t.schedule(deadline: .now() + 5, repeating: 5)
        t.setEventHandler { [weak self] in self?.reportStats() }
        t.resume()
        statsTimer = t
    }

    private func stopStats() {
        statsTimer?.cancel()
        statsTimer = nil
    }

    /// 每 5 秒把「系统喂了多少帧 / 发出多少帧 / 忙丢多少」写成一条控制帧发给主 App
    private func reportStats() {
        lock.lock()
        let recv = statRecv
        let busy = statBusy
        let sent = statSent
        let fail = statEncFail
        let key = statKey
        let span = max(0.001, Date().timeIntervalSince(statWindowStart))
        statRecv = 0
        statBusy = 0
        statSent = 0
        statEncFail = 0
        statKey = 0
        statWindowStart = Date()
        let ready = isReady
        let jpeg = h264Disabled
        lock.unlock()

        let text = String(format: "%.1fs 喂%d帧 发%d帧(关键帧%d) 忙丢%d 编码失败%d %@%@",
                          span, recv, sent, key, busy, fail,
                          ready ? "已连上" : "未连上",
                          jpeg ? " JPEG回退" : "")
        NSLog("[AotianShare] 扩展统计：%@", text)

        lock.lock()
        let conn = connection
        lock.unlock()
        guard let conn, ready else { return }
        let payload = Data(text.utf8)
        let header = ShareWire.FrameHeader(codec: ShareWire.codecStats,
                                           keyframe: false,
                                           width: 1,
                                           height: 1,
                                           rotation: 0,
                                           timestampNs: 0,
                                           payloadSize: payload.count)
        var data = header.encode()
        data.append(payload)
        conn.send(content: data, completion: .contentProcessed { error in
            if let error {
                NSLog("[AotianShare] 发统计帧失败：%@", error.localizedDescription)
            }
        })
    }

    // MARK: - 编码锁（丢帧用）

    private func beginEncoding() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isEncoding { return false }
        isEncoding = true
        return true
    }

    private func endEncoding() {
        lock.lock()
        isEncoding = false
        lock.unlock()
    }

    // MARK: - 结束广播

    private func markStopped() {
        stopStats()
        lock.lock()
        isStopped = true
        isReady = false
        let conn = connection
        connection = nil
        lock.unlock()
        conn?.cancel()
        invalidateTransferSession()
    }

    private func invalidateTransferSession() {
        transferLock.lock()
        let box = hardwareScalerBox
        hardwareScalerBox = nil
        transferLock.unlock()
        if #available(iOS 16.0, *), let scaler = box as? HardwareScaler {
            scaler.invalidate()
        }
    }

    /// 主 App 主动停止共享时，通过 Darwin 通知让扩展自己收尾
    private func observeStopNotification() {
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                let handler = Unmanaged<SampleHandler>.fromOpaque(observer).takeUnretainedValue()
                handler.stopFromApp()
            },
            ShareWire.stopNotificationName as CFString,
            nil,
            .deliverImmediately
        )
    }

    private func stopFromApp() {
        NSLog("[AotianShare] 收到主 App 停止共享的通知")
        encoder.invalidate()
        markStopped()
        // finishBroadcastWithoutError 是私有方法，能调就调（不弹错误框）；不行再退回公开 API
        let selector = NSSelectorFromString("finishBroadcastWithoutError")
        if responds(to: selector) {
            perform(selector)
        } else {
            finishBroadcastWithError(NSError(domain: "cn.gzyzwk.meeting.share",
                                             code: 0,
                                             userInfo: [NSLocalizedDescriptionKey: "屏幕共享已停止"]))
        }
    }

    private func finishWithError(_ message: String) {
        encoder.invalidate()
        markStopped()
        finishBroadcastWithError(NSError(domain: "cn.gzyzwk.meeting.share",
                                         code: 9001,
                                         userInfo: [NSLocalizedDescriptionKey: message]))
    }

    // MARK: - 方向

    private static func rotation(of sampleBuffer: CMSampleBuffer) -> Int {
        guard let raw = CMGetAttachment(sampleBuffer,
                                        key: RPVideoSampleOrientationKey as CFString,
                                        attachmentModeOut: nil)?.uint32Value,
              let orientation = CGImagePropertyOrientation(rawValue: raw) else { return 0 }
        switch orientation {
        case .left: return 90
        case .down: return 180
        case .right: return 270
        default: return 0
        }
    }
}

/// VideoToolbox 像素搬运缩放（iOS 16+ 才有 VTPixelTransferSession）。
///
/// 比 CIImage 软渲染快一个数量级：整屏 2778×1284 缩到 1440 长边一帧只要几毫秒，
/// 而 1.80 用 `ciContext.render` 软渲染一帧上百毫秒，扩展整条链路只有 6fps。
@available(iOS 16.0, *)
final class HardwareScaler {

    private var session: VTPixelTransferSession?
    private let lock = NSLock()

    private func sessionLocked() -> VTPixelTransferSession? {
        if let session { return session }
        var created: VTPixelTransferSession?
        if VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault,
                                        pixelTransferSessionOut: &created) != noErr {
            created = nil
        }
        session = created
        return created
    }

    func scale(_ source: CVPixelBuffer, to target: CVPixelBuffer) -> Bool {
        lock.lock()
        let s = sessionLocked()
        lock.unlock()
        guard let s else { return false }
        return VTPixelTransferSessionTransferImage(s, from: source, to: target) == noErr
    }

    func invalidate() {
        lock.lock()
        let old = session
        session = nil
        lock.unlock()
        if let old { VTPixelTransferSessionInvalidate(old) }
    }
}
