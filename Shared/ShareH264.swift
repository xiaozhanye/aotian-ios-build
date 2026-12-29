import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox

/// 屏幕共享扩展 ↔ 主 App 之间的 H.264 硬编 / 硬解（VideoToolbox）。
///
/// 为什么换掉 JPEG：
///   老链路一帧要过三遍 CPU —— 扩展里软编 JPEG、主 App 里软解 JPEG、
///   LiveKit 里再硬编一次。换成 VT 硬编后，扩展出的是标准 AVCC 帧（关键帧带
///   SPS/PPS），主 App 用 VT 硬解回 CVPixelBuffer 直接喂 BufferCapturer，
///   整条链只做一次真编码，同码率下文字明显更清楚，扩展 CPU 峰值也低得多。
///
/// 负载格式：AVCC（4 字节大端长度 + NAL），关键帧前依次带 SPS、PPS。
/// 两版共享这一份文件：扩展只用 Encoder，主 App 只用 Decoder。

// MARK: - 编码（扩展侧）

final class ShareH264Encoder {

    struct Frame {
        let payload: Data
        let isKeyframe: Bool
        let width: Int
        let height: Int
        let rotation: Int
        let timestampNs: Int64
    }

    enum EncodeError: Error {
        case sessionCreateFailed(OSStatus)
        case encodeFailed(OSStatus)
        case noParameterSets
    }

    /// 输出帧（在 VideoToolbox 自己的回调线程上调用，别再切队列）
    var onFrame: ((Frame) -> Void)?

    private var session: VTCompressionSession?
    private var width = 0
    private var height = 0
    private var frameIndex = 0

    private let bitrate: Int
    private let fps: Int

    /// - Parameters:
    ///   - bitrate: 平均码率。屏幕内容 2.5–4 Mbps 已经能看清小字，再高 LiveKit 还要二次压。
    ///   - fps: 参考帧率，用来算关键帧间隔（每 2 秒一个 IDR）
    init(bitrate: Int = 3_000_000, fps: Int = 24) {
        self.bitrate = bitrate
        self.fps = fps
    }

    deinit {
        invalidate()
    }

    func invalidate() {
        if let session {
            VTCompressionSessionInvalidate(session)
        }
        session = nil
        width = 0
        height = 0
        frameIndex = 0
    }

    /// 送一帧进去硬编；回调里拿 Frame 自己发出去
    ///
    /// - Parameter forceKey: 主 App 有救急请求（解码会话卡死）时传 true，立刻出一个 IDR
    func encode(_ pixelBuffer: CVPixelBuffer,
                presentationTime: CMTime,
                timestampNs: Int64,
                rotation: Int,
                forceKey: Bool = false) throws {
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        guard w > 1, h > 1 else { throw EncodeError.encodeFailed(kVTParameterErr) }

        if session == nil || w != width || h != height {
            invalidate()
            session = try makeSession(width: w, height: h)
            width = w
            height = h
        }
        guard let session else { throw EncodeError.sessionCreateFailed(kVTParameterErr) }

        // 每 2 秒强制一个 IDR：中途加入的接收端才不用等太久
        let keyInterval = max(1, fps * 2)
        let forceKeyByInterval = frameIndex % keyInterval == 0
        frameIndex += 1
        let frameProperties: CFDictionary? = (forceKey || forceKeyByInterval)
            ? [kVTEncodeFrameOptionKey_ForceKeyFrame as String: true] as CFDictionary
            : nil

        let outW = width
        let outH = height
        func handle(_ sampleBuffer: CMSampleBuffer?) {
            guard let sampleBuffer else { return }
            guard let frame = Self.buildFrame(sampleBuffer,
                                             width: outW,
                                             height: outH,
                                             rotation: rotation,
                                             timestampNs: timestampNs) else { return }
            onFrame?(frame)
        }

        var infoFlags = VTEncodeInfoFlags()
        let status = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: pixelBuffer,
            presentationTimeStamp: presentationTime,
            duration: CMTime(value: 1, timescale: CMTimeScale(max(1, fps))),
            frameProperties: frameProperties,
            infoFlagsOut: &infoFlags
        ) { status, _, sampleBuffer in
            guard status == noErr else { return }
            handle(sampleBuffer)
        }
        guard status == noErr else { throw EncodeError.encodeFailed(status) }
    }

    // MARK: - 私有

    private func makeSession(width w: Int, height h: Int) throws -> VTCompressionSession {
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(w),
            height: Int32(h),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: [
                "EnableHardwareAcceleratedVideoEncoder": true,
            ] as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
              outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &created
        )
        guard status == noErr, let created else { throw EncodeError.sessionCreateFailed(status) }

        // 实时直播：不许重排序（要低延迟），码率固定，关键帧 2 秒一个
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(created,
                             key: kVTCompressionPropertyKey_ProfileLevel,
                             value: kVTProfileLevel_H264_Main_AutoLevel)
        VTSessionSetProperty(created, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(created,
                             key: kVTCompressionPropertyKey_AverageBitRate,
                             value: NSNumber(value: bitrate))
        VTSessionSetProperty(created,
                             key: kVTCompressionPropertyKey_ExpectedFrameRate,
                             value: NSNumber(value: fps))
        VTSessionSetProperty(created,
                             key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
                             value: NSNumber(value: max(1, fps) * 2))
        VTSessionSetProperty(created,
                             key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,
                             value: NSNumber(value: 2))
        VTCompressionSessionPrepareToEncodeFrames(created)
        return created
    }

    private static func buildFrame(_ sampleBuffer: CMSampleBuffer,
                                  width: Int,
                                  height: Int,
                                  rotation: Int,
                                  timestampNs: Int64) -> Frame? {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer) else { return nil }
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }

        var totalLength = 0
        var pointer: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(block,
                                          atOffset: 0,
                                          lengthAtOffsetOut: nil,
                                          totalLengthOut: &totalLength,
                                          dataPointerOut: &pointer) == noErr,
              let pointer, totalLength > 0 else { return nil }

        // 1.85：关键帧判定改成真的扫 NAL 类型（5 = IDR）。
        // 之前只用 kCMSampleAttachmentKey_NotSync 附件判断，而 VideoToolbox 在
        // 部分机型/系统上不给这个附件，于是「没附件就当成关键帧」，每一帧都被
        // 标成关键帧，主 App 每帧都收到 SPS/PPS+IDR：码率瞬间爆掉、
        // WebRTC 编码器一帧都推不出去（真机日志「发96帧(关键帧96)」正是这个）。
        let isKeyframe = Self.containsIDR(pointer, length: totalLength)

        var payload = Data(capacity: totalLength + 128)
        if isKeyframe {
            guard let (sps, pps) = parameterSets(format) else { return nil }
            payload.appendBE(UInt32(sps.count))
            payload.append(sps)
            payload.appendBE(UInt32(pps.count))
            payload.append(pps)
        }
        payload.append(Data(bytes: pointer, count: totalLength))

        return Frame(payload: payload,
                     isKeyframe: isKeyframe,
                     width: width,
                     height: height,
                     rotation: rotation,
                     timestampNs: timestampNs)
    }

    /// 扫 AVCC 里 4 字节长度前缀的 NAL，遇到 type 5（IDR）就算关键帧
    private static func containsIDR(_ pointer: UnsafeMutablePointer<Int8>, length: Int) -> Bool {
        let raw = UnsafeRawPointer(pointer).assumingMemoryBound(to: UInt8.self)
        var offset = 0
        while offset + 4 <= length {
            let size = (Int(raw[offset]) << 24) | (Int(raw[offset + 1]) << 16)
                | (Int(raw[offset + 2]) << 8) | Int(raw[offset + 3])
            guard size > 0, offset + 4 + size <= length else { return false }
            let nalType = raw[offset + 4] & 0x1F
            if nalType == 5 { return true }
            offset += 4 + size
        }
        return false
    }

    private static func parameterSets(_ format: CMFormatDescription) -> (Data, Data)? {
        var count = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format,
                                                                parameterSetIndex: 0,
                                                                parameterSetPointerOut: nil,
                                                                parameterSetSizeOut: nil,
                                                                parameterSetCountOut: &count,
                                                                nalUnitHeaderLengthOut: nil) == noErr,
              count >= 2 else { return nil }

        var spsPointer: UnsafePointer<UInt8>?
        var spsSize = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format,
                                                                parameterSetIndex: 0,
                                                                parameterSetPointerOut: &spsPointer,
                                                                parameterSetSizeOut: &spsSize,
                                                                parameterSetCountOut: nil,
                                                                nalUnitHeaderLengthOut: nil) == noErr,
              let spsPointer, spsSize > 0 else { return nil }

        var ppsPointer: UnsafePointer<UInt8>?
        var ppsSize = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format,
                                                                parameterSetIndex: 1,
                                                                parameterSetPointerOut: &ppsPointer,
                                                                parameterSetSizeOut: &ppsSize,
                                                                parameterSetCountOut: nil,
                                                                nalUnitHeaderLengthOut: nil) == noErr,
              let ppsPointer, ppsSize > 0 else { return nil }

        return (Data(bytes: spsPointer, count: spsSize), Data(bytes: ppsPointer, count: ppsSize))
    }
}

// MARK: - 解码（主 App 侧）

/// 解码输出回调（C 函数指针，不能捕获上下文）
private func aotianH264DecodeOutput(decompressionOutputRefCon: UnsafeMutableRawPointer?,
                                    sourceFrameRefCon: UnsafeMutableRawPointer?,
                                    status: OSStatus,
                                    infoFlags: VTDecodeInfoFlags,
                                    imageBuffer: CVImageBuffer?,
                                    presentationTimeStamp: CMTime,
                                    duration: CMTime) {
    guard let refCon = decompressionOutputRefCon else { return }
    let decoder = Unmanaged<ShareH264Decoder>.fromOpaque(refCon).takeUnretainedValue()
    guard status == noErr, let imageBuffer else {
        decoder.noteOutput(dropped: true)
        return
    }
    if infoFlags.contains(.frameDropped) {
        decoder.noteOutput(dropped: true)
        return
    }
    decoder.noteOutput(dropped: false)
    decoder.onFrame?(imageBuffer)
}

final class ShareH264Decoder {

    /// 解出一帧（在 VideoToolbox 回调线程上）
    var onFrame: ((CVPixelBuffer) -> Void)?

    private var session: VTDecompressionSession?
    private var formatDesc: CMVideoFormatDescription?
    private var sps = Data()
    private var pps = Data()

    // 诊断计数（1.83）：分清「解码器压根没被调用」「调用了一直报错」「调用了但被丢帧」
    private let counterLock = NSLock()
    private var outputCount = 0
    private var errorCount = 0
    private var dropCount = 0

    var outputs: Int {
        counterLock.lock(); defer { counterLock.unlock() }
        return outputCount
    }

    var errors: Int {
        counterLock.lock(); defer { counterLock.unlock() }
        return errorCount
    }

    var drops: Int {
        counterLock.lock(); defer { counterLock.unlock() }
        return dropCount
    }

    func noteOutput(dropped: Bool) {
        counterLock.lock(); defer { counterLock.unlock() }
        if dropped { dropCount += 1 } else { outputCount += 1 }
    }

    func noteError() {
        counterLock.lock(); defer { counterLock.unlock() }
        errorCount += 1
    }

    func invalidate() {
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        formatDesc = nil
        sps.removeAll()
        pps.removeAll()
    }

    /// 喂一帧 AVCC 数据；关键帧里带的 SPS/PPS 会用来（重新）建解码器
    func decode(_ payload: Data, keyframe: Bool, timestampNs: Int64) {
        let nals = Self.split(payload)
        guard !nals.isEmpty else { return }

        if keyframe {
            var newSps: Data?
            var newPps: Data?
            for nal in nals {
                if nal.type == 7 { newSps = nal.body }
                if nal.type == 8 { newPps = nal.body }
            }
            if let s = newSps, let p = newPps, (s != sps || p != pps || session == nil) {
                sps = s
                pps = p
                rebuild()
            }
        }
        guard let formatDesc, let session else { return }

        // 转交帧数据：参数集已经进了解码器，这里剔掉，只留图像 NAL
        var avcc = Data()
        var total = 0
        for nal in nals where nal.type != 7 && nal.type != 8 {
            avcc.appendBE(UInt32(nal.body.count))
            avcc.append(nal.body)
            total += 4 + nal.body.count
        }
        guard total > 0 else { return }

        var blockBuffer: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault,
                                                memoryBlock: nil,
                                                blockLength: total,
                                                blockAllocator: kCFAllocatorDefault,
                                                customBlockSource: nil,
                                                offsetToData: 0,
                                                dataLength: total,
                                                flags: 0,
                                                blockBufferOut: &blockBuffer) == noErr,
              let blockBuffer else { return }

        avcc.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            _ = CMBlockBufferReplaceDataBytes(with: base,
                                              blockBuffer: blockBuffer,
                                              offsetIntoDestination: 0,
                                              dataLength: total)
        }

        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMTime(value: timestampNs, timescale: 1_000_000_000),
                                        decodeTimeStamp: .invalid)
        var sampleSize = total
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault,
                                        dataBuffer: blockBuffer,
                                        formatDescription: formatDesc,
                                        sampleCount: 1,
                                        sampleTimingEntryCount: 1,
                                        sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 1,
                                        sampleSizeArray: &sampleSize,
                                        sampleBufferOut: &sampleBuffer) == noErr,
              let sampleBuffer else { return }

        var decodeInfoFlags = VTDecodeInfoFlags()
        let status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            // 异步出帧：主 App 在后台被系统压 CPU 时，同步解码会把整条接收队列堵死，
            // 表现出来就是「收到几帧之后彻底不动」。
            flags: [._EnableAsynchronousDecompression],
            frameRefcon: nil,
            infoFlagsOut: &decodeInfoFlags
        )
        if status != noErr {
            noteError()
            NSLog("[AotianShare] H.264 解码失败：%d", status)
        }
    }

    // MARK: - 私有

    private func rebuild() {
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        formatDesc = nil
        guard sps.count > 1, pps.count > 1 else { return }

        var created: CMVideoFormatDescription?
        let makeStatus: OSStatus = sps.withUnsafeBytes { spsRaw in
            pps.withUnsafeBytes { ppsRaw in
                guard let spsBase = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                      let ppsBase = ppsRaw.bindMemory(to: UInt8.self).baseAddress else {
                    return OSStatus(kVTParameterErr)
                }
                var pointers: [UnsafePointer<UInt8>] = [spsBase, ppsBase]
                var sizes: [Int] = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: kCFAllocatorDefault,
                                                                           parameterSetCount: 2,
                                                                           parameterSetPointers: &pointers,
                                                                           parameterSetSizes: &sizes,
                                                                           nalUnitHeaderLength: 4,
                                                                           formatDescriptionOut: &created)
            }
        }
        guard makeStatus == noErr, let created else {
            NSLog("[AotianShare] 用 SPS/PPS 建格式描述失败：%d", makeStatus)
            return
        }

        // 直接解成 NV12（420v）：BufferCapturer 收 YUV 不用再转一遍 BGRA
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary,
        ]

        var callbackRecord = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: aotianH264DecodeOutput,
            decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        var sessionOut: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault,
                                                  formatDescription: created,
                                                  // 1.83：显式要求硬解。不指定时系统可能挑软解，
                                                  // 主 App 一进后台就只剩 3~4fps，然后彻底不出画面。
                                                  // 注意：kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder
                                                  // 常量是 iOS 17 才导出的，这里直接用它的字面值，
                                                  // 老系统上 VideoToolbox 会忽略不认识的键，行为跟不指定一致。
                                                  decoderSpecification: [
                                                      "EnableHardwareAcceleratedVideoDecoder": true,
                                                  ] as CFDictionary,
                                                  imageBufferAttributes: attributes as CFDictionary,
                                                  outputCallback: &callbackRecord,
                                                  decompressionSessionOut: &sessionOut)
        guard status == noErr, let sessionOut else {
            NSLog("[AotianShare] 建硬解会话失败：%d", status)
            return
        }
        // 直播场景：不许为了画面质量去攒帧（攒帧就是延迟和卡顿）
        VTSessionSetProperty(sessionOut, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        formatDesc = created
        session = sessionOut
    }

    private static func split(_ payload: Data) -> [(type: UInt8, body: Data)] {
        let bytes = [UInt8](payload)
        var result: [(UInt8, Data)] = []
        var index = 0
        while index + 4 <= bytes.count {
            let length = (Int(bytes[index]) << 24)
                | (Int(bytes[index + 1]) << 16)
                | (Int(bytes[index + 2]) << 8)
                | Int(bytes[index + 3])
            index += 4
            guard length > 0, index + length <= bytes.count else { break }
            let body = Data(bytes[index..<(index + length)])
            let type = body.first.map { $0 & 0x1F } ?? 0
            result.append((type, body))
            index += length
        }
        return result
    }
}
