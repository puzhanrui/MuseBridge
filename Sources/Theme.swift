import SwiftUI

// B 风格：深色底 + 粉橙/蓝紫光晕 + 半透明毛玻璃细亮边。
extension Color {
    static let brandPink = Color(red: 1.00, green: 0.35, blue: 0.55)
    static let brandOrange = Color(red: 1.00, green: 0.55, blue: 0.30)
    static let glowViolet = Color(red: 0.45, green: 0.30, blue: 1.00)
    static let glowBlue = Color(red: 0.25, green: 0.40, blue: 1.00)
    static let pageBase = Color(red: 0.03, green: 0.03, blue: 0.08)
}

enum Theme {
    static let brandGradient = LinearGradient(
        gradient: Gradient(colors: [Color.brandPink, Color.brandOrange]),
        startPoint: .topLeading,
        endPoint: .bottomTrailing)

    static let glassStroke = LinearGradient(
        gradient: Gradient(colors: [Color.white.opacity(0.45), Color.white.opacity(0.10)]),
        startPoint: .topLeading,
        endPoint: .bottomTrailing)
}

struct GlowBackground: View {
    var body: some View {
        // 光晕圆直径 380–460pt，比屏幕还宽。绝不能让它们参与布局：
        // 放在普通 ZStack 里会把整个界面撑宽，左右内容被裁切（v1.0.1/v1.0.2 真机问题）。
        // 用 overlay 挂在底色上，overlay 不影响底色的尺寸，底色只占满屏幕。
        Color.pageBase
            .overlay(
                ZStack {
                    glow(color: Color.brandOrange, size: 420)
                        .offset(x: 170, y: -330)
                    glow(color: Color.brandPink, size: 380)
                        .offset(x: -150, y: 300)
                    glow(color: Color.glowViolet, size: 460)
                        .offset(x: -180, y: -120)
                    glow(color: Color.glowBlue, size: 420)
                        .offset(x: 150, y: 360)
                })
            .clipped()
            .ignoresSafeArea()
            // 纯装饰背景不吃触摸，避免挡住上层滚动/点按。
            .allowsHitTesting(false)
    }

    private func glow(color: Color, size: CGFloat) -> some View {
        Circle()
            .fill(RadialGradient(
                gradient: Gradient(colors: [color.opacity(0.50), color.opacity(0.0)]),
                center: .center,
                startRadius: 0,
                endRadius: size / 2))
            .frame(width: size, height: size)
            .blur(radius: 40)
    }
}

struct GlassModifier: ViewModifier {
    var cornerRadius: CGFloat

    func body(content: Content) -> some View {
        // 圆角绝不能超过宽/高的一半：输入栏（高 60、圆角 32）和顶部状态胶囊
        // （高约 26、圆角 14）在 iOS 15 上描边会上下溢出成左右两条竖线
        // （v1.0.3 真机截图）。用 GeometryReader 按实际尺寸钳制圆角，
        // 这一类问题整类修掉，不靠逐处改数字。
        content
            .background(
                GeometryReader { geo in
                    RoundedRectangle(
                        cornerRadius: clampedRadius(for: geo.size),
                        style: .continuous)
                        .fill(.ultraThinMaterial)
                })
            .overlay(
                GeometryReader { geo in
                    RoundedRectangle(
                        cornerRadius: clampedRadius(for: geo.size),
                        style: .continuous)
                        .stroke(Theme.glassStroke, lineWidth: 1)
                })
    }

    private func clampedRadius(for size: CGSize) -> CGFloat {
        min(cornerRadius, min(size.width, size.height) / 2)
    }
}

// 圆形毛玻璃：直接用 Circle 填充+描边，避免大圆角 RoundedRectangle
// 在正方形上出现与圆不贴合的直线段（真机截图问题）。
struct GlassCircleModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(Circle().fill(.ultraThinMaterial))
            .overlay(Circle().stroke(Theme.glassStroke, lineWidth: 1))
    }
}

extension View {
    func glass(cornerRadius: CGFloat = 20) -> some View {
        modifier(GlassModifier(cornerRadius: cornerRadius))
    }

    func glassCircle() -> some View {
        modifier(GlassCircleModifier())
    }
}
