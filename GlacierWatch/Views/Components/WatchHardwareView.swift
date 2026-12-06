import SwiftUI

/// CNC 精密拉丝铝合金 Redmi Watch 2 (`midr.watch.k65`) 硬件实体渲染
/// 融入 Dinggao 瑞士机械精密光环 + 2.5D 曲面蓝宝石玻璃反光 + 右侧物理按键倒角
struct WatchHardwareView: View {
    @Environment(\.colorScheme) private var scheme
    let style: WatchFaceStyle
    let batteryPercent: Int
    let heartRate: Int
    let steps: Int
    let weatherText: String
    let sleepDurationText: String
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            ZStack {
                // Precision Horological 48-tick Halo Ring behind hardware
                Canvas { context, size in
                    let center = CGPoint(x: size.width / 2, y: size.height / 2)
                    let outerR = min(size.width, size.height) * 0.49
                    let ticks = 48
                    for i in 0..<ticks {
                        let rad = Double(i) * (360.0 / Double(ticks)) * .pi / 180.0
                        let isMajor = (i % 6 == 0)
                        let len: CGFloat = isMajor ? 7.5 : 3.5
                        let p1 = CGPoint(x: center.x + CGFloat(cos(rad)) * (outerR - len),
                                         y: center.y + CGFloat(sin(rad)) * (outerR - len))
                        let p2 = CGPoint(x: center.x + CGFloat(cos(rad)) * outerR,
                                         y: center.y + CGFloat(sin(rad)) * outerR)
                        var path = Path()
                        path.move(to: p1)
                        path.addLine(to: p2)
                        let c = scheme == .dark
                            ? Color.white.opacity(isMajor ? 0.18 : 0.07)
                            : Color.black.opacity(isMajor ? 0.14 : 0.055)
                        context.stroke(path, with: .color(c), style: StrokeStyle(lineWidth: isMajor ? 1.0 : 0.65, lineCap: .round))
                    }
                }
                .frame(width: 176, height: 176)

                // Subtle Optical Sapphire Studio Backlight
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [GlacierTheme.opticalBlue.opacity(scheme == .dark ? 0.18 : 0.08), .clear],
                            center: .center,
                            startRadius: 12,
                            endRadius: 86
                        )
                    )
                    .frame(width: 172, height: 172)

                VStack(spacing: -11) {
                    strapView(isTop: true)

                    ZStack(alignment: .trailing) {
                        // CNC Machined Outer Chassis
                        RoundedRectangle(cornerRadius: 28, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: scheme == .dark
                                        ? [Color(red: 0.28, green: 0.31, blue: 0.38), Color(red: 0.13, green: 0.15, blue: 0.20), Color(red: 0.21, green: 0.24, blue: 0.30)]
                                        : [Color(red: 0.94, green: 0.95, blue: 0.97), Color(red: 0.78, green: 0.81, blue: 0.86), Color(red: 0.65, green: 0.69, blue: 0.75)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 118, height: 144)
                            .overlay(
                                RoundedRectangle(cornerRadius: 28, style: .continuous)
                                    .stroke(
                                        LinearGradient(
                                            colors: [Color.white.opacity(scheme == .dark ? 0.38 : 0.95), Color.black.opacity(0.22)],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        ),
                                        lineWidth: 1.1
                                    )
                            )
                            .shadow(color: Color.black.opacity(scheme == .dark ? 0.65 : 0.18), radius: 18, x: 0, y: 12)

                        // Inner Deep Black Glass Gasket
                        RoundedRectangle(cornerRadius: 25, style: .continuous)
                            .fill(Color(red: 0.03, green: 0.035, blue: 0.045))
                            .frame(width: 112, height: 138)
                            .frame(width: 118, height: 144)

                        // Machined Right-Side Flat Tactile Button (K65 signature)
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: scheme == .dark
                                        ? [Color(white: 0.45), Color(white: 0.22), Color(white: 0.34)]
                                        : [Color(white: 0.95), Color(white: 0.66), Color(white: 0.78)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .frame(width: 3.5, height: 28)
                            .overlay(
                                RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                                    .stroke(Color.black.opacity(0.18), lineWidth: 0.4)
                            )
                            .offset(x: 3.5, y: 0)

                        // Live AMOLED 320x360 Precision Face + 2.5D Sapphire Specular Reflection
                        ZStack {
                            WatchAMOLEDFaceView(
                                style: style,
                                batteryPercent: batteryPercent,
                                heartRate: heartRate,
                                steps: steps,
                                weatherText: weatherText,
                                sleepDurationText: sleepDurationText
                            )

                            // Subtle 2.5D curved glass diagonal specular reflection
                            LinearGradient(
                                colors: [Color.white.opacity(0.16), Color.white.opacity(0.02), Color.clear, Color.white.opacity(0.05)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                            .allowsHitTesting(false)
                        }
                        .frame(width: 104, height: 128)
                        .clipShape(RoundedRectangle(cornerRadius: 21, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 21, style: .continuous)
                                .stroke(Color.white.opacity(0.11), lineWidth: 0.7)
                        )
                        .frame(width: 118, height: 144)
                    }
                    .zIndex(2)

                    strapView(isTop: false)
                }
            }
        }
        .buttonStyle(ApplePressButtonStyle())
        .accessibilityLabel("Redmi Watch 2 当前表盘：\(style.displayName)，轻点切换表盘")
    }

    private func strapView(isTop: Bool) -> some View {
        RoundedRectangle(cornerRadius: 11, style: .continuous)
            .fill(
                LinearGradient(
                    colors: scheme == .dark
                        ? [Color(red: 0.08, green: 0.09, blue: 0.12), Color(red: 0.15, green: 0.17, blue: 0.21), Color(red: 0.07, green: 0.08, blue: 0.11)]
                        : [Color(red: 0.80, green: 0.82, blue: 0.86), Color(red: 0.90, green: 0.91, blue: 0.94), Color(red: 0.75, green: 0.78, blue: 0.82)],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
            .frame(width: 60, height: 42)
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .stroke(Color.white.opacity(scheme == .dark ? 0.07 : 0.45), lineWidth: 0.6)
            )
            .rotation3DEffect(.degrees(isTop ? 12 : -12), axis: (x: 1, y: 0, z: 0))
            .shadow(color: Color.black.opacity(scheme == .dark ? 0.35 : 0.08), radius: 5, x: 0, y: isTop ? -2 : 4)
    }
}

struct WatchAMOLEDFaceView: View {
    let style: WatchFaceStyle
    let batteryPercent: Int
    let heartRate: Int
    let steps: Int
    let weatherText: String
    let sleepDurationText: String

    private static let timeFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt
    }()

    private static let dateFormatter: DateFormatter = {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.dateFormat = "MM.dd EEE"
        return fmt
    }()

    var body: some View {
        TimelineView(.everyMinute) { context in
            let now = context.date
            ZStack {
                Color(red: 0.025, green: 0.029, blue: 0.039)

                // Hairline outer bezel tick accent inside AMOLED
                if style == .glacier || style == .classic {
                    RadialGradient(
                        colors: [GlacierTheme.opticalBlue.opacity(0.20), Color.clear],
                        center: .top,
                        startRadius: 2,
                        endRadius: 85
                    )
                }

                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text(weatherText)
                        Spacer()
                        Text("\(batteryPercent)%")
                            .foregroundColor(GlacierTheme.opticalCyan)
                    }
                    .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.68))

                    Spacer(minLength: 4)

                    centerFaceContent(now: now)

                    Spacer(minLength: 4)

                    HStack {
                        Text("HR \(heartRate)")
                        Spacer()
                        Text("\(steps)")
                    }
                    .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                    .foregroundColor(.white.opacity(0.75))
                    .padding(.top, 5)
                    .overlay(
                        Rectangle()
                            .fill(Color.white.opacity(0.14))
                            .frame(height: 0.5),
                        alignment: .top
                    )
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 9)
            }
        }
    }

    @ViewBuilder
    private func centerFaceContent(now: Date) -> some View {
        let timeText = Self.timeFormatter.string(from: now)
        let dateText = Self.dateFormatter.string(from: now)
        let comps = Calendar.current.dateComponents([.hour, .minute], from: now)
        let hourDeg = Double((comps.hour ?? 10) % 12) * 30.0 + Double(comps.minute ?? 0) * 0.5
        let minuteDeg = Double(comps.minute ?? 10) * 6.0

        switch style {
        case .glacier:
            VStack(alignment: .leading, spacing: 2) {
                Text(timeText)
                    .font(.system(size: 28, weight: .light, design: .default))
                    .monospacedDigit()
                    .lineLimit(1)
                    .foregroundColor(.white)
                    .minimumScaleFactor(0.72)
                Text(dateText.uppercased())
                    .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                    .tracking(0.8)
                    .foregroundColor(GlacierTheme.opticalCyan.opacity(0.88))
            }

        case .modular:
            VStack(alignment: .leading, spacing: 3) {
                Text(timeText)
                    .font(.system(size: 25, weight: .medium, design: .monospaced))
                    .foregroundColor(.white)
                HStack(spacing: 4) {
                    Rectangle().fill(GlacierTheme.opticalCyan).frame(width: 2, height: 9)
                    Text("SLEEP \(sleepDurationText)")
                        .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.76))
                }
            }

        case .classic:
            ZStack {
                // Swiss Chronometer mini ticks
                Canvas { context, size in
                    let c = CGPoint(x: size.width / 2, y: size.height / 2)
                    let r = min(size.width, size.height) * 0.48
                    for i in 0..<24 {
                        let a = Double(i) * 15.0 * .pi / 180.0
                        let major = (i % 6 == 0)
                        var p = Path()
                        p.move(to: CGPoint(x: c.x + CGFloat(cos(a)) * (r - (major ? 4.5 : 2.2)),
                                           y: c.y + CGFloat(sin(a)) * (r - (major ? 4.5 : 2.2))))
                        p.addLine(to: CGPoint(x: c.x + CGFloat(cos(a)) * r,
                                              y: c.y + CGFloat(sin(a)) * r))
                        context.stroke(p, with: .color(.white.opacity(major ? 0.72 : 0.25)), lineWidth: major ? 1.1 : 0.6)
                    }
                }
                .frame(width: 60, height: 60)

                Rectangle()
                    .fill(.white)
                    .frame(width: 1.8, height: 15)
                    .offset(y: -7.5)
                    .rotationEffect(.degrees(hourDeg))
                Rectangle()
                    .fill(GlacierTheme.opticalCyan)
                    .frame(width: 1.3, height: 22)
                    .offset(y: -11)
                    .rotationEffect(.degrees(minuteDeg))
                Circle()
                    .fill(.white)
                    .frame(width: 4, height: 4)
            }
            .frame(maxWidth: .infinity)

        case .rings:
            HStack(spacing: 6) {
                ZStack {
                    Circle().trim(from: 0, to: 0.78).stroke(GlacierTheme.opticalBlue, style: StrokeStyle(lineWidth: 3.0, lineCap: .round)).frame(width: 38, height: 38).rotationEffect(.degrees(-90))
                    Circle().trim(from: 0, to: 0.88).stroke(GlacierTheme.opticalCyan, style: StrokeStyle(lineWidth: 3.0, lineCap: .round)).frame(width: 28, height: 28).rotationEffect(.degrees(-90))
                    Circle().trim(from: 0, to: 0.68).stroke(Color.white.opacity(0.85), style: StrokeStyle(lineWidth: 3.0, lineCap: .round)).frame(width: 18, height: 18).rotationEffect(.degrees(-90))
                }
                VStack(alignment: .trailing, spacing: 2) {
                    Text(timeText)
                        .font(.system(size: 14, weight: .medium, design: .monospaced))
                        .foregroundColor(.white)
                    Text("SYNC OK")
                        .font(.system(size: 7.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(GlacierTheme.opticalCyan)
                }
            }
        }
    }
}
