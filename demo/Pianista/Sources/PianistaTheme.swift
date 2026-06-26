import SwiftUI

/// Pianista 糖果卡通设计系统。
///
/// 设计语言（刻意区别于"深色玻璃拟态 + 青蓝渐变"的 AI 默认款）：
///   - 奶油暖底色，而非深色背景
///   - 粗描边 + 硬偏移投影（贴纸 / 剪纸质感，不用柔光模糊阴影）
///   - 胖圆角、糖果色块
///   - Q 弹回弹动效
///
/// 全 App 统一从这里取色、取形状、取组件，保证风格一致也便于后续微调。
enum Candy {

    // MARK: - 配色（糖果色板）

    /// 奶油纸背景
    static let cream      = Color(red: 1.00, green: 0.97, blue: 0.91)
    static let creamDeep  = Color(red: 0.99, green: 0.93, blue: 0.83)
    /// 描边 / 文字用的暖棕"墨色"——比纯黑柔和，手作感更强
    static let ink        = Color(red: 0.27, green: 0.18, blue: 0.18)
    static let inkSoft    = Color(red: 0.27, green: 0.18, blue: 0.18).opacity(0.55)

    // 主题糖果色
    static let peach      = Color(red: 1.00, green: 0.60, blue: 0.52)   // 蜜桃
    static let mint       = Color(red: 0.40, green: 0.83, blue: 0.66)   // 薄荷
    static let grape      = Color(red: 0.64, green: 0.55, blue: 0.94)   // 葡萄
    static let lemon      = Color(red: 1.00, green: 0.82, blue: 0.35)   // 柠檬
    static let sky        = Color(red: 0.45, green: 0.74, blue: 0.98)   // 天蓝
    static let bubblegum  = Color(red: 1.00, green: 0.58, blue: 0.78)   // 泡泡糖粉
    static let leaf       = Color(red: 0.52, green: 0.80, blue: 0.42)   // 草绿

    /// 难度对应色
    static func difficulty(_ d: Difficulty) -> Color {
        switch d {
        case .easy:   return leaf
        case .medium: return lemon
        case .hard:   return bubblegum
        }
    }

    /// 判定对应色
    static func judgement(_ j: Judgement) -> Color {
        switch j {
        case .perfect: return mint
        case .good:    return lemon
        case .miss:    return peach
        }
    }

    // MARK: - 形状常量

    static let radius: CGFloat       = 22
    static let radiusSmall: CGFloat  = 14
    static let stroke: CGFloat       = 3
    /// 硬投影偏移（贴纸感关键：不模糊、有方向）
    static let shadowOffset: CGFloat = 5
}

// MARK: - 字体

extension Font {
    /// 圆体标题——糖果风的主力字体
    static func candy(_ size: CGFloat, _ weight: Font.Weight = .heavy) -> Font {
        .system(size: size, weight: weight, design: .rounded)
    }
}

// MARK: - 贴纸投影（硬边、有方向，不模糊）

private struct StickerShadow: ViewModifier {
    var color: Color = Candy.ink.opacity(0.9)
    var offset: CGFloat = Candy.shadowOffset
    func body(content: Content) -> some View {
        content.shadow(color: color, radius: 0, x: offset, y: offset)
    }
}

extension View {
    /// 给视图加一层"剪纸贴纸"硬投影。
    func stickerShadow(color: Color = Candy.ink.opacity(0.9),
                       offset: CGFloat = Candy.shadowOffset) -> some View {
        modifier(StickerShadow(color: color, offset: offset))
    }
}

// MARK: - 贴纸卡片背景

private struct CandyCardBackground: ViewModifier {
    var fill: Color
    var border: Color
    var radius: CGFloat
    var shadow: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        // 关键：硬投影只由"实色卡面"这层投出，绝不能套在含文字的整体上，
        // 否则每个字会被偏移复制一份 → 文字重影。
        return content
            .background(
                shape.fill(fill)
                    .modifier(ConditionalSticker(enabled: shadow))
            )
            .overlay(shape.stroke(Candy.ink, lineWidth: Candy.stroke))
    }
}

private struct ConditionalSticker: ViewModifier {
    var enabled: Bool
    func body(content: Content) -> some View {
        if enabled {
            content.stickerShadow(color: Candy.ink.opacity(0.85))
        } else {
            content
        }
    }
}

extension View {
    /// 糖果贴纸卡：实色填充 + 粗墨边 + 硬投影。
    func candyCard(fill: Color = Candy.cream,
                   border: Color = Candy.ink,
                   radius: CGFloat = Candy.radius,
                   shadow: Bool = true) -> some View {
        modifier(CandyCardBackground(fill: fill, border: border, radius: radius, shadow: shadow))
    }
}

// MARK: - Q 弹按钮样式

/// 按下时缩小 + 投影收回（像被"按进去"），松开 Q 弹回弹。
struct CandyButtonStyle: ButtonStyle {
    var fill: Color
    var textColor: Color = .white
    var radius: CGFloat = Candy.radiusSmall

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        return configuration.label
            .font(.candy(16))
            .foregroundStyle(textColor)
            .background(
                // 硬投影只由实色按钮面投出，不套在文字上 → 避免文字重影
                shape.fill(fill)
                    .shadow(color: Candy.ink.opacity(0.9),
                            radius: 0,
                            x: pressed ? 0 : Candy.shadowOffset,
                            y: pressed ? 0 : Candy.shadowOffset)
            )
            .overlay(shape.stroke(Candy.ink, lineWidth: Candy.stroke))
            .offset(x: pressed ? Candy.shadowOffset : 0,
                    y: pressed ? Candy.shadowOffset : 0)
            .scaleEffect(pressed ? 0.97 : 1)
            .animation(.spring(response: 0.28, dampingFraction: 0.55), value: pressed)
    }
}

extension ButtonStyle where Self == CandyButtonStyle {
    static func candy(_ fill: Color, text: Color = .white,
                      radius: CGFloat = Candy.radiusSmall) -> CandyButtonStyle {
        CandyButtonStyle(fill: fill, textColor: text, radius: radius)
    }
}

// MARK: - 糖果药丸徽章

/// 小标签：title 在上（墨色小字），value 在下（粗圆体），整体一颗糖果药丸。
struct CandyBadge: View {
    var title: String
    var value: String
    var tint: Color = Candy.cream
    var valueColor: Color = Candy.ink

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title)
                .font(.system(size: 9, weight: .heavy, design: .rounded))
                .foregroundStyle(Candy.ink.opacity(0.5))
            Text(value)
                .font(.candy(15))
                .foregroundStyle(valueColor)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .candyCard(fill: tint, radius: 12)
    }
}

// MARK: - 背景：奶油纸 + 漂浮糖果点

/// 全屏奶油背景，撒一些半透明圆点（糖豆）增加俏皮感、避免空旷。
struct CandyBackground: View {
    var body: some View {
        ZStack {
            LinearGradient(colors: [Candy.cream, Candy.creamDeep],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
            GeometryReader { geo in
                ZStack {
                    dot(Candy.peach,    0.10, 0.12, 120, geo)
                    dot(Candy.mint,     0.88, 0.18, 90,  geo)
                    dot(Candy.grape,    0.78, 0.82, 140, geo)
                    dot(Candy.lemon,    0.16, 0.78, 80,  geo)
                    dot(Candy.sky,      0.52, 0.06, 70,  geo)
                    dot(Candy.bubblegum,0.95, 0.55, 60,  geo)
                }
            }
            .ignoresSafeArea()
            .allowsHitTesting(false)
        }
    }

    private func dot(_ c: Color, _ fx: CGFloat, _ fy: CGFloat,
                     _ size: CGFloat, _ geo: GeometryProxy) -> some View {
        Circle()
            .fill(c.opacity(0.16))
            .frame(width: size, height: size)
            .position(x: geo.size.width * fx, y: geo.size.height * fy)
    }
}
