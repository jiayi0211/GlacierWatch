import SwiftUI

/// GlacierWatch × Dinggao Horological Optical Theme
/// 克制单色精密仪器体系：
/// - 浅色：瓷白大理石 (#F4F5F8) + 精密陶瓷面 (#FFFFFF) + 顶部发丝高光倒角
/// - 深色：黑曜石深空 (#050608) + 熏黑钛金舱 (#0D1016) + 光学蓝宝石单色激光点缀 (#0A84FF / #38BDF8)
enum GlacierTheme {
    // Primary optical sapphire laser palette (replaces noisy multi-color SaaS gradients)
    static let opticalBlue = Color(red: 0.04, green: 0.518, blue: 1.00)     // #0A84FF
    static let opticalCyan = Color(red: 0.220, green: 0.741, blue: 0.973)   // #38BDF8
    static let deepSapphire = Color(red: 0.114, green: 0.306, blue: 0.847)  // #1D4ED8

    // Semantic telemetry accents (restrained, surgical)
    static let accentBlue = opticalBlue
    static let deepBlue = deepSapphire
    static let appleIndigo = Color(red: 0.310, green: 0.329, blue: 0.784)
    static let mint = Color(red: 0.082, green: 0.722, blue: 0.651)
    static let coral = Color(red: 0.945, green: 0.388, blue: 0.451)
    static let stageDeep = Color(red: 0.192, green: 0.180, blue: 0.596)
    static let stageCore = opticalBlue
    static let stageREM = opticalCyan
    static let stageAwake = Color(red: 0.961, green: 0.412, blue: 0.349)
    static let heartRed = Color(red: 0.929, green: 0.231, blue: 0.353)
    static let okGreen = Color(red: 0.063, green: 0.725, blue: 0.506)

    static func pageBackground(_ scheme: ColorScheme) -> some View {
        ZStack {
            if scheme == .dark {
                // Pure Obsidian Studio Void (#050608)
                Color(red: 0.020, green: 0.024, blue: 0.031)
                RadialGradient(
                    colors: [opticalBlue.opacity(0.08), Color.clear],
                    center: .top,
                    startRadius: 10,
                    endRadius: 380
                )
            } else {
                // Porcelain Alabaster Studio (#F4F5F8) — zero muddy blue cast
                LinearGradient(
                    colors: [
                        Color(red: 0.965, green: 0.969, blue: 0.978),
                        Color(red: 0.941, green: 0.947, blue: 0.961)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
                RadialGradient(
                    colors: [Color.white.opacity(0.90), Color.clear],
                    center: .top,
                    startRadius: 10,
                    endRadius: 340
                )
            }
        }
        .ignoresSafeArea()
    }

    static func cardFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.051, green: 0.063, blue: 0.086)   // #0D1016 Smoked Obsidian
            : Color.white
    }

    static func recessedFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color.white.opacity(0.04)
            : Color(red: 0.957, green: 0.963, blue: 0.975)
    }

    static func cardBorder(_ scheme: ColorScheme) -> Color {
        hairlineBorder(scheme)
    }

    static func hairlineBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.065)
    }

    static func specularRim(_ scheme: ColorScheme) -> LinearGradient {
        LinearGradient(
            colors: scheme == .dark
                ? [Color.white.opacity(0.18), Color.white.opacity(0.04), Color.white.opacity(0.07)]
                : [Color.white, Color.black.opacity(0.055), Color.black.opacity(0.085)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static func skyGlassGradient(_ scheme: ColorScheme) -> LinearGradient {
        // Replaced pastel baby-blue gradient with Brushed Titanium / Smoked Obsidian optical deck
        LinearGradient(
            colors: scheme == .dark
                ? [
                    Color(red: 0.078, green: 0.094, blue: 0.133),
                    Color(red: 0.043, green: 0.055, blue: 0.082)
                ]
                : [
                    Color(red: 0.992, green: 0.994, blue: 1.000),
                    Color(red: 0.953, green: 0.961, blue: 0.976)
                ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static func skyCardTextColor(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white : Color(red: 0.067, green: 0.075, blue: 0.094)
    }

    static func stageColor(_ stage: SleepStageKind) -> Color {
        switch stage {
        case .deep: return stageDeep
        case .core: return stageCore
        case .rem: return stageREM
        case .awake: return stageAwake
        }
    }
}

/// 精密加工陶瓷 / 黑曜石卡片：实心光学面 + 顶部 CNC 高光倒角发丝边 + 柔和景深阴影
struct GlacierCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    var cornerRadius: CGFloat = 22
    var padding: CGFloat = 16

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(GlacierTheme.cardFill(scheme))
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .stroke(GlacierTheme.specularRim(scheme), lineWidth: 0.75)
                    )
                    .shadow(
                        color: Color.black.opacity(scheme == .dark ? 0.40 : 0.045),
                        radius: scheme == .dark ? 16 : 14,
                        x: 0,
                        y: scheme == .dark ? 8 : 6
                    )
            )
    }
}

/// 精密仪器控制台卡片（替代廉价浅蓝渐变块）：拉丝钛金/黑曜石微光泽 + 顶部折射高光边
struct SkyGlassCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    var cornerRadius: CGFloat = 24
    var padding: CGFloat = 17

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(
                ZStack {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(GlacierTheme.skyGlassGradient(scheme))
                        .opacity(reduceTransparency ? 1.0 : 0.98)

                    // Subtle top optical refraction sheen
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(
                            RadialGradient(
                                colors: [GlacierTheme.opticalBlue.opacity(scheme == .dark ? 0.14 : 0.06), Color.clear],
                                center: .topLeading,
                                startRadius: 4,
                                endRadius: 220
                            )
                        )
                }
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .stroke(
                            LinearGradient(
                                colors: scheme == .dark
                                    ? [GlacierTheme.opticalCyan.opacity(0.26), Color.white.opacity(0.06), Color.white.opacity(0.08)]
                                    : [Color.white, GlacierTheme.opticalBlue.opacity(0.16), Color.black.opacity(0.07)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.85
                        )
                )
                .shadow(
                    color: Color.black.opacity(scheme == .dark ? 0.50 : 0.06),
                    radius: 20, x: 0, y: 10
                )
            )
    }
}

/// Emil Kowalski / Make Interfaces Feel Better 即时物理阻尼按压反馈（精确 0.96 按压比例，临界阻尼零多余弹跳）
struct ApplePressButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1.0)
            .opacity(configuration.isPressed ? 0.92 : 1.0)
            .animation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 1.0), value: configuration.isPressed)
    }
}

extension View {
    func glacierCard(cornerRadius: CGFloat = 22, padding: CGFloat = 16) -> some View {
        modifier(GlacierCardModifier(cornerRadius: cornerRadius, padding: padding))
    }

    func skyGlassCard(cornerRadius: CGFloat = 24, padding: CGFloat = 17) -> some View {
        modifier(SkyGlassCardModifier(cornerRadius: cornerRadius, padding: padding))
    }
}

/// 兼容旧引用的精密体征曲线（底层升级为 Dinggao 网格光学波形）
struct MiniSparklineView: View {
    let values: [Int]
    let strokeColor: Color

    var body: some View {
        PrecisionWaveformView(values: values, strokeColor: strokeColor, height: 34)
    }
}
