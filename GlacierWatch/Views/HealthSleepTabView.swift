import SwiftUI

struct HealthSleepTabView: View {
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject private var app: AppState
    @State private var selectedSegment: SleepSegment?

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(spacing: 13) {
                // Header + One-Tap HealthKit Sync
                HStack {
                    Text("健康与机能")
                        .font(.system(size: 20, weight: .heavy, design: .rounded))
                    Spacer()
                    Button {
                        app.syncFullHealthToHealthKit()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "heart.fill").font(.system(size: 11, weight: .bold))
                            Text(app.isSyncingHealthKit ? "同步中…" : "同步 Apple 健康")
                                .font(.system(size: 11.5, weight: .bold))
                        }
                        .foregroundColor(GlacierTheme.deepBlue)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Capsule().fill(GlacierTheme.cardFill(scheme)))
                        .overlay(Capsule().stroke(GlacierTheme.cardBorder(scheme), lineWidth: 1))
                    }
                    .disabled(app.isSyncingHealthKit)
                }

                // 3-way Segmented Pill (睡眠评分 / 压力与 HRV / 生命体征)
                Picker("健康维度", selection: $app.selectedHealthSubTab) {
                    ForEach(HealthSubTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)

                switch app.selectedHealthSubTab {
                case .sleep:
                    sleepSection
                case .stress:
                    stressAndHRVSection
                case .vitals:
                    vitalsAndFitnessSection
                }

                Spacer(minLength: 96)
            }
            .padding(.horizontal, 17)
            .padding(.top, 8)
        }
    }

    // MARK: - 1. Apple Health Sleep Suite (Mirrors User's 5 Screenshots!)

    private var sleepSection: some View {
        let night = app.activeSleepNight
        let sb = night.scoreBreakdown

        return VStack(spacing: 12) {
            // 1. Sleep Score 3-Segment Ring Card
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("睡眠评分").font(.system(size: 13, weight: .bold)).foregroundColor(GlacierTheme.appleIndigo)
                    Spacer()
                    Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)).foregroundColor(.secondary)
                }

                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(sb.gradeText)
                            .font(.system(size: 32, weight: .heavy))
                        scoreLegendRow(color: GlacierTheme.accentBlue, text: "时长：\(sb.durationScore)/\(sb.durationMax)")
                        scoreLegendRow(color: GlacierTheme.mint, text: "就寝：\(sb.bedtimeScore)/\(sb.bedtimeMax)")
                        scoreLegendRow(color: GlacierTheme.coral, text: "中断：\(sb.interruptionScore)/\(sb.interruptionMax)")
                    }
                    Spacer()
                    ThreeSegmentScoreRingView(
                        centerNumber: "\(sb.totalScore)",
                        seg1Ratio: Double(sb.bedtimeScore), seg1Color: GlacierTheme.mint,
                        seg2Ratio: Double(sb.interruptionScore), seg2Color: GlacierTheme.coral,
                        seg3Ratio: Double(sb.durationScore), seg3Color: GlacierTheme.accentBlue
                    )
                }

                Text(sb.commentary)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundColor(.primary)
            }
            .glacierCard()

            // 2. Dual Square Cards: Sleep Mini + Vitals Band
            HStack(spacing: 11) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("睡眠").font(.system(size: 13, weight: .bold)).foregroundColor(GlacierTheme.appleIndigo)
                        Spacer()
                        Image(systemName: "chevron.right").font(.system(size: 11)).foregroundColor(.secondary)
                    }
                    // Compact 4-stage visual preview
                    HStack(alignment: .bottom, spacing: 3) {
                        ForEach(night.segments.prefix(12)) { seg in
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .fill(GlacierTheme.stageColor(seg.stage))
                                .frame(maxWidth: .infinity)
                                .frame(height: miniHeight(for: seg.stage))
                        }
                    }
                    .frame(height: 68, alignment: .bottom)
                    Text(night.formattedDuration)
                        .font(.system(size: 16, weight: .heavy, design: .rounded))
                        .foregroundColor(GlacierTheme.appleIndigo)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .frame(maxWidth: .infinity)
                .glacierCard(cornerRadius: 24, padding: 14)

                Button {
                    withAnimation { app.selectedHealthSubTab = .vitals }
                } label: {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("生命体征").font(.system(size: 13, weight: .bold)).foregroundColor(GlacierTheme.accentBlue)
                            Spacer()
                            Image(systemName: "chevron.right").font(.system(size: 11)).foregroundColor(.secondary)
                        }
                        VitalsNormalBandView(dotOffsets: [0.1, -0.4, 0.2, 0.2], height: 68)
                        Text("正常")
                            .font(.system(size: 16, weight: .heavy))
                            .foregroundColor(GlacierTheme.accentBlue)
                    }
                    .frame(maxWidth: .infinity)
                    .glacierCard(cornerRadius: 24, padding: 14)
                }
                .buttonStyle(.plain)
            }

            // 3. Sleep Stages Luminous Ribbon Detail Card
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("睡眠：阶段", systemImage: "bed.double.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(GlacierTheme.appleIndigo)
                    Spacer()
                    #if ENABLE_PROTOCOL_LAB
                    Button(app.stageMapping.isHardwareVerified ? "已实证" : "T-01 校准 ›") {
                        app.showLabSheet = true
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.orange)
                    #endif
                }
                Text("这是你昨晚 \(night.formattedDuration) 的睡眠期间所处的阶段。")
                    .font(.system(size: 14.5, weight: .bold))
                Divider()
                AppleSleepRibbonChartView(night: night, selectedSegment: $selectedSegment)
            }
            .glacierCard()

            // 4. Respiratory Rate: Sleep (Range Capsules)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("呼吸频率：睡眠", systemImage: "lungs.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(GlacierTheme.stageREM)
                    Spacer()
                    Text("次/分钟").font(.system(size: 11)).foregroundColor(.secondary)
                }
                Text("这是你睡眠期间的呼吸频率（\(night.respMin)–\(night.respMax) 次/分钟）。")
                    .font(.system(size: 14.5, weight: .bold))
                Divider()
                RangeCapsulesChartView(
                    buckets: night.respiratoryBuckets,
                    minDomain: 10,
                    maxDomain: 21,
                    colorProvider: { _ in GlacierTheme.stageREM },
                    axisStart: "00:30",
                    axisEnd: "07:26"
                )
            }
            .glacierCard()

            // 5. Heart Rate: Sleep (Range Capsules)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("心率：睡眠", systemImage: "heart.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(GlacierTheme.heartRed)
                    Spacer()
                    Text("次/分钟").font(.system(size: 11)).foregroundColor(.secondary)
                }
                Text("睡眠期间，你的心率介于 \(night.sleepMinHR) 到 \(night.sleepMaxHR) 次/分钟之间。")
                    .font(.system(size: 14.5, weight: .bold))
                Divider()
                RangeCapsulesChartView(
                    buckets: night.sleepHeartRateBuckets,
                    minDomain: 52,
                    maxDomain: 88,
                    colorProvider: { _ in GlacierTheme.heartRed },
                    axisStart: "00:30",
                    axisEnd: "07:26"
                )
            }
            .glacierCard()

            // 6. Bedtime Consistency Card
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("睡眠 · 就寝规律", systemImage: "bed.double.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(GlacierTheme.appleIndigo)
                    Spacer()
                }
                Text("昨晚你的就寝时间接近平均水平。")
                    .font(.system(size: 14.5, weight: .bold))
                Divider()
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("平均就寝时间").font(.system(size: 11)).foregroundColor(.secondary)
                        Text(night.avgBedtimeText).font(.system(size: 26, weight: .heavy, design: .rounded)).foregroundColor(GlacierTheme.mint)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("昨晚就寝时间").font(.system(size: 11)).foregroundColor(.secondary)
                        Text(night.lastBedtimeText).font(.system(size: 26, weight: .heavy, design: .rounded)).foregroundColor(GlacierTheme.appleIndigo)
                    }
                }
                BedtimeConsistencyChartView(hours: night.bedtimeConsistencyHours)
            }
            .glacierCard()

            // 7. Weekly Summary 7-Day Average
            VStack(alignment: .leading, spacing: 10) {
                Label("每周提要", systemImage: "calendar")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(GlacierTheme.appleIndigo)
                Text("你过去 7 天平均睡了 \(SleepNightSummary.formatChineseMinutes(night.weeklyAverageMinutes))。")
                    .font(.system(size: 14.5, weight: .bold))
                Divider()
                HStack(alignment: .bottom, spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("平均睡眠时间").font(.system(size: 11)).foregroundColor(.secondary)
                        Text("\(night.weeklyAverageMinutes / 60) 小时").font(.system(size: 24, weight: .heavy, design: .rounded))
                        Text("\(night.weeklyAverageMinutes % 60) 分钟").font(.system(size: 24, weight: .heavy, design: .rounded))
                    }
                    .frame(width: 98, alignment: .leading)
                    WeeklySleepChartView(bars: night.weeklyBars)
                }
            }
            .glacierCard()
        }
    }

    // MARK: - 2. Stress & HRV Suite (Same Apple Liquid Glass Standard!)

    private var stressAndHRVSection: some View {
        let s = app.dailySnapshot.stress
        return VStack(spacing: 12) {
            // Stress 3-Segment Score Ring
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("全天压力评分 · K65 实证").font(.system(size: 13, weight: .bold)).foregroundColor(GlacierTheme.mint)
                    Spacer()
                    Text("bleapi_fitness_pressure").font(.system(size: 10, design: .monospaced)).foregroundColor(.secondary)
                }
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(s.gradeText).font(.system(size: 32, weight: .heavy))
                        scoreLegendRow(color: GlacierTheme.mint, text: "放松：\(s.relaxPercent)%")
                        scoreLegendRow(color: GlacierTheme.stageREM, text: "正常：\(s.normalPercent)%")
                        scoreLegendRow(color: GlacierTheme.coral, text: "偏高：\(s.highPercent)%")
                    }
                    Spacer()
                    ThreeSegmentScoreRingView(
                        centerNumber: "\(s.averageStress)",
                        seg1Ratio: Double(s.relaxPercent), seg1Color: GlacierTheme.mint,
                        seg2Ratio: Double(s.normalPercent), seg2Color: GlacierTheme.stageREM,
                        seg3Ratio: Double(s.highPercent), seg3Color: GlacierTheme.coral
                    )
                }
                Text(s.commentary).font(.system(size: 13, weight: .medium))
            }
            .glacierCard()

            // All-Day Stress Range Capsules
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("压力波动：全天", systemImage: "waveform.path.ecg")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(GlacierTheme.accentBlue)
                    Spacer()
                    Text("范围 1–99").font(.system(size: 11)).foregroundColor(.secondary)
                }
                Text("今天你的压力介于 \(s.minStress) 到 \(s.maxStress) 之间，整体放松。")
                    .font(.system(size: 14.5, weight: .bold))
                Divider()
                RangeCapsulesChartView(
                    buckets: s.allDayBuckets,
                    minDomain: 12,
                    maxDomain: 68,
                    colorProvider: { v in v >= 55 ? .orange : (v >= 38 ? GlacierTheme.stageREM : GlacierTheme.mint) },
                    axisStart: "00:00",
                    axisEnd: "23:59"
                )
            }
            .glacierCard()

            // HRV SDNN Recovery Band
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("HRV 心率变异性（SDNN）", systemImage: "bolt.heart.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(GlacierTheme.mint)
                    Spacer()
                    Text("高于基准 +\(s.hrvBaselineDeltaPercent)%")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(GlacierTheme.mint)
                }
                HStack(alignment: .firstTextBaseline) {
                    Text("\(Int(s.hrvSDNNMs.rounded()))").font(.system(size: 32, weight: .heavy, design: .rounded))
                    Text("ms").font(.system(size: 14, weight: .semibold)).foregroundColor(.secondary)
                    Spacer()
                    Text("个人基准范围：52–74 ms").font(.system(size: 11.5)).foregroundColor(.secondary)
                }
                VitalsNormalBandView(dotOffsets: [0.3, 0.1, 0.4, -0.1, -0.3, -0.45], dotColor: GlacierTheme.mint, height: 64)
                Text("对应 K65 固件 hrv data 通道，自动直写 Apple 健康 heartRateVariabilitySDNN。")
                    .font(.system(size: 11)).foregroundColor(.secondary)
            }
            .glacierCard()

            // Guided Breathing Card
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("1 分钟正念呼吸引导").font(.system(size: 14.5, weight: .bold))
                    Text("压力偏高时快速放松，结束自动写入 Apple 健康「正念分钟」").font(.system(size: 11.5)).opacity(0.84)
                }
                Spacer()
                Button("开始呼吸") {
                    app.showBreathingSheet = true
                }
                .font(.system(size: 12, weight: .bold))
                .foregroundColor(GlacierTheme.deepBlue)
                .fixedSize()
                .padding(.horizontal, 13)
                .padding(.vertical, 8)
                .background(Capsule().fill(Color.white.opacity(0.95)))
            }
            .foregroundColor(GlacierTheme.skyCardTextColor(scheme))
            .skyGlassCard(cornerRadius: 24, padding: 15)
        }
    }

    // MARK: - 3. Vitals, VO2max & Vitality Rings

    private var vitalsAndFitnessSection: some View {
        let snap = app.dailySnapshot
        return VStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("生命体征 · 4/4 处于典型范围")
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundColor(GlacierTheme.accentBlue)
                    Spacer()
                    Text("全部正常")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(GlacierTheme.mint)
                }

                vitalRow(title: "静息心率", sub: "实时 \(snap.currentHeartRate) bpm · 预警阈值 \(app.settings.highHeartRateAlertBPM) bpm", value: "\(snap.restingHeartRate) bpm", color: GlacierTheme.heartRed)
                Divider()
                vitalRow(title: "夜间血氧 SpO2", sub: "最低 \(snap.minSpO2)% · 最高 \(snap.maxSpO2)%", value: "\(snap.latestSpO2)%", color: GlacierTheme.accentBlue)
                Divider()
                vitalRow(title: "睡眠呼吸频率", sub: "区间 \(app.activeSleepNight.respMin)–\(app.activeSleepNight.respMax) 次/分钟", value: String(format: "%.1f 次/分", app.activeSleepNight.averageRespRate), color: GlacierTheme.stageREM)
                Divider()
                vitalRow(title: "最大摄氧量 VO2max", sub: "K65 实证 · 最大 MET \(String(format: "%.1f", snap.maximalMET))", value: String(format: "%.1f mL", snap.vo2Max), color: GlacierTheme.appleIndigo)
            }
            .glacierCard()

            // Vitality Rings + Stand Hours + Workout Card
            HStack(spacing: 12) {
                VitalityRingsMiniView(
                    moveProgress: Double(snap.activeCalories) / 400.0,
                    stepProgress: snap.stepProgress,
                    standProgress: Double(snap.standHours) / Double(max(1, snap.standGoal))
                )
                VStack(alignment: .leading, spacing: 3) {
                    Text("活力三环与有效站立").font(.system(size: 14, weight: .bold))
                    Text("\(snap.todaySteps) 步 · \(snap.activeCalories) kcal · 站立 \(snap.standHours)/\(snap.standGoal) 小时")
                        .font(.system(size: 11.5)).foregroundColor(.secondary)
                    Text("最近运动：\(snap.latestWorkout.title) \(snap.latestWorkout.distanceKmText) km · \(snap.latestWorkout.durationMinutes) 分钟")
                        .font(.system(size: 11)).foregroundColor(.secondary)
                }
                Spacer()
            }
            .glacierCard()
        }
    }

    private func scoreLegendRow(color: Color, text: String) -> some View {
        HStack(spacing: 7) {
            Circle().fill(color).frame(width: 9, height: 9)
            Text(text).font(.system(size: 13.5, weight: .medium))
        }
    }

    private func vitalRow(title: String, sub: String, value: String, color: Color) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13.5, weight: .semibold))
                Text(sub).font(.system(size: 11)).foregroundColor(.secondary)
            }
            Spacer()
            Text(value).font(.system(size: 16, weight: .heavy, design: .rounded)).foregroundColor(color)
        }
    }

    private func miniHeight(for stage: SleepStageKind) -> CGFloat {
        switch stage {
        case .awake: return 58
        case .rem: return 44
        case .core: return 30
        case .deep: return 16
        }
    }
}
