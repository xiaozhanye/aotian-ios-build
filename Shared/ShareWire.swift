import Foundation

/// 主 App ↔ 屏幕共享扩展之间的「本机回环 TCP 帧通道」协议。
///
/// 为什么不用 App Groups：
/// App Groups 是**签名描述文件**授予的权限，很多企业签证书只给
/// keychain-access-groups、根本不给 application-groups，一旦没有，
/// 主 App 和扩展就没有任何共享容器，LiveKit 自带的 socket 方案直接失效。
/// 而 127.0.0.1 属于同一台设备内部通信，**不需要任何 entitlement**，
/// 所以这里用回环 TCP 把扩展采到的整屏画面传回主 App。
///
/// 帧格式有两版，靠魔数区分（字节流里对齐用）：
///
///   v1（JPEG，28 字节头，老包才用得到，这里保留解码做兼容）
///     "AOTN" | width(4) | height(4) | rotation(4) | timestampNs(8) | payloadSize(4)
///
///   v2（H.264 / JPEG 通用，36 字节头，1.79 起）
///     "AOT2" | codec(4) | flags(4) | width(4) | height(4) | rotation(4) | timestampNs(8) | payloadSize(4)
///     codec: 0 = JPEG，1 = H.264（AVCC，4 字节长度前缀的 NAL，关键帧前带 SPS/PPS）
///     flags: bit0 = 关键帧
enum ShareWire {

    /// 固定端口；扩展连不上会重试，主 App 每次开始共享时重新监听。
    static let port: UInt16 = 58923

    /// 停止共享的控制通知（Darwin 通知中心是全系统广播，不需要 App Group）。
    static let stopNotificationName = "cn.gzyzwk.meeting.share.stop"

    /// 老版头长度（JPEG）
    static let headerSizeV1 = 28
    /// 新版头长度（H.264 / JPEG 通用）
    static let headerSizeV2 = 36
    /// 兼容旧名字：默认按 v1 长度取
    static let headerSize = headerSizeV1

    /// 魔数 "AOTN"
    static let magicV1: UInt32 = 0x414F_544E
    /// 魔数 "AOT2"
    static let magicV2: UInt32 = 0x414F_5432

    /// codec 字段取值
    static let codecJPEG = 0
    static let codecH264 = 1
    /// 控制帧（1.82 起）：payload 是一行纯文本统计，不是画面。
    /// 扩展每 5 秒发一条，主 App 直接写进诊断日志，用来分清
    /// 「系统没喂帧」「编码/发送跟不上」「收到了但没进 WebRTC」这三种完全不同的卡顿。
    static let codecStats = 3
    /// 关键帧请求（1.83 起，主 App → 扩展，**反向**）：正文是 "AOTK"。
    /// 主 App 发现「字节一直在来、解码器却不出画面」（硬解会话被卡死），
    /// 就发这个短包让扩展立刻强制一个 IDR，主 App 同时重建解码会话，
    /// 把「永久冻住」变成「卡一下自己回来」。
    static let keyRequestMagic = "AOTK"

    /// 看字节流开头是哪个版本，返回该版本的头长度；够不够 4 字节都没法判断时返回 nil
    static func peekHeaderSize(_ data: Data) -> Int? {
        guard data.count >= 4 else { return nil }
        let bytes = [UInt8](data.prefix(4))
        let magic = (UInt32(bytes[0]) << 24) | (UInt32(bytes[1]) << 16) | (UInt32(bytes[2]) << 8) | UInt32(bytes[3])
        switch magic {
        case magicV2: return headerSizeV2
        case magicV1: return headerSizeV1
        default: return nil
        }
    }

    struct FrameHeader {
        var codec: Int = ShareWire.codecJPEG
        var keyframe: Bool = true
        var width: Int
        var height: Int
        /// 0 / 90 / 180 / 270
        var rotation: Int
        var timestampNs: Int64
        var payloadSize: Int

        func encode() -> Data {
            var data = Data(capacity: ShareWire.headerSizeV2)
            data.appendBE(ShareWire.magicV2)
            data.appendBE(UInt32(max(0, codec)))
            data.appendBE(UInt32(keyframe ? 1 : 0))
            data.appendBE(UInt32(max(0, width)))
            data.appendBE(UInt32(max(0, height)))
            data.appendBE(UInt32(max(0, rotation)))
            data.appendBE(UInt64(bitPattern: timestampNs))
            data.appendBE(UInt32(max(0, payloadSize)))
            return data
        }

        /// 自动识别 v1 / v2 头
        static func decode(_ data: Data) -> FrameHeader? {
            guard data.count >= ShareWire.headerSizeV1 else { return nil }
            let bytes = [UInt8](data)
            func read(_ offset: Int) -> UInt32 {
                (UInt32(bytes[offset]) << 24)
                    | (UInt32(bytes[offset + 1]) << 16)
                    | (UInt32(bytes[offset + 2]) << 8)
                    | UInt32(bytes[offset + 3])
            }
            let magic = read(0)
            if magic == ShareWire.magicV2 {
                guard data.count >= ShareWire.headerSizeV2 else { return nil }
                let codec = Int(read(4))
                let keyframe = (read(8) & 1) == 1
                let width = Int(read(12))
                let height = Int(read(16))
                let rotation = Int(read(20))
                var stamp: UInt64 = 0
                for i in 24..<32 { stamp = (stamp << 8) | UInt64(bytes[i]) }
                let payload = Int(read(32))
                guard width > 0, height > 0, payload > 0, payload <= 32 * 1024 * 1024 else { return nil }
                return FrameHeader(codec: codec,
                                   keyframe: keyframe,
                                   width: width,
                                   height: height,
                                   rotation: rotation,
                                   timestampNs: Int64(bitPattern: stamp),
                                   payloadSize: payload)
            }
            if magic == ShareWire.magicV1 {
                let width = Int(read(4))
                let height = Int(read(8))
                let rotation = Int(read(12))
                var stamp: UInt64 = 0
                for i in 16..<24 { stamp = (stamp << 8) | UInt64(bytes[i]) }
                let payload = Int(read(24))
                guard width > 0, height > 0, payload > 0, payload <= 32 * 1024 * 1024 else { return nil }
                // 老版一定带 JPEG：直接解成 JPEG 头
                return FrameHeader(codec: ShareWire.codecJPEG,
                                   keyframe: true,
                                   width: width,
                                   height: height,
                                   rotation: rotation,
                                   timestampNs: Int64(bitPattern: stamp),
                                   payloadSize: payload)
            }
            return nil
        }
    }
}

extension Data {
    mutating func appendBE(_ value: UInt32) {
        append(UInt8((value >> 24) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8(value & 0xFF))
    }

    mutating func appendBE(_ value: UInt64) {
        for shift in stride(from: 56, through: 0, by: -8) {
            append(UInt8((value >> UInt64(shift)) & 0xFF))
        }
    }
}
