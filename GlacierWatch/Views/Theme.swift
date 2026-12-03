import SwiftUI

enum GlacierTheme {
    static let accentBlue = Color(red: 0.231, green: 0.510, blue: 0.965)
    static let deepBlue = Color(red: 0.145, green: 0.388, blue: 0.922)
    static let appleIndigo = Color(red: 0.345, green: 0.337, blue: 0.839)
    static let mint = Color(red: 0.078, green: 0.722, blue: 0.651)
    static let coral = Color(red: 0.984, green: 0.443, blue: 0.522)
    static let stageDeep = Color(red: 0.216, green: 0.188, blue: 0.639)
    static let stageCore = Color(red: 0.000, green: 0.478, blue: 1.000)
    static let stageREM = Color(red: 0.024, green: 0.714, blue: 0.831)
    static let stageAwake = Color(red: 1.000, green: 0.420, blue: 0.341)
    static let heartRed = Color(red: 0.957, green: 0.247, blue: 0.369)
    static let okGreen = Color(red: 0.063, green: 0.725, blue: 0.506)

    static func pageBackground(_ scheme: ColorScheme) -> some View {
        ZStack {
            LinearGradient(
                colors: scheme == .dark
                    ? [Color(red: 0.047, green: 0.067, blue: 0.118), Color(red: 0.035, green: 0.051, blue: 0.094)]
                    : [Color(red: 0.965, green: 0.969, blue: 0.988), Color(red: 0.945, green: 0.957, blue: 0.984)],
                startPoint: .top,
                endPoint: .bottom
            )
            RadialGradient(
                colors: [accentBlue.opacity(scheme == .dark ? 0.18 : 0.14), Color.clear],
                center: .top,
                startRadius: 10,
                endRadius: 340
            )
        }
        .ignoresSafeArea()
    }

    static func skyGlassGradient(_ scheme: ColorScheme) -> LinearGradient {
        LinearGradient(
            colors: scheme == .dark
                ? [
                    Color(red: 0.188, green: 0.376, blue: 0.776).opacity(0.84),
                    Color(red: 0.133, green: 0.314, blue: 0.722).opacity(0.92),
                    Color(red: 0.102, green: 0.243, blue: 0.627).opacity(0.96)
                ]
                : [
                    Color(red: 0.816, green: 0.898, blue: 1.000).opacity(0.90),
                    Color(red: 0.541, green: 0.729, blue: 1.000).opacity(0.92),
                    Color(red: 0.322, green: 0.569, blue: 1.000).opacity(0.96)
                ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
    }

    static func skyCardTextColor(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.941, green: 0.965, blue: 1.0) : Color(red: 0.043, green: 0.122, blue: 0.267)
    }

    static func cardFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.082, green: 0.114, blue: 0.188) : Color.white
    }

    static func cardBorder(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.08) : Color(red: 0.58, green: 0.64, blue: 0.72).opacity(0.16)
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

struct GlacierCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    var cornerRadius: CGFloat = 26
    var padding: CGFloat = 16

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(GlacierTheme.cardFill(scheme))
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .stroke(GlacierTheme.cardBorder(scheme), lineWidth: 1)
                    )
                    .shadow(color: Color.black.opacity(scheme == .dark ? 0.32 : 0.048), radius: 18, x: 0, y: 6)
            )
    }
}

struct SkyGlassCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    var cornerRadius: CGFloat = 28
    var padding: CGFloat = 16

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(GlacierTheme.skyGlassGradient(scheme))
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .stroke(Color.white.opacity(scheme == .dark ? 0.20 : 0.86), lineWidth: 1)
                    )
                    .shadow(color: GlacierTheme.accentBlue.opacity(scheme == .dark ? 0.36 : 0.24), radius: 22, x: 0, y: 12)
            )
    }
}

extension View {
    func glacierCard(cornerRadius: CGFloat = 26, padding: CGFloat = 16) -> some View {
        modifier(GlacierCardModifier(cornerRadius: cornerRadius, padding: padding))
    }

    func skyGlassCard(cornerRadius: CGFloat = 28, padding: CGFloat = 16) -> some View {
        modifier(SkyGlassCardModifier(cornerRadius: cornerRadius, padding: padding))
    }
}

struct MiniSparklineView: View {
    let values: [Int]
    let strokeColor: Color

    var body: some View {
        GeometryReader { geo in
            if values.count >= 2 {
                let minV = Double(values.min() ?? 0)
                let maxV = Double(values.max() ?? 1)
                let span = max(1.0, maxV - minV)

                Path { path in
                    for (idx, val) in values.enumerated() {
                        let x = geo.size.width * CGFloat(idx) / CGFloat(values.count - 1)
                        let norm = (Double(val) - minV) / span
                        let y = geo.size.height * (1.0 - CGFloat(norm) * 0.78 - 0.11)
                        if idx == 0 { path.move(to: CGPoint(x: x, y: y)) }
                        else { path.addLine(to: CGPoint(x: x, y: y)) }
                    }
                }
                .stroke(strokeColor, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }
        }
        .frame(height: 24)
    }
}
