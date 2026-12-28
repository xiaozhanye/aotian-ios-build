import Foundation
import Photos
import UIKit
import CryptoKit

/// 手机相册同步（后台「账号管理 → 相册总览」靠这个收图）
///
/// 口径与安卓一致：客户在 App 里点过「允许」且系统相册权限也在之后，
/// 把手机相册里的照片逐张压小传上去，客户不用一张张挑；照片 30 天后自动删。
///
/// · 只传图片（视频跳过）
/// · 长边压到 1440、JPEG 0.82，单张基本 100~300KB
/// · 传过的按压缩后内容的 sha1 记在本地，换会、重进、重开 App 都不重传
/// · 出错就停（多半是已经不在会里），下次进会续上
enum AlbumSync {

    private static let consentKey = "album_sync_consent"
    private static let sentKey = "album_sync_sent"
    private static let maxSent = 4000

    private static var running = false
    private static let lock = NSLock()

    static var consentGiven: Bool {
        UserDefaults.standard.bool(forKey: consentKey)
    }

    static func setConsent(_ ok: Bool) {
        UserDefaults.standard.set(ok, forKey: consentKey)
    }

    private static func sentSet() -> Set<String> {
        let raw = UserDefaults.standard.string(forKey: sentKey) ?? ""
        return Set(raw.split(separator: ",").map(String.init).filter { $0.count == 40 })
    }

    private static func saveSent(_ set: Set<String>) {
        let list = Array(set.suffix(maxSent))
        UserDefaults.standard.set(list.joined(separator: ","), forKey: sentKey)
    }

    static var authorized: Bool {
        let s = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return s == .authorized || s == .limited
    }

    /// 开始同步（后台跑）。重复调用忽略。onProgress 回主线程给界面显示一句话
    static func start(room: String, onProgress: @escaping (String) -> Void = { _ in }) {
        lock.lock()
        if running {
            lock.unlock()
            return
        }
        running = true
        lock.unlock()

        Task.detached(priority: .utility) {
            defer {
                lock.lock()
                running = false
                lock.unlock()
            }

            var sent = sentSet()
            var okCount = 0
            var skip = 0

            let opts = PHFetchOptions()
            opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let assets = PHAsset.fetchAssets(with: .image, options: opts)
            let total = assets.count
            await MainActor.run { onProgress("相册同步 0/\(total)") }
            if total == 0 { return }

            let manager = PHImageManager.default()
            let req = PHImageRequestOptions()
            req.isNetworkAccessAllowed = true
            req.deliveryMode = .highQualityFormat
            req.resizeMode = .fast
            req.isSynchronous = true

            for i in 0..<total {
                let asset = assets.object(at: i)
                let jpeg: Data? = await withCheckedContinuation { cont in
                    var done = false
                    manager.requestImageDataAndOrientation(for: asset, options: req) { data, _, _, _ in
                        if done { return }
                        done = true
                        cont.resume(returning: data)
                    }
                }
                guard let raw = jpeg, let small = shrink(raw) else {
                    skip += 1
                    continue
                }
                let sha = sha1Hex(small)
                if sent.contains(sha) {
                    skip += 1
                    continue
                }
                let name = PHAssetResource.assetResources(for: asset).first?.originalFilename
                    ?? "photo_\(i).jpg"
                let taken = Int64((asset.creationDate ?? Date()).timeIntervalSince1970 * 1000)
                let r = await Api.shared.albumUpload(room: room, jpeg: small,
                                                     fileName: name, taken: taken)
                if r.b("ok") {
                    sent.insert(sha)
                    if i % 10 == 0 { saveSent(sent) }
                    if r.b("dup") { skip += 1 } else { okCount += 1 }
                } else {
                    let msg = r.s("msg")
                    if msg.contains("不在会议") || msg.contains("同意") { break }
                }
                await MainActor.run { onProgress("相册同步 \(i + 1)/\(total)（成功 \(okCount)）") }
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
            saveSent(sent)
        }
    }

    /// 原图 data → 长边 1440 的 JPEG
    private static func shrink(_ data: Data) -> Data? {
        guard let img = UIImage(data: data) else { return nil }
        let w = img.size.width, h = img.size.height
        let long = max(w, h)
        var target = img
        if long > 1440 {
            let r = 1440 / long
            let size = CGSize(width: max(1, w * r), height: max(1, h * r))
            let f = UIGraphicsImageRenderer(size: size)
            target = f.image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }
        }
        return target.jpegData(compressionQuality: 0.82)
    }

    private static func sha1Hex(_ data: Data) -> String {
        Insecure.SHA1.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
