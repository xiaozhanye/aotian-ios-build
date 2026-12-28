import SwiftUI
import UIKit
import Photos

// MARK: - 图片加载器

/// 聊天图片加载：自己握 URLSession，能拿到状态码、能重试、能缓存。
/// SwiftUI 的 `AsyncImage` 在失败或拿不到尺寸时会渲染成一片空白，用户在会里
/// 只能看到「某某：」后面什么都没有，所以这里不用它。
@MainActor
final class ChatImageCache {

    static let shared = ChatImageCache()

    private var mem: [String: UIImage] = [:]
    private var inflight: [String: Task<UIImage?, Never>] = [:]

    func cached(_ url: URL) -> UIImage? {
        mem[url.absoluteString]
    }

    func load(_ url: URL) async -> UIImage? {
        let key = url.absoluteString
        if let img = mem[key] { return img }
        if let running = inflight[key] { return await running.value }

        let task = Task<UIImage?, Never> {
            var req = URLRequest(url: url)
            req.timeoutInterval = 25
            req.cachePolicy = .returnCacheDataElseLoad
            req.setValue("image/*", forHTTPHeaderField: "Accept")
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                NSLog("[AotianImg] %@ → %d, %d bytes", key, code, data.count)
                guard (200..<300).contains(code), !data.isEmpty else { return nil }
                return UIImage(data: data)
            } catch {
                NSLog("[AotianImg] %@ 失败：%@", key, error.localizedDescription)
                return nil
            }
        }
        inflight[key] = task
        let img = await task.value
        inflight[key] = nil
        if let img { mem[key] = img }
        return img
    }

    func prefetch(_ urls: [URL]) {
        for u in urls where mem[u.absoluteString] == nil {
            Task { _ = await load(u) }
        }
    }
}

// MARK: - 存到相册

enum AlbumSaver {

    static func save(_ image: UIImage, done: @escaping (Bool, String) -> Void) {
        let status = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        switch status {
        case .authorized, .limited:
            write(image, done: done)
        case .notDetermined:
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { st in
                guard st == .authorized || st == .limited else {
                    DispatchQueue.main.async { done(false, "没给相册权限，存不了；去「设置 → 宝付会议 → 照片」打开") }
                    return
                }
                write(image, done: done)
            }
        default:
            done(false, "没给相册权限，存不了；去「设置 → 宝付会议 → 照片」打开")
        }
    }

    private static func write(_ image: UIImage, done: @escaping (Bool, String) -> Void) {
        PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAsset(from: image)
        } completionHandler: { ok, err in
            DispatchQueue.main.async {
                if ok { done(true, "已保存到相册") }
                else { done(false, "保存失败：" + (err?.localizedDescription ?? "未知错误")) }
            }
        }
    }
}

// MARK: - 聊天里的缩略图

/// 聊天列表里的图片：加载出来就按比例显示，点一下在 App 内全屏看，
/// 长按直接存相册（和微信一致，不跳浏览器、不跳系统相册）。
struct ChatImageThumb: View {

    let url: URL
    let onOpen: () -> Void
    let onSave: (UIImage) -> Void

    @State private var image: UIImage?
    @State private var failed = false
    @State private var attempt = 0

    private var longSide: CGFloat { 200 }

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: longSide, maxHeight: 150)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .onTapGesture { onOpen() }
                    .contextMenu {
                        Button {
                            onOpen()
                        } label: {
                            Label("查看大图", systemImage: "arrow.up.left.and.arrow.down.right")
                        }
                        Button {
                            onSave(image)
                        } label: {
                            Label("保存到相册", systemImage: "square.and.arrow.down")
                        }
                    }
            } else if failed {
                Button {
                    failed = false
                    attempt += 1
                } label: {
                    VStack(spacing: 6) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 16, weight: .semibold))
                        Text("图片没加载出来 · 点此重试")
                            .font(.system(size: 11.5))
                    }
                    .foregroundColor(Color(hex: 0x2C6BF6))
                    .frame(width: longSide, height: 90)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color(hex: 0xEEF2F8))
                    )
                }
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color(hex: 0xEEF2F8))
                    ProgressView()
                }
                .frame(width: longSide, height: 90)
            }
        }
        .task(id: attempt) {
            image = await ChatImageCache.shared.load(url)
            failed = (image == nil)
        }
    }
}

// MARK: - App 内全屏看图

/// 会中内置看图：黑底、等比整幅、可捏合缩放、双击放大、下拉关闭，
/// 右上角「关闭」、右下「保存」。全程不离开 App。
struct ChatImageViewer: View {

    let url: URL
    var startImage: UIImage?
    let onClose: () -> Void
    let onToast: (String) -> Void

    @State private var image: UIImage?
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var dragY: CGFloat = 0
    @State private var saved = false

    var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                    .opacity(max(0.35, 1 - Double(abs(dragY) / 400)))
                    .ignoresSafeArea()
                    .onTapGesture { onClose() }

                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .scaleEffect(scale)
                        .offset(y: dragY)
                        .gesture(
                            MagnificationGesture()
                                .onChanged { v in
                                    scale = min(4, max(1, lastScale * v))
                                }
                                .onEnded { _ in
                                    lastScale = scale
                                    if scale <= 1.01 { scale = 1; lastScale = 1 }
                                }
                        )
                        .simultaneousGesture(
                            DragGesture()
                                .onChanged { v in
                                    if scale <= 1.01 { dragY = v.translation.height }
                                }
                                .onEnded { v in
                                    if scale <= 1.01 {
                                        if abs(v.translation.height) > 120 { onClose() }
                                        else { dragY = 0 }
                                    }
                                }
                        )
                        .onTapGesture(count: 2) {
                            withAnimation(.easeOut(duration: 0.18)) {
                                if scale > 1 { scale = 1; lastScale = 1 } else { scale = 2.4; lastScale = 2.4 }
                            }
                        }
                } else {
                    ProgressView().tint(.white)
                }

                VStack {
                    HStack {
                        Spacer()
                        Button {
                            onClose()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundColor(.white)
                                .frame(width: 34, height: 34)
                                .background(Circle().fill(Color.white.opacity(0.18)))
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 10)

                    Spacer()

                    HStack(spacing: 10) {
                        Spacer()
                        if let image {
                            Button {
                                AlbumSaver.save(image) { ok, msg in
                                    if ok { saved = true }
                                    onToast(msg)
                                }
                            } label: {
                                Label(saved ? "已保存" : "保存到相册", systemImage: saved ? "checkmark.circle.fill" : "square.and.arrow.down")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 14)
                                    .frame(height: 36)
                                    .background(Capsule().fill(Color.white.opacity(0.18)))
                            }
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 26)
                }
            }
        }
        .task {
            if let startImage {
                image = startImage
                return
            }
            image = await ChatImageCache.shared.load(url)
        }
    }
}
