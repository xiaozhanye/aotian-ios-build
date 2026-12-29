import AVFoundation

/// 屏幕共享期间的后台保活。
///
/// iOS 只把后台执行权给「正在出声」的 App：会议里麦克风一旦静音、或者被别的
/// App（抖音、视频号、音乐）抢走音频会话，系统一分钟上下就把主 App 挂起。
/// 主 App 一挂起，帧通道（127.0.0.1:58923）没人 accept、LiveKit 心跳也停，
/// 观众端看到的就是画面定格，再等一会儿服务器判定掉线。
///
/// 这里在共享期间循环播放一段 **样本全为 0** 的静音音频：
/// - 音频流在真实渲染（volume 给 1，不是靠调音量做无声），系统才认账；
/// - 样本本身是零，所以用户完全听不到。
/// 播放器也可能被系统停掉，所以每 5 秒自检一次，停了就重播。
final class ShareKeepAlive {

    static let shared = ShareKeepAlive()

    private var player: AVAudioPlayer?
    private var watchdog: Timer?
    private var beat = 0

    var isRunning: Bool { player != nil }

    func start() {
        guard player == nil else { return }
        guard let data = Self.silentWav(), let p = try? AVAudioPlayer(data: data) else {
            NSLog("[AotianShare] 静音保活播放器创建失败")
            DiagLog.log("keepalive", "创建失败")
            return
        }
        p.numberOfLoops = -1
        p.volume = 1.0        // 样本本身是零，音量必须给满，系统才认为真在出声
        p.prepareToPlay()
        let ok = p.play()
        player = p
        NSLog("[AotianShare] 静音保活已启动：%@", ok ? "成功" : "失败")
        DiagLog.log("keepalive", ok ? "静音保活启动" : "静音保活启动失败")

        beat = 0
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.tick()
        }
        watchdog?.tolerance = 1
    }

    func stop() {
        guard player != nil || watchdog != nil else { return }
        watchdog?.invalidate()
        watchdog = nil
        player?.stop()
        player = nil
        NSLog("[AotianShare] 静音保活已停止")
    }

    /// 每 5 秒看一眼：被系统掐了没、音频会话还活着没，顺便每分钟报一次心跳
    private func tick() {
        guard let p = player else { return }
        beat += 1

        if !p.isPlaying {
            NSLog("[AotianShare] 静音保活播放器被系统停了，重播")
            p.prepareToPlay()
            p.play()
            DiagLog.log("keepalive_restart", "播放器被停后重播")
        }

        // 会话被别的 App 打断时系统不替我们恢复，这里续一下后台资格
        try? AVAudioSession.sharedInstance().setActive(true)

        if beat % 2 == 0 {
            // 每 10 秒报一次「播放位置」：这个数字在涨才说明静音音频真的在出声渲染，
            // 也就是主 App 真的拿到了后台执行权。停住/不涨 = 后台保活其实没生效。
            DiagLog.log("keepalive_tick", String(format: "保活 %d 秒｜playing=%@｜播放位置 %.2f",
                                                  beat * 5,
                                                  p.isPlaying ? "1" : "0",
                                                  p.currentTime))
        }
    }

    /// 1 秒 / 8kHz / 单声道 / 16bit 的静音 WAV（44 字节头 + 全零 PCM）
    private static func silentWav() -> Data? {
        let sampleRate = 8000
        let seconds = 1
        let dataSize = sampleRate * seconds * 2
        var d = Data()

        func le32(_ v: UInt32) {
            var x = v.littleEndian
            withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
        }
        func le16(_ v: UInt16) {
            var x = v.littleEndian
            withUnsafeBytes(of: &x) { d.append(contentsOf: $0) }
        }

        d.append(contentsOf: Array("RIFF".utf8))
        le32(UInt32(36 + dataSize))
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8))
        le32(16)                      // fmt 块长度
        le16(1)                       // PCM
        le16(1)                       // 单声道
        le32(UInt32(sampleRate))      // 采样率
        le32(UInt32(sampleRate * 2))  // 字节率
        le16(2)                       // 块对齐
        le16(16)                      // 位深
        d.append(contentsOf: Array("data".utf8))
        le32(UInt32(dataSize))
        d.append(Data(repeating: 0, count: dataSize))
        return d
    }
}
