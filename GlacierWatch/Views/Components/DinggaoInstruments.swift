import SwiftUI

// MARK: - 1. Damped Precision Tick Dial (Inspired by Dinggao Damped Dial & Refractive Ring)

/// 精密机械游标圆盘仪表：60 根径向微刻度 + 光学蓝宝石弧线 + 折射玻璃光珠 + 等宽精密读数
struct DampedTickDialView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let progress: Double       // 0.0 ... 1.0
    let valueText: String      // e.g. "84%" or "74"
    let labelText: String      // e.g. "RECOVERY" or "BATTERY"
    var accent: Color = GlacierTheme.opticalBlue
    var size: CGFloat = 112
    var tickCount: Int = 60

    @State private var animatedProgress: Double = 0

    var body: some View {
        let clamped = min(1.0, max(0.0, animatedProgress))
        let startDeg = -225.0
        let sweepDeg = 270.0
        let activeDeg = startDeg + sweepDeg * clamped
        let activeRad = activeDeg * .pi / 180.0
        let ringRadius = size * 0.365

        ZStack {
            // Precision machined radial tick ring
            Canvas { context, canvasSize in
                let center = CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
                let outerR = min(canvasSize.width, canvasSize.height) * 0.49
                let activeTicks = Int(round(Double(tickCount) * clamped))

                for i in 0...tickCount {
                    let frac = Double(i) / Double(tickCount)
                    let deg = startDeg + sweepDeg * frac
                    let rad = deg * .pi / 180.0
                    let isMajor = (i % 5 == 0)
                    let tickLen: CGFloat = isMajor ? size * 0.072 : size * 0.042
                    let innerR = outerR - tickLen

                    let p1 = CGPoint(x: center.x + CGFloat(cos(rad)) * innerR,
                                     y: center.y + CGFloat(sin(rad)) * innerR)
                    let p2 = CGPoint(x: center.x + CGFloat(cos(rad)) * outerR,
                                     y: center.y + CGFloat(sin(rad)) * outerR)

                    var path = Path()
                    path.move(to: p1)
                    path.addLine(to: p2)

                    let isLit = i <= activeTicks
                    let tickColor: Color = isLit
                        ? accent.opacity(isMajor ? 0.95 : 0.65)
                        : (scheme == .dark ? Color.white.opacity(isMajor ? 0.16 : 0.08) : Color.black.opacity(isMajor ? 0.15 : 0.07))

                    context.stroke(
                        path,
                        with: .color(tickColor),
                        style: StrokeStyle(lineWidth: isMajor ? 1.25 : 0.85, lineCap: .round)
                    )
                }

                // Track base arc
                var trackArc = Path()
                trackArc.addArc(
                    center: center,
                    radius: ringRadius,
                    startAngle: .degrees(startDeg),
                    endAngle: .degrees(startDeg + sweepDeg),
                    clockwise: false
                )
                context.stroke(
                    trackArc,
                    with: .color(scheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06)),
                    style: StrokeStyle(lineWidth: size * 0.048, lineCap: .round)
                )

                // Active refractive sapphire arc
                if clamped > 0.01 {
                    var activeArc = Path()
                    activeArc.addArc(
                        center: center,
                        radius: ringRadius,
                        startAngle: .degrees(startDeg),
                        endAngle: .degrees(activeDeg),
                        clockwise: false
                    )
                    context.stroke(
                        activeArc,
                        with: .linearGradient(
                            Gradient(colors: [accent.opacity(0.45), accent, GlacierTheme.opticalCyan]),
                            startPoint: CGPoint(x: 0, y: canvasSize.height),
                            endPoint: CGPoint(x: canvasSize.width, y: 0)
                        ),
                        style: StrokeStyle(lineWidth: size * 0.052, lineCap: .round)
                    )
                }
            }

            // Inner machined recessed dial plate
            Circle()
                .fill(
                    LinearGradient(
                        colors: scheme == .dark
                            ? [Color(red: 0.08, green: 0.09, blue: 0.13), Color(red: 0.04, green: 0.05, blue: 0.07)]
                            : [Color.white, Color(red: 0.96, green: 0.97, blue: 0.99)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: size * 0.64, height: size * 0.64)
                .overlay(
                    Circle()
                        .stroke(
                            LinearGradient(
                                colors: scheme == .dark
                                    ? [Color.white.opacity(0.14), Color.white.opacity(0.03)]
                                    : [Color.white, Color.black.opacity(0.08)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.8
                        )
                )
                .shadow(color: Color.black.opacity(scheme == .dark ? 0.45 : 0.07), radius: 8, x: 0, y: 4)

            // Refractive glass orb bead at active arc tip
            if clamped > 0.01 {
                let orbX = CGFloat(cos(activeRad)) * ringRadius
                let orbY = CGFloat(sin(activeRad)) * ringRadius
                ZStack {
                    Circle()
                        .fill(GlacierTheme.opticalCyan.opacity(scheme == .dark ? 0.45 : 0.30))
                        .frame(width: size * 0.17, height: size * 0.17)
                        .blur(radius: 4)
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [.white, GlacierTheme.opticalCyan, accent],
                                center: .topLeading,
                                startRadius: 0.5,
                                endRadius: size * 0.07
                            )
                        )
                        .frame(width: size * 0.095, height: size * 0.095)
                        .overlay(Circle().stroke(Color.white.opacity(0.85), lineWidth: 0.7))
                }
                .offset(x: orbX, y: orbY)
            }

            // Center precision readout
            VStack(spacing: 1) {
                Text(valueText)
                    .font(.system(size: size * 0.245, weight: .medium, design: .default))
                    .monospacedDigit()
                    .foregroundColor(.primary)
                Text(labelText)
                    .font(.system(size: max(8, size * 0.078), weight: .semibold, design: .monospaced))
                    .tracking(1.1)
                    .foregroundColor(.secondary)
            }
        }
        .frame(width: size, height: size)
        .onAppear {
            if reduceMotion {
                animatedProgress = progress
            } else {
                withAnimation(.spring(response: 0.65, dampingFraction: 0.88)) {
                    animatedProgress = progress
                }
            }
        }
        .onChange(of: progress) { newValue in
            if reduceMotion {
                animatedProgress = newValue
            } else {
                withAnimation(.spring(response: 0.45, dampingFraction: 0.90)) {
                    animatedProgress = newValue
                }
            }
        }
    }
}

// MARK: - 2. Vernier Precision Ruler Scale (Inspired by Dinggao Gyro Compass & Vernier Scrubber)

/// 精密游标卡尺刻度条：毫米级主/次刻度 + 蓝宝石激光准星线 + 居中浮雕读数胶囊
struct VernierRulerScaleView: View {
    @Environment(\.colorScheme) private var scheme

    let normalizedPosition: Double // 0.0 ... 1.0
    let readoutText: String        // e.g. "ACWR 1.10" or "700 M"
    let leftTickLabel: String      // e.g. "0.60"
    let centerTickLabel: String    // e.g. "1.00 OPTIMAL"
    let rightTickLabel: String     // e.g. "1.60"
    var accent: Color = GlacierTheme.opticalBlue

    var body: some View {
        let pos = min(0.96, max(0.04, normalizedPosition))

        VStack(spacing: 6) {
            ZStack {
                // Machined scale recess
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(scheme == .dark ? Color.white.opacity(0.035) : Color(red: 0.965, green: 0.970, blue: 0.980))
                    .overlay(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .stroke(GlacierTheme.hairlineBorder(scheme), lineWidth: 0.7)
                    )

                // Vernier hairline ticks + optimal zone + laser needle
                Canvas { context, size in
                    let tickTotal = 40
                    let insetX: CGFloat = 12
                    let usableW = max(1, size.width - insetX * 2)

                    // Optimal center sweet-spot band (0.35 ... 0.65)
                    let bandRect = CGRect(
                        x: insetX + usableW * 0.35,
                        y: 1,
                        width: usableW * 0.30,
                        height: size.height - 2
                    )
                    context.fill(
                        Path(roundedRect: bandRect, cornerRadius: 4),
                        with: .color(accent.opacity(scheme == .dark ? 0.11 : 0.07))
                    )

                    for i in 0...tickTotal {
                        let x = insetX + usableW * CGFloat(i) / CGFloat(tickTotal)
                        let isMajor = (i % 5 == 0)
                        let h: CGFloat = isMajor ? 12 : 6
                        var p = Path()
                        p.move(to: CGPoint(x: x, y: 5))
                        p.addLine(to: CGPoint(x: x, y: 5 + h))
                        let col = scheme == .dark
                            ? Color.white.opacity(isMajor ? 0.34 : 0.13)
                            : Color.black.opacity(isMajor ? 0.28 : 0.11)
                        context.stroke(p, with: .color(col), lineWidth: isMajor ? 1.0 : 0.75)
                    }

                    // Laser indicator needle
                    let needleX = insetX + usableW * CGFloat(pos)
                    var needle = Path()
                    needle.move(to: CGPoint(x: needleX, y: 2))
                    needle.addLine(to: CGPoint(x: needleX, y: size.height - 2))
                    context.stroke(needle, with: .color(accent), lineWidth: 1.6)

                    // Top optical dot on needle
                    let dotRect = CGRect(x: needleX - 2.5, y: 1.5, width: 5, height: 5)
                    context.fill(Path(ellipseIn: dotRect), with: .color(accent))
                }

                // Floating center readout pill
                Text(readoutText)
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .tracking(0.6)
                    .foregroundColor(.primary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3.5)
                    .background(
                        Capsule()
                            .fill(scheme == .dark ? Color(red: 0.10, green: 0.12, blue: 0.17) : Color.white)
                            .overlay(Capsule().stroke(accent.opacity(0.45), lineWidth: 0.8))
                            .shadow(color: Color.black.opacity(scheme == .dark ? 0.45 : 0.08), radius: 5, x: 0, y: 2)
                    )
                    .offset(y: 6)
            }
            .frame(height: 38)

            HStack {
                Text(leftTickLabel)
                Spacer()
                Text(centerTickLabel)
                    .foregroundColor(accent)
                Spacer()
                Text(rightTickLabel)
            }
            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
            .foregroundColor(.secondary)
        }
    }
}

// MARK: - 3. Luminous Activity Dot Matrix (Inspired by Dinggao Dot Heatmap)

/// 28 日负荷/睡眠一致性发光矩阵点阵（高精度 4×7 或 4×14 光学蓝宝石点阵）
struct ActivityDotMatrixView: View {
    @Environment(\.colorScheme) private var scheme

    let intensities: [Double]   // normalized 0.0 ... 1.0 (e.g. 28 days)
    var columns: Int = 14
    var accent: Color = GlacierTheme.opticalBlue

    var body: some View {
        let rows = max(1, Int(ceil(Double(max(intensities.count, columns)) / Double(columns))))
        let padded: [Double] = (0..<(rows * columns)).map { idx in
            idx < intensities.count ? min(1.0, max(0.0, intensities[idx])) : 0.0
        }

        VStack(spacing: 4) {
            ForEach(0..<rows, id: \.self) { row in
                HStack(spacing: 4) {
                    ForEach(0..<columns, id: \.self) { col in
                        let v = padded[row * columns + col]
                        RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                            .fill(cellColor(for: v))
                            .overlay(
                                RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                                    .stroke(v > 0.72 ? Color.white.opacity(scheme == .dark ? 0.35 : 0.65) : Color.clear, lineWidth: 0.6)
                            )
                            .frame(maxWidth: .infinity)
                            .aspectRatio(1.0, contentMode: .fit)
                    }
                }
            }
        }
    }

    private func cellColor(for v: Double) -> Color {
        if v <= 0.06 {
            return scheme == .dark ? Color.white.opacity(0.055) : Color.black.opacity(0.05)
        } else if v < 0.35 {
            return accent.opacity(scheme == .dark ? 0.28 : 0.22)
        } else if v < 0.65 {
            return accent.opacity(scheme == .dark ? 0.58 : 0.52)
        } else if v < 0.85 {
            return accent.opacity(0.88)
        } else {
            return scheme == .dark ? GlacierTheme.opticalCyan : GlacierTheme.deepSapphire
        }
    }
}

// MARK: - 4. Optical Segmented Capsule (Inspired by Dinggao Segmented Capsule)

/// 光学折射分段胶囊控制器：丝滑物理弹簧滑块 + 顶部高光倒角 + 柔和蓝宝石折射光晕
struct OpticalSegmentedCapsule<Item: Identifiable & Hashable>: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let items: [Item]
    @Binding var selection: Item
    let title: (Item) -> String

    @Namespace private var pillNamespace

    var body: some View {
        HStack(spacing: 3) {
            ForEach(items) { item in
                let isSelected = (selection == item)
                Button {
                    if reduceMotion {
                        selection = item
                    } else {
                        withAnimation(.spring(response: 0.32, dampingFraction: 0.88)) {
                            selection = item
                        }
                    }
                } label: {
                    Text(title(item))
                        .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                        .foregroundColor(isSelected ? .primary : .secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.82)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8.5)
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(
                                        LinearGradient(
                                            colors: scheme == .dark
                                                ? [Color(red: 0.16, green: 0.20, blue: 0.28), Color(red: 0.10, green: 0.12, blue: 0.18)]
                                                : [Color.white, Color(red: 0.94, green: 0.97, blue: 1.0)],
                                            startPoint: .top,
                                            endPoint: .bottom
                                        )
                                    )
                                    .overlay(
                                        Capsule()
                                            .stroke(
                                                LinearGradient(
                                                    colors: scheme == .dark
                                                        ? [GlacierTheme.opticalCyan.opacity(0.42), Color.white.opacity(0.08)]
                                                        : [Color.white, GlacierTheme.opticalBlue.opacity(0.28)],
                                                    startPoint: .top,
                                                    endPoint: .bottom
                                                ),
                                                lineWidth: 0.9
                                            )
                                    )
                                    .shadow(
                                        color: GlacierTheme.opticalBlue.opacity(scheme == .dark ? 0.24 : 0.15),
                                        radius: 10, x: 0, y: 3
                                    )
                                    .matchedGeometryEffect(id: "opticalPill", in: pillNamespace)
                            }
                        }
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3.5)
        .background(
            Capsule()
                .fill(scheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.045))
                .overlay(Capsule().stroke(GlacierTheme.hairlineBorder(scheme), lineWidth: 0.7))
        )
    }
}

// MARK: - 5. Precision Telemetry Waveform (Inspired by Dinggao Harmonic Wave)

/// 精密网格体征曲线：标定背景发丝网格 + 柔和面积光晕 + 末端激光活点
struct PrecisionWaveformView: View {
    @Environment(\.colorScheme) private var scheme

    let values: [Int]
    var strokeColor: Color = GlacierTheme.opticalBlue
    var height: CGFloat = 46

    var body: some View {
        Canvas { context, size in
            // Faint calibrated instrument grid
            for row in 1...2 {
                let y = size.height * CGFloat(row) / 3.0
                var grid = Path()
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(
                    grid,
                    with: .color(scheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.05)),
                    style: StrokeStyle(lineWidth: 0.6, dash: [2, 3])
                )
            }

            guard values.count >= 2 else { return }
            let minV = Double(values.min() ?? 0)
            let maxV = Double(values.max() ?? 1)
            let span = max(1.0, maxV - minV)

            let pts: [CGPoint] = values.enumerated().map { idx, val in
                let x = (size.width - 8) * CGFloat(idx) / CGFloat(values.count - 1) + 4
                let norm = (Double(val) - minV) / span
                let y = size.height * (1.0 - CGFloat(norm) * 0.74 - 0.14)
                return CGPoint(x: x, y: y)
            }

            var line = Path()
            line.move(to: pts[0])
            for i in 1..<pts.count {
                let prev = pts[i - 1]
                let curr = pts[i]
                let midX = (prev.x + curr.x) / 2
                line.addCurve(to: curr,
                              control1: CGPoint(x: midX, y: prev.y),
                              control2: CGPoint(x: midX, y: curr.y))
            }

            // Luminous gradient fill under curve
            var fillPath = line
            if let last = pts.last, let first = pts.first {
                fillPath.addLine(to: CGPoint(x: last.x, y: size.height))
                fillPath.addLine(to: CGPoint(x: first.x, y: size.height))
                fillPath.closeSubpath()
                context.fill(
                    fillPath,
                    with: .linearGradient(
                        Gradient(colors: [strokeColor.opacity(scheme == .dark ? 0.24 : 0.16), strokeColor.opacity(0.0)]),
                        startPoint: CGPoint(x: 0, y: 0),
                        endPoint: CGPoint(x: 0, y: size.height)
                    )
                )
            }

            context.stroke(line, with: .color(strokeColor), style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))

            // Glowing live end-point
            if let last = pts.last {
                let halo = CGRect(x: last.x - 5.5, y: last.y - 5.5, width: 11, height: 11)
                context.fill(Path(ellipseIn: halo), with: .color(strokeColor.opacity(0.24)))
                let dot = CGRect(x: last.x - 2.6, y: last.y - 2.6, width: 5.2, height: 5.2)
                context.fill(Path(ellipseIn: dot), with: .color(strokeColor))
                let spec = CGRect(x: last.x - 1.1, y: last.y - 1.1, width: 2.2, height: 2.2)
                context.fill(Path(ellipseIn: spec), with: .color(.white))
            }
        }
        .frame(height: height)
    }
}

// MARK: - 6. Solar Daylight Arc (Inspired by Dinggao Solar Arc)

/// 天文日照轨迹拱线：虚线抛物线轨迹 + 地平发丝线 + 日出日落等宽时刻 + 光学日球
struct SolarDaylightArcView: View {
    @Environment(\.colorScheme) private var scheme

    let sunriseText: String
    let sunsetText: String
    let progress: Double // 0.0 ... 1.0 along daylight arc

    var body: some View {
        let t = min(0.95, max(0.05, progress))

        VStack(spacing: 4) {
            Canvas { context, size in
                let horizonY = size.height - 6
                let leftX: CGFloat = 10
                let rightX: CGFloat = size.width - 10
                let peakY: CGFloat = 8

                // Horizon hairline
                var horizon = Path()
                horizon.move(to: CGPoint(x: 0, y: horizonY))
                horizon.addLine(to: CGPoint(x: size.width, y: horizonY))
                context.stroke(horizon, with: .color(GlacierTheme.hairlineBorder(scheme)), lineWidth: 0.75)

                // Full dashed parabolic arc
                var arc = Path()
                let steps = 48
                for i in 0...steps {
                    let f = CGFloat(i) / CGFloat(steps)
                    let x = leftX + (rightX - leftX) * f
                    let y = horizonY - (horizonY - peakY) * sin(f * .pi)
                    if i == 0 { arc.move(to: CGPoint(x: x, y: y)) }
                    else { arc.addLine(to: CGPoint(x: x, y: y)) }
                }
                context.stroke(
                    arc,
                    with: .color(scheme == .dark ? Color.white.opacity(0.16) : Color.black.opacity(0.14)),
                    style: StrokeStyle(lineWidth: 1.0, dash: [2.5, 3])
                )

                // Lit elapsed arc
                var litArc = Path()
                let litSteps = max(2, Int(Double(steps) * t))
                for i in 0...litSteps {
                    let f = CGFloat(i) / CGFloat(steps)
                    let x = leftX + (rightX - leftX) * f
                    let y = horizonY - (horizonY - peakY) * sin(f * .pi)
                    if i == 0 { litArc.move(to: CGPoint(x: x, y: y)) }
                    else { litArc.addLine(to: CGPoint(x: x, y: y)) }
                }
                context.stroke(litArc, with: .color(GlacierTheme.opticalBlue), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))

                // Current Sun Optical Orb
                let fx = CGFloat(t)
                let sunX = leftX + (rightX - leftX) * fx
                let sunY = horizonY - (horizonY - peakY) * sin(fx * .pi)
                context.fill(
                    Path(ellipseIn: CGRect(x: sunX - 7, y: sunY - 7, width: 14, height: 14)),
                    with: .color(GlacierTheme.opticalBlue.opacity(0.24))
                )
                context.fill(
                    Path(ellipseIn: CGRect(x: sunX - 3.4, y: sunY - 3.4, width: 6.8, height: 6.8)),
                    with: .color(GlacierTheme.opticalBlue)
                )
                context.fill(
                    Path(ellipseIn: CGRect(x: sunX - 1.3, y: sunY - 1.3, width: 2.6, height: 2.6)),
                    with: .color(.white)
                )
            }
            .frame(height: 52)

            HStack {
                Text("RISE \(sunriseText)")
                Spacer()
                Text("SET \(sunsetText)")
            }
            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
            .foregroundColor(.secondary)
        }
    }
}

// MARK: - 7. 5-Axis Optical Biometric Radar (Inspired by Dinggao Radar Metrics)

/// 5 维生命体征光学极坐标雷达：同心虚线校准环 + 5 条径向坐标轴 + 蓝宝石半透明雷达多边形 + 发光节点
struct BiometricRadarView: View {
    @Environment(\.colorScheme) private var scheme

    let labels: [String]          // 5 axis titles
    let values: [Double]          // 5 normalized scores 0.25 ... 1.0
    let outlierFlags: [Bool]      // highlights anomalous node in coral/red
    var accent: Color = GlacierTheme.opticalBlue
    var size: CGFloat = 178

    var body: some View {
        let count = max(3, min(labels.count, values.count))

        ZStack {
            Canvas { context, canvasSize in
                let center = CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
                let maxR = min(canvasSize.width, canvasSize.height) * 0.34

                // 3 concentric calibrated rings
                for ring in 1...3 {
                    let r = maxR * CGFloat(ring) / 3.0
                    let rect = CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2)
                    let col = scheme == .dark
                        ? Color.white.opacity(ring == 3 ? 0.16 : 0.08)
                        : Color.black.opacity(ring == 3 ? 0.12 : 0.06)
                    context.stroke(
                        Path(ellipseIn: rect),
                        with: .color(col),
                        style: StrokeStyle(lineWidth: ring == 3 ? 0.9 : 0.65, dash: ring == 3 ? [] : [2.5, 3])
                    )
                }

                // Radial axes
                var poly = Path()
                var nodePoints: [(CGPoint, Bool)] = []

                for i in 0..<count {
                    let ang = (-90.0 + Double(i) * (360.0 / Double(count))) * .pi / 180.0
                    let endPt = CGPoint(x: center.x + CGFloat(cos(ang)) * maxR,
                                        y: center.y + CGFloat(sin(ang)) * maxR)
                    var axis = Path()
                    axis.move(to: center)
                    axis.addLine(to: endPt)
                    context.stroke(
                        axis,
                        with: .color(scheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.07)),
                        style: StrokeStyle(lineWidth: 0.7)
                    )

                    let v = min(1.0, max(0.22, values[i]))
                    let pt = CGPoint(x: center.x + CGFloat(cos(ang)) * maxR * CGFloat(v),
                                     y: center.y + CGFloat(sin(ang)) * maxR * CGFloat(v))
                    let isOut = i < outlierFlags.count ? outlierFlags[i] : false
                    nodePoints.append((pt, isOut))
                    if i == 0 { poly.move(to: pt) } else { poly.addLine(to: pt) }
                }
                poly.closeSubpath()

                // Translucent sapphire optical fill + crisp rim
                context.fill(poly, with: .color(accent.opacity(scheme == .dark ? 0.22 : 0.14)))
                context.stroke(poly, with: .color(accent), style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))

                // Specular vertex beads
                for (pt, isOut) in nodePoints {
                    let c = isOut ? GlacierTheme.heartRed : (scheme == .dark ? GlacierTheme.opticalCyan : accent)
                    context.fill(Path(ellipseIn: CGRect(x: pt.x - 5.5, y: pt.y - 5.5, width: 11, height: 11)), with: .color(c.opacity(0.24)))
                    context.fill(Path(ellipseIn: CGRect(x: pt.x - 2.8, y: pt.y - 2.8, width: 5.6, height: 5.6)), with: .color(c))
                    context.fill(Path(ellipseIn: CGRect(x: pt.x - 1.1, y: pt.y - 1.1, width: 2.2, height: 2.2)), with: .color(.white))
                }
            }

            // Crisp axis labels positioned around perimeter
            GeometryReader { geo in
                let center = CGPoint(x: geo.size.width / 2, y: geo.size.height / 2)
                let labelR = min(geo.size.width, geo.size.height) * 0.445
                ForEach(0..<count, id: \.self) { i in
                    let ang = (-90.0 + Double(i) * (360.0 / Double(count))) * .pi / 180.0
                    let isOut = i < outlierFlags.count ? outlierFlags[i] : false
                    Text(labels[i])
                        .font(.system(size: 10, weight: isOut ? .semibold : .medium))
                        .foregroundColor(isOut ? GlacierTheme.heartRed : .secondary)
                        .position(
                            x: center.x + CGFloat(cos(ang)) * labelR,
                            y: center.y + CGFloat(sin(ang)) * labelR
                        )
                }
            }
        }
        .frame(height: size)
    }
}

// MARK: - 8. Horological Section Tag

struct HorologicalLabel: View {
    let text: String
    var accent: Color = .secondary

    var body: some View {
        Text(text)
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .tracking(1.2)
            .foregroundColor(accent)
    }
}
