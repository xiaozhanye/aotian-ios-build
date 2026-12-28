import SwiftUI

// MARK: - 颜色（与安卓 res/values/colors.xml 一一对应）

extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255.0,
                  green: Double((hex >> 8) & 0xFF) / 255.0,
                  blue: Double(hex & 0xFF) / 255.0,
                  opacity: alpha)
    }
}

enum T {
    static let bg = Color(hex: 0xF5F7FB)
    static let dark = Color(hex: 0x0F141D)
    static let card = Color.white
    static let brand = Color(hex: 0x2D6CF6)
    static let brandDeep = Color(hex: 0x2C5FE8)
    static let text = Color(hex: 0x1F2937)
    static let ink = Color(hex: 0x111827)
    static let muted = Color(hex: 0x6B7280)
    static let faint = Color(hex: 0x9CA3AF)
    static let danger = Color(hex: 0xDC2626)
    static let ok = Color(hex: 0x16A34A)
    static let lite = Color(hex: 0xF1F3F7)
    static let line = Color(hex: 0xE9EDF4)

    /// 启动页深蓝渐变（安卓 bg_splash）
    static let splash = LinearGradient(
        gradient: Gradient(colors: [Color(hex: 0x2F63F0), Color(hex: 0x1B44D6), Color(hex: 0x0B2A9E)]),
        startPoint: .top,
        endPoint: .bottom
    )
}

// MARK: - 通用小部件

/// 玻璃卡片：白色 15% + 1pt 白边 + 22 圆角（安卓 bg_glass）
struct GlassSurface: ViewModifier {
    var radius: CGFloat = 22
    var fill: Double = 0.15
    var stroke: Double = 0.20

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .fill(Color.white.opacity(fill))
            )
            .overlay(
                RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .stroke(Color.white.opacity(stroke), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

extension View {
    func glass(radius: CGFloat = 22, fill: Double = 0.15, stroke: Double = 0.20) -> some View {
        modifier(GlassSurface(radius: radius, fill: fill, stroke: stroke))
    }

    /// 按下轻微缩放，贴近安卓的点击反馈
    func tapScale() -> some View { buttonStyle(ScaleButtonStyle()) }
}

struct ScaleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .opacity(configuration.isPressed ? 0.9 : 1)
    }
}

/// 深色弹窗容器（安卓 bg_dialog：#F22C5FE8 + 白边 + 28 圆角）
struct DialogCard<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .padding(24)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .fill(T.brandDeep.opacity(0.96))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .stroke(Color.white.opacity(0.24), lineWidth: 1)
            )
            .shadow(color: Color.black.opacity(0.28), radius: 30, x: 0, y: 16)
    }
}

/// 弹窗遮罩 + 居中内容
struct DialogOverlay<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture { }

            // 弹窗在屏幕正中间（上下留白一致，跟安卓端一样）；
            // 内容比屏幕高时自动退化成可滚动，不会顶到刘海或压到下面
            GeometryReader { geo in
                ScrollView(showsIndicators: false) {
                    content
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 24)
                        .frame(minHeight: geo.size.height, alignment: .center)
                }
            }
        }
    }
}

struct DialogTitleRow: View {
    let title: String
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.system(size: 21, weight: .bold))
                .foregroundColor(.white)

            Spacer(minLength: 8)

            Button(action: onClose) {
                Text("✕")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(T.brandDeep)
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(Color.white))
            }
            .tapScale()
        }
    }
}

/// 深色玻璃输入框（安卓 bg_input_glass）
struct DarkField: View {
    let placeholder: String
    @Binding var text: String
    var secure: Bool = false
    var keyboard: UIKeyboardType = .default
    var maxLength: Int = 0

    var body: some View {
        Group {
            if secure {
                SecureField("", text: $text)
                    .textContentType(.password)
            } else {
                TextField("", text: $text)
                    .keyboardType(keyboard)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
            }
        }
        .font(.system(size: 15))
        .foregroundColor(.white)
        .placeholder(when: text.isEmpty) {
            Text(placeholder)
                .font(.system(size: 15))
                .foregroundColor(Color(hex: 0x9BB6EC))
        }
        .padding(.horizontal, 16)
        .frame(height: 52)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.white.opacity(0.12))
        )
        .onChange(of: text) { value in
            if maxLength > 0 && value.count > maxLength {
                text = String(value.prefix(maxLength))
            }
        }
    }
}

extension View {
    func placeholder<Content: View>(when shouldShow: Bool,
                                    @ViewBuilder placeholder: () -> Content) -> some View {
        ZStack(alignment: .leading) {
            if shouldShow { placeholder() }
            self
        }
    }
}

/// 深色弹窗里的「开关行」
struct DarkToggleRow: View {
    let title: String
    let subtitle: String
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 14.5))
                    .foregroundColor(.white)
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundColor(Color(hex: 0x9BB6EC))
            }

            Spacer(minLength: 8)

            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(SwitchToggleStyle(tint: Color(hex: 0x5CC7FF)))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.white.opacity(0.12))
        )
    }
}

/// 白色胶囊大按钮（安卓 bg_pill_white）
struct WhitePillButton: View {
    let title: String
    var loading: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if loading {
                    ProgressView()
                        .progressViewStyle(CircularProgressViewStyle(tint: T.brandDeep))
                }
                Text(title)
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(T.brandDeep)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 52)
            .background(Capsule().fill(Color.white))
        }
        .disabled(loading)
        .tapScale()
    }
}

/// 浅灰按钮（安卓 bg_lite_btn）
struct LiteButton: View {
    let title: String
    var color: Color = T.brand
    var height: CGFloat = 48
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 14.5))
                .foregroundColor(color)
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(T.lite)
                )
        }
        .tapScale()
    }
}

/// 顶部轻提示
struct ToastBanner: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 13.5))
            .foregroundColor(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(
                Capsule().fill(Color.black.opacity(0.78))
            )
            .padding(.top, 8)
            .transition(.opacity.combined(with: .move(edge: .top)))
    }
}

/// 品牌图标（安卓 ic_logo 的替代：蓝底白「傲」）
struct BrandMark: View {
    var size: CGFloat = 92

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .fill(LinearGradient(gradient: Gradient(colors: [Color(hex: 0x3D7BFF), Color(hex: 0x1F5AE0)]),
                                     startPoint: .topLeading,
                                     endPoint: .bottomTrailing))
            Text("傲")
                .font(.system(size: size * 0.46, weight: .heavy))
                .foregroundColor(.white)
        }
        .frame(width: size, height: size)
        .shadow(color: Color(hex: 0x2D6CF6).opacity(0.35), radius: 16, x: 0, y: 10)
    }
}
