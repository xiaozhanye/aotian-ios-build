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

    /// 累计收到的帧数（跨队列安全读）
    var frames: Int {
        counterLock.lock()
        defer { counterLock.unlock() }
        return frameCount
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
        NSLog("[AotianShare] 帧通道开始监听 127.0.0.1:%d", Int(ShareWire.port))
    }

    func stop() {
        connection?.cancel()
        connection = nil
        listener?.cancel()
        listener = nil
        buffer.removeAll(keepingCapacity: false)
        pendingHeader = nil
        h264.invalidate()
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
