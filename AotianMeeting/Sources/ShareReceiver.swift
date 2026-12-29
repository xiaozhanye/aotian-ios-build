import Foundation
import CoreImage
import CoreVideo
import Network
import LiveKit

/// 接收屏幕共享扩展发来的画面（本机回环 TCP），解成 CVPixelBuffer 交给 BufferCapturer。
///
/// 与 LiveKit 自带的 BroadcastScreenCapturer 的区别只有一个：数据来源是
/// 127.0.0.1 TCP 而不是 App Group 里的 Unix socket，所以不需要任何签名权限。
///
/// 1.79 起扩展优先发 H.264（VideoToolbox 硬编），这里用 VT 硬解回 CVPixelBuffer，
/// 整链只做一次真编码；硬编不可用时扩展会回退 JPEG，这里两条都认。
final class ShareReceiver {

    /// 收到一帧画面（在接收队列上回调，不要在里做重活）
    var onFrame: ((CVPixelBuffer, VideoRotation) -> Void)?
    /// 扩展连上 / 断开
    var onConnectionChange: ((Bool) -> Void)?

    private let queue = DispatchQueue(label: "cn.gzyzwk.meeting.share.rx")
    private let decodeContext = CIContext(options: [.useSoftwareRenderer: true])
    private let h264 = ShareH264Decoder()
    private let counterLock = NSLock()
    private var frameCount = 0
    private var listener: NWListener?
    private var connection: NWConnection?
    private var buffer = Data()
    private var pendingHeader: ShareWire.FrameHeader?
    /// 当前 H.264 帧的方向（解码回调在别的线程，用它带方向）
    private var h264Rotation = 0

    // MARK: - 诊断计数（1.83）
    //
    // 1.82 真机留下的矛盾：扩展每 5 秒稳定发 ~89 帧（17.8fps），主 App 只解出 3.7fps，
    // 再过 15 秒变成 0 帧、而扩展的统计帧还在源源不断到达。
    // 这说明「TCP 没断、字节在来、解码器不出画面」。所以这里把三个数分开记：
    //   bytes     收到的字节数      → 通道是否真的在动
    //   headers   解析出多少帧头    → 分帧是否正常
    //   frames    真正解出多少帧    → 解码器是否活着
    private var rxBytes = 0
    private var rxFrames = 0
    private var lastByteAt: Date?
    private var lastOutputAt: Date?
    private var keyRequests = 0
    private var lastKeyReqAt: Date?
    private var watchdog: DispatchSourceTimer?

    /// 累计收到的帧数（跨队列安全读）
    var frames: Int {
        counterLock.lock()
        defer { counterLock.unlock() }
        return frameCount
    }

    /// 「字节还在来」——扩展还活着、TCP 还在送，问题出在主 App 这一侧
    var isFlowing: Bool {
        counterLock.lock()
        defer { counterLock.unlock() }
        guard let last = lastByteAt else { return false }
        return Date().timeIntervalSince(last) < 2.0
    }

    /// 一行诊断：字节 / 帧头 / 解出 / 解码错误 / 丢帧
    var statsText: String {
        counterLock.lock()
        let bytes = rxBytes
        let heads = rxFrames
        let out = frameCount
        let reqs = keyRequests
        counterLock.unlock()
        return "收到 \(bytes / 1024)KB｜帧头 \(heads)｜解出 \(out)｜解码出错 \(h264.errors)｜丢帧 \(h264.drops)｜关键帧请求 \(reqs)"
    }

    /// 解码器卡死（字节在来、却久久不出画面）时，重置解码器并让扩展立刻补一个 IDR
    private func recoverDecoder(reason: String) {
        counterLock.lock()
        let now = Date()
        let tooSoon = lastKeyReqAt.map { now.timeIntervalSince($0) < 2.5 } ?? false
        let capped = keyRequests >= 20
        if !tooSoon, !capped {
            lastKeyReqAt = now
            keyRequests += 1
        }
        let doRequest = !tooSoon && !capped
        let reqs = keyRequests
        counterLock.unlock()
        guard doRequest else { return }

        h264.invalidate()
        connection?.send(content: Data(ShareWire.keyRequestMagic.utf8), completion: .contentProcessed { _ in })
        DiagLog.log("share_keyreq", "\(reason)（第 \(reqs) 次）已重置解码器并请求关键帧")
        NSLog("[AotianShare] 解码器卡住：%@，已请求关键帧", reason)
    }

    /// 是否已经在收到帧
    var isConnected: Bool { connection != nil }

    init() {
        h264.onFrame = { [weak self] pixelBuffer in
            guard let self else { return }
            let rotation = self.h264Rotation
            self.emit(pixelBuffer, Self.rotation(rotation))
        }
    }

    // MARK: - 起停

    func start() throws {
        stop()

        guard let port = NWEndpoint.Port(rawValue: ShareWire.port) else { return }
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        // 只绑回环地址：不触发「本地网络」权限，也不暴露给局域网
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: port)

        let listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { state in
            if case let .failed(error) = state {
                NSLog("[AotianShare] 帧通道监听失败：%@", error.localizedDescription)
            }
        }
        listener.newConnectionHandler = { [weak self] conn in
            self?.accept(conn)
        }
        listener.start(queue: queue)
        self.listener = listener
        startWatchdog()
        NSLog("[AotianShare] 帧通道开始监听 127.0.0.1:%d", Int(ShareWire.port))
    }

    func stop() {
        watchdog?.cancel()
        watchdog = nil
        connection?.cancel()
        connection = nil
        listener?.cancel()
        listener = nil
        buffer.removeAll(keepingCapacity: false)
        pendingHeader = nil
        h264.invalidate()
    }

    private func startWatchdog() {
        watchdog?.cancel()
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.tickWatchdog() }
        t.resume()
        watchdog = t
    }

    /// 每秒看一眼：字节在来、却两秒以上没解出画面 —— 解码器卡死了。
    private func tickWatchdog() {
        guard connection != nil else { return }
        counterLock.lock()
        let heads = rxFrames
        let lastByte = lastByteAt
        let lastOut = lastOutputAt
        counterLock.unlock()
        guard heads > 0, let lastByte, Date().timeIntervalSince(lastByte) < 1.5 else { return }
        let idle = lastOut.map { Date().timeIntervalSince($0) } ?? 99
        guard idle > 2.0 else { return }
        recoverDecoder(reason: String(format: "字节在来但 %.1fs 没解出画面", idle))
    }

    // MARK: - 连接

    private func accept(_ conn: NWConnection) {
        connection?.cancel()
        connection = conn
        buffer.removeAll(keepingCapacity: false)
        pendingHeader = nil
        // 新一轮共享：清掉上一轮的 SPS/PPS，等关键帧重建解码器
        h264.invalidate()

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.onConnectionChange?(true)
                NSLog("[AotianShare] 扩展已连上帧通道")
            case .failed, .cancelled:
                self.onConnectionChange?(false)
            default:
                break
            }
        }
        conn.start(queue: queue)
        receiveNext()
    }

    private func receiveNext() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.counterLock.lock()
                self.rxBytes += data.count
                self.lastByteAt = Date()
                self.counterLock.unlock()
                self.buffer.append(data)
                self.drain()
            }
            if isComplete || error != nil {
                self.connection?.cancel()
                self.connection = nil
                return
            }
            self.receiveNext()
        }
    }

    // MARK: - 解帧

    private func drain() {
        while true {
            if pendingHeader == nil {
                guard let size = ShareWire.peekHeaderSize(buffer) else {
                    if buffer.count >= ShareWire.headerSizeV1 {
                        NSLog("[AotianShare] 帧头损坏，断开重来")
                        connection?.cancel()
                        connection = nil
                        buffer.removeAll(keepingCapacity: false)
                    }
                    return
                }
                guard buffer.count >= size else { return }
                let headerData = Data(buffer.prefix(size))
                buffer.removeFirst(size)
                guard let header = ShareWire.FrameHeader.decode(headerData) else {
                    NSLog("[AotianShare] 帧头损坏，断开重来")
                    connection?.cancel()
                    connection = nil
                    buffer.removeAll(keepingCapacity: false)
                    return
                }
                counterLock.lock()
                rxFrames += 1
                counterLock.unlock()
                pendingHeader = header
            }
            guard let header = pendingHeader, buffer.count >= header.payloadSize else { return }
            let payload = Data(buffer.prefix(header.payloadSize))
            buffer.removeFirst(header.payloadSize)
            pendingHeader = nil

            if header.codec == ShareWire.codecStats {
                // 扩展发来的统计帧（纯文本），不是画面：直接记进诊断日志
                if let text = String(data: payload, encoding: .utf8) {
                    DiagLog.log("ext_stats", text)
                }
                continue
            }
            if header.codec == ShareWire.codecH264 {
                h264Rotation = header.rotation
                h264.decode(payload, keyframe: header.keyframe, timestampNs: header.timestampNs)
            } else if let pixelBuffer = decodeJPEG(payload, header) {
                emit(pixelBuffer, Self.rotation(header.rotation))
            }
        }
    }

    private func emit(_ pixelBuffer: CVPixelBuffer, _ rotation: VideoRotation) {
        counterLock.lock()
        frameCount += 1
        lastOutputAt = Date()
        counterLock.unlock()
        onFrame?(pixelBuffer, rotation)
    }

    private func decodeJPEG(_ jpeg: Data, _ header: ShareWire.FrameHeader) -> CVPixelBuffer? {
        guard let image = CIImage(data: jpeg) else { return nil }
        var pixelBuffer: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
        ]
        let status = CVPixelBufferCreate(kCFAllocatorDefault,
                                         header.width,
                                         header.height,
                                         kCVPixelFormatType_32BGRA,
                                         attrs as CFDictionary,
                                         &pixelBuffer)
        guard status == kCVReturnSuccess, let pixelBuffer else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        decodeContext.render(image, to: pixelBuffer)
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        return pixelBuffer
    }

    private static func rotation(_ degrees: Int) -> VideoRotation {
        switch degrees {
        case 90: return ._90
        case 180: return ._180
        case 270: return ._270
        default: return ._0
        }
    }
}
