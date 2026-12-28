import SwiftUI
import UIKit

/// 创建成功页（对齐安卓 CreatedActivity）
@MainActor
struct CreatedView: View {
    let info: CreatedRoom

    @EnvironmentObject private var store: AppStore

    var body: some View {
        VStack(spacing: 0) {
            // 顶栏
            HStack(spacing: 4) {
                Button {
                    store.goHome()
                } label: {
                    Text("←")
                        .font(.system(size: 20))
                        .foregroundColor(T.text)
                        .frame(width: 40, height: 40)
                }

                Text(info.title.isEmpty ? "会议室" : info.title)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(T.text)
                    .lineLimit(1)

                Spacer()
            }
            .padding(.horizontal, 16)
            .frame(height: 56)

            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    ZStack {
                        Circle()
                            .fill(LinearGradient(gradient: Gradient(colors: [Color(hex: 0x3D7BFF), Color(hex: 0x1F5AE0)]),
                                                 startPoint: .topLeading,
                                                 endPoint: .bottomTrailing))
                        Image(systemName: "video.fill")
                            .font(.system(size: 30, weight: .semibold))
                            .foregroundColor(.white)
                    }
                    .frame(width: 76, height: 76)
                    .padding(.top, 18)

                    Text(info.title.isEmpty ? "会议室" : info.title)
                        .font(.system(size: 24, weight: .bold))
                        .foregroundColor(T.ink)
                        .multilineTextAlignment(.center)
                        .padding(.top, 16)

                    Text("房主　" + (info.owner.isEmpty ? info.name : info.owner))
                        .font(.system(size: 13.5))
                        .foregroundColor(T.muted)
                        .padding(.top, 10)

                    Text(info.expire.isEmpty ? " " : "到期　" + info.expire)
                        .font(.system(size: 12.5))
                        .foregroundColor(T.faint)
                        .padding(.top, 4)

                    VStack(spacing: 8) {
                        Text("会议号")
                            .font(.system(size: 12.5))
                            .foregroundColor(Color(hex: 0x7C93C9))

                        Text(info.room)
                            .font(.system(size: 36, weight: .bold))
                            .kerning(3)
                            .foregroundColor(T.brand)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 22)
                    .background(
                        RoundedRectangle(cornerRadius: 20, style: .continuous)
                            .fill(Color(hex: 0xEAF1FF))
                    )
                    .padding(.top, 26)

                    HStack(spacing: 12) {
                        LiteButton(title: "复制会议号") {
                            UIPasteboard.general.string = info.room
                            store.showToast("会议号已复制")
                        }

                        LiteButton(title: "分享邀请") {
                            shareInvite()
                        }
                    }
                    .padding(.top, 16)

                    Text("邀请好友打开 App 输入会议号，或直接在网页端加入")
                        .font(.system(size: 12))
                        .foregroundColor(T.faint)
                        .multilineTextAlignment(.center)
                        .padding(.top, 16)
                }
                .padding(.horizontal, 22)
                .padding(.bottom, 24)
            }

            Button {
                store.goMeeting(MeetingConfig(roomNo: info.room,
                                              name: info.name.isEmpty ? "房主" : info.name,
                                              wantMic: info.wantMic,
                                              title: info.title.isEmpty ? "会议室" : info.title))
            } label: {
                Text("→  进入会议室")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(T.brand)
                    .frame(maxWidth: .infinity)
                    .frame(height: 52)
                    .background(
                        RoundedRectangle(cornerRadius: 26, style: .continuous)
                            .fill(Color(hex: 0xE7EEFF))
                    )
            }
            .tapScale()
            .padding(22)
        }
        .background(T.bg.ignoresSafeArea())
    }

    private func shareInvite() {
        let title = info.title.isEmpty ? "会议室" : info.title
        let text = "\(title)\n会议号：\(info.room)\n打开 App 或网页输入会议号即可加入"
        let activity = UIActivityViewController(activityItems: [text], applicationActivities: nil)
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
           let root = scene.windows.first(where: { $0.isKeyWindow })?.rootViewController {
            activity.popoverPresentationController?.sourceView = root.view
            root.present(activity, animated: true)
        }
    }
}
