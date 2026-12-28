import Foundation
import AVFoundation
import LiveKit

/// 「远端优先」发送闸门（软半双工），配合 AEC 一起用。
///
/// 背景：WebRTC 的 AEC3 按「保单讲、轻双讲」设计，参考信号只认本机扬声器播放的信号。
/// 同一房间两台设备同时外放时，A 的声音从 B 的喇叭出来又被 B 的麦克风收进去，
/// B 的 AEC 只能消掉自己喇叭那一路，残余回声照样回传给 A，A 就听到延迟重复的「山谷感」。
/// ZEGO / 腾讯会议听感好，是因为它们在远端说话时对上游做更强的压制。
///
/// 这里的策略：
///   - 远端有人说话 且 本机用户安静 ≥220ms → 上行增益压到 5%（不是 0，避免彻底断音）
///   - 本机用户一开口 → 立刻恢复 100%（开得快、关得慢，不吃掉开头几个字）
///   - 戴耳机（有线/蓝牙）→ 完全不门控，声学回路本来就不存在
final class EchoGate: NSObject, AudioCustomProcessingDelegate, @unchecked Sendable {

    static let shared = EchoGate()

    private let lock = NSLock()

    // 由外部写入
    private var remoteSpeaking = false
    private var headset = false

    // 内部状态
    private var gain: Float = 1
    private var quietMs: Float = 0
    private var speaking = false

    private let quietGain: Float = 0.05
    private let speakOn: Float = 0.02
    private let speakOff: Float = 0.008
    private let quietHoldMs: Float = 220

    private override init() { super.init() }

    // MARK: - 外部状态

    func setRemoteSpeaking(_ value: Bool) {
        lock.lock(); defer { lock.unlock() }
        remoteSpeaking = value
    }

    /// 每次进会、切音频路由时刷一次
    func refreshHeadset() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        let isHeadset = outputs.contains {
            [.headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .usbAudio].contains($0.portType)
        }
        lock.lock(); defer { lock.unlock() }
        headset = isHeadset
    }

    // MARK: - AudioCustomProcessingDelegate

    func audioProcessingInitialize(sampleRate sampleRateHz: Int, channels: Int) {
        lock.lock(); defer { lock.unlock() }
        gain = 1
        quietMs = 0
        speaking = false
    }

    func audioProcessingProcess(audioBuffer: LKAudioBuffer) {
        let frames = audioBuffer.frames
        let channels = audioBuffer.channels
        if frames <= 0 || channels <= 0 { return }

        // 先量本机说话能量（用的是这一帧的原始电平）
        var sum: Float = 0
        for ch in 0 ..< channels {
            let p = audioBuffer.rawBuffer(forChannel: ch)
            for i in 0 ..< frames {
                let v = p[i]
                sum += v * v
            }
        }
        let rms = (sum / Float(frames * channels)).squareRoot()

        let frameMs: Float = 10

        lock.lock()

        // 说话判定：进门槛高、出门槛低，避免句间停顿来回跳
        speaking = speaking ? (rms > speakOff) : (rms > speakOn)
        if speaking { quietMs = 0 } else { quietMs += frameMs }

        let target: Float
        if headset || !remoteSpeaking || speaking {
            target = 1
        } else if quietMs >= quietHoldMs {
            target = quietGain
        } else {
            target = 1
        }

        // 攻击快、释放慢
        let coef: Float = target > gain ? 0.55 : 0.12
        gain += (target - gain) * coef

        var g = gain
        if abs(g - 1) < 0.01 {
            gain = 1
            g = 1
        }
        lock.unlock()

        if g < 0.999 {
            for ch in 0 ..< channels {
                let p = audioBuffer.rawBuffer(forChannel: ch)
                for i in 0 ..< frames {
                    p[i] *= g
                }
            }
        }
    }

    func audioProcessingRelease() {}
}
