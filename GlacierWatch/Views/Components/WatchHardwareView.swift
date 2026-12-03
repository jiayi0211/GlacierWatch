import SwiftUI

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
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [GlacierTheme.accentBlue.opacity(0.26), .clear],
                            center: .center,
                            startRadius: 8,
                            endRadius: 84
                        )
                    )
                    .frame(width: 164, height: 164)

                VStack(spacing: -10) {
                    strapView(isTop: true)

                    ZStack(alignment: .trailing) {
                        // Metallic Bezel
                        RoundedRectangle(cornerRadius: 30, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: scheme == .dark
                                        ? [Color(red: 0.30, green: 0.36, blue: 0.48), Color(red: 0.16, green: 0.21, blue: 0.30)]
                                        : [Color(red: 0.96, green: 0.97, blue: 1.00), Color(red: 0.78, green: 0.83, blue: 0.91), Color(red: 0.58, green: 0.64, blue: 0.74)],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 124, height: 150)
                            .overlay(
                                RoundedRectangle(cornerRadius: 30, style: .continuous)
                                    .stroke(Color.white.opacity(scheme == .dark ? 0.20 : 0.85), lineWidth: 1.2)
                            )
                            .shadow(color: Color(red: 0.11, green: 0.22, blue: 0.43).opacity(scheme == .dark ? 0.50 : 0.22), radius: 18, x: 0, y: 12)

                        // Right-side flat button
                        RoundedRectangle(cornerRadius: 3, style: .continuous)
                            .fill(
                                LinearGradient(
                                    colors: [Color(white: 0.92), Color(white: 0.62)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .frame(width: 4, height: 30)
                            .offset(x: 4, y: -4)

                        // Live AMOLED Screen
                        WatchAMOLEDFaceView(
                            style: style,
                            batteryPercent: batteryPercent,
                            heartRate: heartRate,
                            steps: steps,
                            weatherText: weatherText,
                            sleepDurationText: sleepDurationText
                        )
                        .frame(width: 112, height: 138)
                        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 24, style: .continuous)
                                .stroke(Color.white.opacity(0.10), lineWidth: 1)
                        )
                        .frame(width: 124, height: 150)
                    }
                    .zIndex(2)

                    strapView(isTop: false)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Redmi Watch 2 当前表盘：\(style.displayName)，轻点切换表盘")
    }

    private func strapView(isTop: Bool) -> some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(
                LinearGradient(
                    colors: scheme == .dark
                        ? [Color(red: 0.12, green: 0.16, blue: 0.24), Color(red: 0.20, green: 0.25, blue: 0.35), Color(red: 0.10, green: 0.14, blue: 0.20)]
                        : [Color(red: 0.81, green: 0.85, blue: 0.91), Color(red: 0.92, green: 0.94, blue: 0.98), Color(red: 0.74, green: 0.79, blue: 0.87)],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
            .frame(width: 68, height: 50)
            .rotation3DEffect(.degrees(isTop ? 10 : -10), axis: (x: 1, y: 0, z: 0))
            .shadow(color: Color.black.opacity(0.08), radius: 6, x: 0, y: isTop ? -2 : 4)
    }
}

struct WatchAMOLEDFaceView: View {
    let style: WatchFaceStyle
    let batteryPercent: Int
    let heartRate: Int
    let steps: Int
    let weatherText: String
    let sleepDurationText: String

    private var currentTimeText: String {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm"
        return fmt.string(from: Date())
    }

    private var currentDateText: String {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "zh_CN")
        fmt.dateFormat = "M月d日 E"
        return fmt.string(from: Date())
    }

    var body: some View {
        ZStack {
            backgroundGradient

            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text(weatherText)
                    Spacer()
                    Text("\(batteryPercent)%")
                }
                .font(.system(size: 9, weight: .semibold))
                .foregroundColor(Color(red: 0.58, green: 0.77, blue: 0.99))

                Spacer(minLength: 4)

                centerFaceContent

                Spacer(minLength: 4)

                HStack {
                    Text("♥ \(heartRate)")
                    Spacer()
                    Text("\(steps)")
                }
                .font(.system(size: 9, weight: .medium, design: .rounded))
                .foregroundColor(.white.opacity(0.84))
                .padding(.top, 5)
                .overlay(
                    Rectangle()
                        .fill(Color.white.opacity(0.12))
                        .frame(height: 0.5),
                    alignment: .top
                )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
        }
    }

    @ViewBuilder
    private var backgroundGradient: some View {
        switch style {
        case .glacier:
            RadialGradient(
                colors: [GlacierTheme.accentBlue, Color(red: 0.06, green: 0.13, blue: 0.26), Color(red: 0.03, green: 0.04, blue: 0.08)],
                center: .topTrailing,
                startRadius: 4,
                endRadius: 110
            )
        case .modular:
            LinearGradient(
                colors: [Color(red: 0.05, green: 0.07, blue: 0.14), Color(red: 0.02, green: 0.03, blue: 0.06)],
                startPoint: .top,
                endPoint: .bottom
            )
        case .classic:
            RadialGradient(
                colors: [Color(red: 0.12, green: 0.18, blue: 0.30), Color(red: 0.03, green: 0.05, blue: 0.10)],
                center: .center,
                startRadius: 5,
                endRadius: 85
            )
        case .rings:
            RadialGradient(
                colors: [Color(red: 0.09, green: 0.16, blue: 0.29), Color(red: 0.02, green: 0.04, blue: 0.07)],
                center: .center,
                startRadius: 4,
                endRadius: 80
            )
        }
    }

    @ViewBuilder
    private var centerFaceContent: some View {
        switch style {
        case .glacier:
            VStack(alignment: .leading, spacing: 2) {
                Text(currentTimeText)
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .foregroundColor(.white)
                    .minimumScaleFactor(0.8)
                Text(currentDateText)
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundColor(.white.opacity(0.75))
            }

        case .modular:
            VStack(alignment: .leading, spacing: 3) {
                Text(currentTimeText)
                    .font(.system(size: 27, weight: .bold, design: .rounded))
                    .foregroundColor(GlacierTheme.stageCore)
                Text("睡眠 \(sleepDurationText)")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundColor(GlacierTheme.stageREM)
            }

        case .classic:
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.28), lineWidth: 1.5)
                    .frame(width: 58, height: 58)
                Rectangle()
                    .fill(.white)
                    .frame(width: 2.4, height: 17)
                    .offset(y: -8)
                    .rotationEffect(.degrees(-28))
                Rectangle()
                    .fill(GlacierTheme.stageCore)
                    .frame(width: 2, height: 22)
                    .offset(y: -10)
                    .rotationEffect(.degrees(104))
                Circle()
                    .fill(.white)
                    .frame(width: 5, height: 5)
            }
            .frame(maxWidth: .infinity)

        case .rings:
            HStack(spacing: 6) {
                ZStack {
                    Circle().trim(from: 0, to: 0.78).stroke(GlacierTheme.heartRed, style: StrokeStyle(lineWidth: 3.5, lineCap: .round)).frame(width: 40, height: 40).rotationEffect(.degrees(-90))
                    Circle().trim(from: 0, to: 0.88).stroke(GlacierTheme.okGreen, style: StrokeStyle(lineWidth: 3.5, lineCap: .round)).frame(width: 29, height: 29).rotationEffect(.degrees(-90))
                    Circle().trim(from: 0, to: 0.68).stroke(GlacierTheme.stageREM, style: StrokeStyle(lineWidth: 3.5, lineCap: .round)).frame(width: 18, height: 18).rotationEffect(.degrees(-90))
                }
                VStack(alignment: .trailing, spacing: 2) {
                    Text(currentTimeText)
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundColor(.white)
                    Text("三环达标")
                        .font(.system(size: 8.5, weight: .medium))
                        .foregroundColor(Color(red: 0.58, green: 0.77, blue: 0.99))
                }
            }
        }
    }
}
