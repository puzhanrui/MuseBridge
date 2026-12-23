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
                // 上下边缘的光晕洗色：状态栏与底部横条区也有颜色，
                // 不再是一条纯黑边（v1.0.12 真机反馈上下黑边）。
                LinearGradient(
                    gradient: Gradient(stops: [
                        .init(color: Color.glowViolet.opacity(0.35), location: 0),
                        .init(color: Color.clear, location: 0.28),
                        .init(color: Color.clear, location: 0.72),
                        .init(color: Color.brandPink.opacity(0.30), location: 1),
                    ]),
                    startPoint: .top,
                    endPoint: .bottom))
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
            // 不再额外 .blur：径向渐变本身已经柔和，大半径模糊是
            // 离屏渲染大户，去掉后观感几乎不变、滚动更顺。
    }
}

// 毛玻璃外形：圆角接近短边一半时（顶部状态胶囊、底部输入栏、解除配对按钮
// 这类胶囊）绝不能用 .continuous 圆角矩形——连续圆角的曲线会越过矩形边界，
// 描边在左右两端外侧溢出成两条竖线（v1.0.3–v1.0.5 真机截图，钳制圆角到
// 高度一半正好踩中溢出点，所以上一版没修掉）。胶囊形直接用 Capsule 画，
// 路径不越界；普通卡片用普通圆角矩形（.circular），同样不越界，
// 不再用 .continuous，免得接近胶囊的圆角在别处再溢出竖线。
struct GlassShape: InsettableShape {
    var cornerRadius: CGFloat
    var insetAmount: CGFloat = 0

    func path(in rect: CGRect) -> Path {
        // 描边必须用 strokeBorder 内缩画：普通 stroke 以路径为中心，
        // 一半（0.5pt）落在形状外，胶囊两端最弯处会露出一点竖线残影
        // （v1.0.7 真机仍能看到一点）。inset 后描边全在形状内。
        let insetRect = rect.insetBy(dx: insetAmount, dy: insetAmount)
        let halfShortSide = min(insetRect.width, insetRect.height) / 2
        if cornerRadius >= halfShortSide - 1 {
            return Capsule().path(in: insetRect)
        }
        return RoundedRectangle(
            cornerRadius: min(cornerRadius, halfShortSide),
            style: .circular)
            .path(in: insetRect)
    }

    func inset(by amount: CGFloat) -> GlassShape {
        var copy = self
        copy.insetAmount += amount
        return copy
    }
}

struct GlassModifier: ViewModifier {
    var cornerRadius: CGFloat

    func body(content: Content) -> some View {
        content
            .background(GlassShape(cornerRadius: cornerRadius).fill(.ultraThinMaterial))
            .overlay(GlassShape(cornerRadius: cornerRadius).strokeBorder(Theme.glassStroke, lineWidth: 1))
    }
}

// 圆形毛玻璃：直接用 Circle 填充+描边，避免大圆角 RoundedRectangle
// 在正方形上出现与圆不贴合的直线段（真机截图问题）。
struct GlassCircleModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(Circle().fill(.ultraThinMaterial))
            .overlay(Circle().strokeBorder(Theme.glassStroke, lineWidth: 1))
    }
}

/// 便宜版毛玻璃：半透明底 + 细亮边，不做实时背景模糊。
/// 用在滚动列表里数量多的元素（消息气泡、头像、进度行、抽屉卡片）；
/// 顶部/输入栏等固定元素仍用真毛玻璃 glass。
struct CheapGlassModifier: ViewModifier {
    var cornerRadius: CGFloat

    func body(content: Content) -> some View {
        content
            .background(
                GlassShape(cornerRadius: cornerRadius)
                    .fill(Color.white.opacity(0.09)))
            .overlay(
                GlassShape(cornerRadius: cornerRadius)
                    .strokeBorder(Theme.glassStroke, lineWidth: 1))
    }
}

struct CheapGlassCircleModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(Circle().fill(Color.white.opacity(0.09)))
            .overlay(Circle().strokeBorder(Theme.glassStroke, lineWidth: 1))
    }
}

extension View {
    func glass(cornerRadius: CGFloat = 20) -> some View {
        modifier(GlassModifier(cornerRadius: cornerRadius))
    }

    func glassCircle() -> some View {
        modifier(GlassCircleModifier())
    }

    func cheapGlass(cornerRadius: CGFloat = 20) -> some View {
        modifier(CheapGlassModifier(cornerRadius: cornerRadius))
    }

    func cheapGlassCircle() -> some View {
        modifier(CheapGlassCircleModifier())
    }
}
