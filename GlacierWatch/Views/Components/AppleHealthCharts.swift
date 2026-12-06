import SwiftUI

/// 苹果健康风格三段式粗圆角评分环（用于睡眠评分 90 与压力评分 32）
struct ThreeSegmentScoreRingView: View {
    let centerNumber: String
    let seg1Ratio: Double
    let seg1Color: Color
    let seg2Ratio: Double
    let seg2Color: Color
    let seg3Ratio: Double
    let seg3Color: Color
    var size: CGFloat = 112
    var lineWidth: CGFloat = 13

    var body: some View {
        let gap: Double = 0.045
        let total = max(0.01, seg1Ratio + seg2Ratio + seg3Ratio)
        let s1 = max(0.02, (seg1Ratio / total) * (1.0 - gap * 3))
        let s2 = max(0.02, (seg2Ratio / total) * (1.0 - gap * 3))
        let s3 = max(0.02, (seg3Ratio / total) * (1.0 - gap * 3))

        let start1: Double = 0.0
        let start2: Double = s1 + gap
        let start3: Double = start2 + s2 + gap

        ZStack {
            Circle()
                .stroke(Color.secondary.opacity(0.14), lineWidth: lineWidth)

            Circle()
                .trim(from: start1, to: start1 + s1)
                .stroke(seg1Color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-176))

            Circle()
                .trim(from: start2, to: start2 + s2)
                .stroke(seg2Color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-176))

            Circle()
                .trim(from: start3, to: start3 + s3)
                .stroke(seg3Color, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-176))

            if !centerNumber.isEmpty {
                Text(centerNumber)
                    .font(.system(size: size * 0.27, weight: .heavy, design: .rounded))
                    .foregroundColor(.primary)
            }
        }
        .frame(width: size, height: size)
    }
}

/// 苹果健康风格：淡蓝柔光正常区间带 + 白心圆点（用于生命体征 Vitals 与 HRV 恢复带）
struct VitalsNormalBandView: View {
    @Environment(\.colorScheme) private var scheme
    let dotOffsets: [CGFloat] // -1.0 ... 1.0 within band
    var dotColor: Color = GlacierTheme.accentBlue
    var height: CGFloat = 74

    var body: some View {
        GeometryReader { geo in
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: scheme == .dark
                                ? [dotColor.opacity(0.16), dotColor.opacity(0.05)]
                                : [dotColor.opacity(0.11), dotColor.opacity(0.04)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(GlacierTheme.hairlineBorder(scheme), lineWidth: 0.7)
                    )

                // Calibrated horizontal center reference hairline
                Rectangle()
                    .fill(scheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.08))
                    .frame(height: 0.6)

                HStack {
                    ForEach(Array(dotOffsets.enumerated()), id: \.offset) { idx, offset in
                        Spacer()
                        let isLast = idx == dotOffsets.count - 1
                        ZStack {
                            if isLast {
                                Circle()
                                    .fill(dotColor.opacity(0.24))
                                    .frame(width: 18, height: 18)
                            }
                            Circle()
                                .fill(GlacierTheme.cardFill(scheme))
                                .overlay(
                                    Circle().stroke(dotColor, lineWidth: isLast ? 2.6 : 1.8)
                                )
                                .frame(width: isLast ? 11 : 8.5, height: isLast ? 11 : 8.5)
                        }
                        .offset(y: offset * (height * 0.24))
                    }
                    Spacer()
                }
            }
        }
        .frame(height: height)
    }
}

/// 苹果健康 iOS 26 原生风格：左侧四分期文字时长 + 右侧渐变垂直光带睡眠阶段图
struct AppleSleepRibbonChartView: View {
    let night: SleepNightSummary
    @Binding var selectedSegment: SleepSegment?

    private var totalDuration: TimeInterval {
        max(60, night.wakeTime.timeIntervalSince(night.bedTime))
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()

    private func fmtTime(_ d: Date) -> String {
        Self.timeFormatter.string(from: d)
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                // Left labels aligned to 4 rows
                VStack(alignment: .leading, spacing: 0) {
                    stageLabel(.awake, minutes: night.minutes(for: .awake))
                    Spacer()
                    stageLabel(.rem, minutes: night.minutes(for: .rem))
                    Spacer()
                    stageLabel(.core, minutes: night.minutes(for: .core))
                    Spacer()
                    stageLabel(.deep, minutes: night.minutes(for: .deep))
                }
                .frame(width: 84, height: 170)

                // Right ribbon + bars canvas
                VStack(spacing: 4) {
                    GeometryReader { geo in
                        let w = geo.size.width
                        let rowY: [SleepStageKind: CGFloat] = [
                            .awake: 6,
                            .rem: 50,
                            .core: 94,
                            .deep: 138
                        ]

                        ZStack(alignment: .topLeading) {
                            // Subtle dashed row dividers
                            ForEach([40.0, 84.0, 128.0], id: \.self) { y in
                                Path { p in
                                    p.move(to: CGPoint(x: 0, y: y))
                                    p.addLine(to: CGPoint(x: w, y: y))
                                }
                                .stroke(Color.secondary.opacity(0.20), style: StrokeStyle(lineWidth: 1, dash: [2.5, 3.5]))
                            }

                            // Signature Apple vertical translucent transition ribbons
                            ForEach(0..<max(0, night.segments.count - 1), id: \.self) { idx in
                                let a = night.segments[idx]
                                let b = night.segments[idx + 1]
                                let x = CGFloat(a.end.timeIntervalSince(night.bedTime) / totalDuration) * w
                                let y1 = (rowY[a.stage] ?? 94) + 12
                                let y2 = (rowY[b.stage] ?? 94) + 12
                                Path { p in
                                    p.move(to: CGPoint(x: x, y: min(y1, y2)))
                                    p.addLine(to: CGPoint(x: x, y: max(y1, y2)))
                                }
                                .stroke(GlacierTheme.stageColor(a.stage).opacity(0.24), style: StrokeStyle(lineWidth: 4.5, lineCap: .round))
                            }

                            // Interactive stage pills
                            ForEach(night.segments) { seg in
                                let x = CGFloat(max(0, seg.start.timeIntervalSince(night.bedTime)) / totalDuration) * w
                                let segW = max(3.5, CGFloat(seg.end.timeIntervalSince(seg.start) / totalDuration) * w - 0.8)
                                let y = rowY[seg.stage] ?? 94
                                let isSelected = selectedSegment?.id == seg.id

                                RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                                    .fill(GlacierTheme.stageColor(seg.stage))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                                            .stroke(Color.white, lineWidth: isSelected ? 2 : 0)
                                    )
                                    .frame(width: segW, height: 24)
                                    .position(x: x + segW / 2, y: y + 12)
                                    .onTapGesture {
                                        withAnimation(.spring(response: 0.22, dampingFraction: 0.82)) {
                                            selectedSegment = seg
                                        }
                                    }
                            }
                        }
                    }
                    .frame(height: 170)

                    // Dotted Apple axis
                    VStack(spacing: 4) {
                        Rectangle()
                            .stroke(Color.secondary.opacity(0.32), style: StrokeStyle(lineWidth: 1.5, dash: [2, 5]))
                            .frame(height: 1)
                        HStack {
                            Text(fmtTime(night.bedTime))
                            Spacer()
                            Text(fmtTime(night.wakeTime))
                        }
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .foregroundColor(.secondary)
                    }
                }
            }

            // Interactive Inspector Strip (Quiet recessed telemetry bar)
            HStack {
                if let seg = selectedSegment {
                    Text("\(seg.timeRangeText) · \(seg.stage.chineseName) \(seg.durationMinutes) 分钟")
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                    Spacer()
                    Text("已选中")
                        .font(.caption2.weight(.medium))
                        .foregroundColor(GlacierTheme.opticalBlue)
                } else {
                    Text("轻点任意睡眠色块，查看对应起止时间与分期时长")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Spacer()
                    Text("\(night.segments.count) 段记录")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundColor(.secondary)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 7.5)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.secondary.opacity(0.08))
            )
        }
    }

    private func stageLabel(_ stage: SleepStageKind, minutes: Int) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(stage.chineseName)
                .font(.system(size: 11.5, weight: .semibold))
                .lineLimit(1)
            Text(SleepNightSummary.formatChineseMinutes(minutes))
                .font(.system(size: 10.5, weight: .medium))
                .foregroundColor(.secondary)
                .lineLimit(1)
        }
    }
}

/// 苹果健康胶囊范围区间图（复刻截图中的呼吸频率、睡眠心率、全天压力区间柱 + 最高/最低白心圆点标注）
struct RangeCapsulesChartView: View {
    let buckets: [RangeBucket]
    let minDomain: Double
    let maxDomain: Double
    let colorProvider: (Double) -> Color
    let axisStart: String
    let axisEnd: String

    private var highIndex: Int {
        buckets.indices.max(by: { buckets[$0].maxVal < buckets[$1].maxVal }) ?? 0
    }

    private var lowIndex: Int {
        buckets.indices.min(by: { buckets[$0].minVal < buckets[$1].minVal }) ?? 0
    }

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { geo in
                let w = geo.size.width
                let topPad: CGFloat = 34
                let botPad: CGFloat = 30
                let plotH = max(20, geo.size.height - topPad - botPad)
                let count = max(1, buckets.count)
                let step = count > 1 ? (w - 22) / CGFloat(count - 1) : 0
                let span = max(1.0, maxDomain - minDomain)

                ZStack(alignment: .topLeading) {
                    ForEach(Array(buckets.enumerated()), id: \.offset) { idx, b in
                        let x = 11 + CGFloat(idx) * step
                        let yTop = topPad + CGFloat(1.0 - (b.maxVal - minDomain) / span) * plotH
                        let yBot = topPad + CGFloat(1.0 - (b.minVal - minDomain) / span) * plotH
                        let capH = max(9, yBot - yTop)
                        let col = colorProvider(b.maxVal)

                        Capsule()
                            .fill(col)
                            .frame(width: 8.5, height: capH)
                            .position(x: x, y: yTop + capH / 2)

                        if idx == highIndex {
                            Circle()
                                .fill(Color.white)
                                .overlay(Circle().stroke(col, lineWidth: 2.2))
                                .frame(width: 7, height: 7)
                                .position(x: x, y: yTop + 4)

                            VStack(spacing: 0) {
                                Text("最高").font(.system(size: 9.5, weight: .bold))
                                Text("\(Int(b.maxVal.rounded()))").font(.system(size: 14, weight: .heavy, design: .rounded))
                            }
                            .foregroundColor(col)
                            .position(x: min(max(x, 22), w - 22), y: max(14, yTop - 16))
                        }

                        if idx == lowIndex {
                            Circle()
                                .fill(Color.white)
                                .overlay(Circle().stroke(col, lineWidth: 2.2))
                                .frame(width: 7, height: 7)
                                .position(x: x, y: yTop + capH - 4)

                            VStack(spacing: 0) {
                                Text("最低").font(.system(size: 9.5, weight: .bold))
                                Text("\(Int(b.minVal.rounded()))").font(.system(size: 14, weight: .heavy, design: .rounded))
                            }
                            .foregroundColor(col)
                            .position(x: min(max(x, 22), w - 22), y: min(geo.size.height - 13, yTop + capH + 17))
                        }
                    }
                }
            }
            .frame(height: 136)

            VStack(spacing: 4) {
                Rectangle()
                    .stroke(Color.secondary.opacity(0.30), style: StrokeStyle(lineWidth: 1.5, dash: [2, 5]))
                    .frame(height: 1)
                HStack {
                    Text(axisStart)
                    Spacer()
                    Text(axisEnd)
                }
                .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                .foregroundColor(.secondary)
            }
        }
    }
}

/// 就寝规律 13 天柱状图 + 青绿平均基准线（复刻截图 3/4）
struct BedtimeConsistencyChartView: View {
    let hours: [Double]

    var body: some View {
        GeometryReader { geo in
            let maxH = max(8.5, hours.max() ?? 8.5)
            ZStack(alignment: .bottom) {
                HStack(alignment: .bottom, spacing: 8) {
                    ForEach(Array(hours.enumerated()), id: \.offset) { idx, val in
                        let ratio = max(0, val / maxH)
                        let isLast = idx == hours.count - 1
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(isLast ? GlacierTheme.appleIndigo : Color.secondary.opacity(0.28))
                            .frame(maxWidth: .infinity)
                            .frame(height: val > 0 ? max(8, geo.size.height * CGFloat(ratio)) : 0)
                    }
                }
                Capsule()
                    .fill(GlacierTheme.mint)
                    .frame(height: 3)
                    .offset(y: -geo.size.height * 0.68)
            }
        }
        .frame(height: 86)
    }
}

/// 过去 7 天平均睡眠柱状图 + 蓝紫平均线（复刻截图 5）
struct WeeklySleepChartView: View {
    let bars: [WeeklySleepBar]

    var body: some View {
        GeometryReader { geo in
            let maxH = max(8.8, bars.map(\.hours).max() ?? 8.8)
            let avgH = bars.isEmpty ? 6.8 : (bars.map(\.hours).reduce(0, +) / Double(bars.count))
            let plotH = geo.size.height - 18
            ZStack(alignment: .top) {
                HStack(alignment: .bottom, spacing: 8) {
                    ForEach(bars) { bar in
                        VStack(spacing: 4) {
                            Spacer(minLength: 0)
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(Color.secondary.opacity(0.28))
                                .frame(height: max(10, plotH * CGFloat(bar.hours / maxH)))
                            Text(bar.weekdayLabel)
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundColor(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                Capsule()
                    .fill(GlacierTheme.appleIndigo)
                    .frame(height: 3)
                    .offset(y: max(0, plotH * CGFloat(1.0 - avgH / maxH)))
            }
        }
        .frame(height: 98)
    }
}

/// 活力三环微缩图（活动 / 锻炼 / 有效站立）
struct VitalityRingsMiniView: View {
    let moveProgress: Double
    let stepProgress: Double
    let standProgress: Double

    var body: some View {
        ZStack {
            ring(progress: moveProgress, color: GlacierTheme.heartRed, size: 42)
            ring(progress: stepProgress, color: GlacierTheme.okGreen, size: 30)
            ring(progress: standProgress, color: GlacierTheme.stageREM, size: 18)
        }
        .frame(width: 44, height: 44)
    }

    private func ring(progress: Double, color: Color, size: CGFloat) -> some View {
        ZStack {
            Circle().stroke(color.opacity(0.18), lineWidth: 3.6)
            Circle()
                .trim(from: 0, to: min(1.0, max(0.05, progress)))
                .stroke(color, style: StrokeStyle(lineWidth: 3.6, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
        .frame(width: size, height: size)
    }
}

/// Garmin 风格 0-100 身体电量充放电曲线（夜间充电峰值 + 白天随压力与活动消耗）
struct BodyBatteryCurveChartView: View {
    let points: [Int]

    var body: some View {
        VStack(spacing: 5) {
            GeometryReader { geo in
                let w = geo.size.width
                let h = geo.size.height
                let count = max(2, points.count)

                ZStack(alignment: .topLeading) {
                    // 水平虚线参考网格 (25 / 50 / 75)
                    ForEach([0.25, 0.5, 0.75], id: \.self) { ratio in
                        Path { p in
                            let y = h * CGFloat(1.0 - ratio)
                            p.move(to: CGPoint(x: 0, y: y))
                            p.addLine(to: CGPoint(x: w, y: y))
                        }
                        .stroke(Color.secondary.opacity(0.16), style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
                    }

                    // 渐变填充区域
                    Path { path in
                        for (idx, val) in points.enumerated() {
                            let x = w * CGFloat(idx) / CGFloat(count - 1)
                            let y = h * CGFloat(1.0 - Double(min(100, max(0, val))) / 100.0)
                            if idx == 0 {
                                path.move(to: CGPoint(x: x, y: h))
                                path.addLine(to: CGPoint(x: x, y: y))
                            } else {
                                path.addLine(to: CGPoint(x: x, y: y))
                            }
                        }
                        path.addLine(to: CGPoint(x: w, y: h))
                        path.closeSubpath()
                    }
                    .fill(
                        LinearGradient(
                            colors: [GlacierTheme.accentBlue.opacity(0.32), GlacierTheme.mint.opacity(0.04)],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )

                    // 主折线
                    Path { path in
                        for (idx, val) in points.enumerated() {
                            let x = w * CGFloat(idx) / CGFloat(count - 1)
                            let y = h * CGFloat(1.0 - Double(min(100, max(0, val))) / 100.0)
                            if idx == 0 { path.move(to: CGPoint(x: x, y: y)) }
                            else { path.addLine(to: CGPoint(x: x, y: y)) }
                        }
                    }
                    .stroke(
                        LinearGradient(
                            colors: [GlacierTheme.mint, GlacierTheme.accentBlue, GlacierTheme.appleIndigo],
                            startPoint: .leading,
                            endPoint: .trailing
                        ),
                        style: StrokeStyle(lineWidth: 2.8, lineCap: .round, lineJoin: .round)
                    )

                    // 终点白心圆点
                    if let last = points.last {
                        let y = h * CGFloat(1.0 - Double(min(100, max(0, last))) / 100.0)
                        Circle()
                            .fill(Color.white)
                            .overlay(Circle().stroke(GlacierTheme.deepBlue, lineWidth: 2.5))
                            .frame(width: 9, height: 9)
                            .position(x: w - 4, y: min(h - 5, max(5, y)))
                    }
                }
            }
            .frame(height: 88)

            HStack {
                Text("00:00 睡眠充电")
                Spacer()
                Text("早晨峰值")
                Spacer()
                Text("现在")
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundColor(.secondary)
        }
    }
}

/// watchOS 26 风格 7 日急性训练负荷柱状图 vs 28 日慢性体能基准带
struct TrainingLoadACWRChartView: View {
    let dailyLoads: [Double]
    let chronicBaseline: Double

    private let labels = ["前6", "前5", "前4", "前3", "前2", "昨", "今"]

    var body: some View {
        GeometryReader { geo in
            let maxVal = max(chronicBaseline * 1.45, (dailyLoads.max() ?? 60) * 1.15, 40)
            let plotH = max(24, geo.size.height - 18)
            let baseY = plotH * CGFloat(1.0 - min(1.0, chronicBaseline / maxVal))
            let bandTop = plotH * CGFloat(1.0 - min(1.0, (chronicBaseline * 1.25) / maxVal))
            let bandBot = plotH * CGFloat(1.0 - min(1.0, (chronicBaseline * 0.80) / maxVal))

            ZStack(alignment: .topLeading) {
                // 28 日最佳适应窗口带 (0.80x ~ 1.25x)
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(GlacierTheme.mint.opacity(0.13))
                    .frame(height: max(8, bandBot - bandTop))
                    .offset(y: bandTop)

                // 28 日慢性基线虚线
                Path { p in
                    p.move(to: CGPoint(x: 0, y: baseY))
                    p.addLine(to: CGPoint(x: geo.size.width, y: baseY))
                }
                .stroke(GlacierTheme.mint, style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))

                // 7 日急性负荷柱图
                HStack(alignment: .bottom, spacing: 8) {
                    ForEach(Array(dailyLoads.enumerated()), id: \.offset) { idx, val in
                        let isToday = idx == dailyLoads.count - 1
                        VStack(spacing: 4) {
                            Spacer(minLength: 0)
                            RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                                .fill(isToday ? GlacierTheme.accentBlue : GlacierTheme.appleIndigo.opacity(0.45))
                                .frame(height: max(8, plotH * CGFloat(val / maxVal)))
                            Text(idx < labels.count ? labels[idx] : "")
                                .font(.system(size: 10, weight: isToday ? .bold : .medium))
                                .foregroundColor(isToday ? .primary : .secondary)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
        }
        .frame(height: 104)
    }
}
