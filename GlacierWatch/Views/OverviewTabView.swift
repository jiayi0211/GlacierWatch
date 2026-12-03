import SwiftUI

struct OverviewTabView: View {
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject private var app: AppState

    var body: some View {
        let night = app.activeSleepNight
        let stress = app.dailySnapshot.stress

        ScrollView(showsIndicators: false) {
            VStack(spacing: 13) {
                headerRow

                // Hero Redmi Watch 2 Centerpiece with Flanking Telemetry
                HStack(alignment: .center, spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 1) {
                            Text("\(app.dailySnapshot.batteryPercent)")
                                .font(.system(size: 32, weight: .heavy, design: .rounded))
                            Text("%")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.secondary)
                        }
                        Text("手表电量")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(.secondary)

                        VStack(alignment: .leading, spacing: 1) {
                            Text("预计续航").font(.system(size: 10)).foregroundColor(.secondary)
                            Text("约 \(app.dailySnapshot.estimatedDaysRemaining) 天").font(.system(size: 13, weight: .bold))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(GlacierTheme.cardFill(scheme)))
                        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).stroke(GlacierTheme.cardBorder(scheme), lineWidth: 1))
                        .padding(.top, 10)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    WatchHardwareView(
                        style: app.selectedWatchFace,
                        batteryPercent: app.dailySnapshot.batteryPercent,
                        heartRate: app.dailySnapshot.currentHeartRate,
                        steps: app.dailySnapshot.todaySteps,
                        weatherText: "\(app.weather.currentWeather.conditionText) \(Int(app.weather.currentWeather.temperatureC.rounded()))°",
                        sleepDurationText: night.compactDuration,
                        onTap: { app.cycleWatchFace() }
                    )

                    VStack(alignment: .trailing, spacing: 2) {
                        HStack(alignment: .firstTextBaseline, spacing: 1) {
                            Text(app.dailySnapshot.shortStepsText)
                                .font(.system(size: 32, weight: .heavy, design: .rounded))
                            if app.dailySnapshot.todaySteps >= 1000 {
                                Text("k")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundColor(.secondary)
                            }
                        }
                        Text("今日步数")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundColor(.secondary)

                        VStack(alignment: .trailing, spacing: 1) {
                            Text("生命体征").font(.system(size: 10)).foregroundColor(.secondary)
                            Text("全部正常").font(.system(size: 13, weight: .bold)).foregroundColor(GlacierTheme.deepBlue)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(GlacierTheme.cardFill(scheme)))
                        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).stroke(GlacierTheme.cardBorder(scheme), lineWidth: 1))
                        .padding(.top, 10)
                    }
                    .frame(maxWidth: .infinity, alignment: .trailing)
                }

                // Dual Mini Score Cards: Sleep 90 & Stress 32 (Tap jumps straight to Apple-style deep analytics!)
                HStack(spacing: 10) {
                    Button { app.jumpToHealth(.sleep) } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("睡眠评分").font(.system(size: 11.5, weight: .bold)).foregroundColor(GlacierTheme.appleIndigo)
                                HStack(alignment: .firstTextBaseline, spacing: 3) {
                                    Text("\(night.scoreBreakdown.totalScore)").font(.system(size: 22, weight: .heavy, design: .rounded))
                                    Text(night.scoreBreakdown.gradeText).font(.system(size: 11.5, weight: .bold)).foregroundColor(.secondary)
                                }
                                Text(night.formattedDuration).font(.system(size: 10.5)).foregroundColor(.secondary)
                            }
                            Spacer()
                            ThreeSegmentScoreRingView(
                                centerNumber: "",
                                seg1Ratio: Double(night.scoreBreakdown.bedtimeScore), seg1Color: GlacierTheme.mint,
                                seg2Ratio: Double(night.scoreBreakdown.interruptionScore), seg2Color: GlacierTheme.coral,
                                seg3Ratio: Double(night.scoreBreakdown.durationScore), seg3Color: GlacierTheme.accentBlue,
                                size: 42, lineWidth: 5
                            )
                        }
                        .foregroundColor(.primary)
                        .glacierCard(cornerRadius: 22, padding: 13)
                    }
                    .buttonStyle(.plain)

                    Button { app.jumpToHealth(.stress) } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("全天压力").font(.system(size: 11.5, weight: .bold)).foregroundColor(GlacierTheme.mint)
                                HStack(alignment: .firstTextBaseline, spacing: 3) {
                                    Text("\(stress.averageStress)").font(.system(size: 22, weight: .heavy, design: .rounded))
                                    Text(stress.gradeText).font(.system(size: 11.5, weight: .bold)).foregroundColor(.secondary)
                                }
                                Text("HRV \(Int(stress.hrvSDNNMs))ms · 平稳").font(.system(size: 10.5)).foregroundColor(.secondary)
                            }
                            Spacer()
                            ThreeSegmentScoreRingView(
                                centerNumber: "",
                                seg1Ratio: Double(stress.relaxPercent), seg1Color: GlacierTheme.mint,
                                seg2Ratio: Double(stress.normalPercent), seg2Color: GlacierTheme.stageREM,
                                seg3Ratio: Double(stress.highPercent), seg3Color: GlacierTheme.coral,
                                size: 42, lineWidth: 5
                            )
                        }
                        .foregroundColor(.primary)
                        .glacierCard(cornerRadius: 22, padding: 13)
                    }
                    .buttonStyle(.plain)
                }

                // Signature Frosted Sky-Blue Main Card (Combines v2 Glass Aesthetics + Filter & HealthKit Actions)
                skyMainCard

                Spacer(minLength: 96)
            }
            .padding(.horizontal, 17)
            .padding(.top, 8)
        }
    }

    private var headerRow: some View {
        HStack {
            HStack(spacing: 7) {
                Circle()
                    .fill(app.ble.connectionPhase.isLiveConnected ? GlacierTheme.mint : GlacierTheme.accentBlue)
                    .frame(width: 8, height: 8)
                Text(app.ble.connectedDeviceName)
                    .font(.system(size: 12.5, weight: .bold))
                Text("v1.2.253")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Capsule().fill(GlacierTheme.cardFill(scheme)))
            .overlay(Capsule().stroke(GlacierTheme.cardBorder(scheme), lineWidth: 1))

            Spacer()

            HStack(spacing: 8) {
                Button { app.showPairingSheet = true } label: {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(GlacierTheme.cardFill(scheme)))
                        .overlay(Circle().stroke(GlacierTheme.cardBorder(scheme), lineWidth: 1))
                }
                .foregroundColor(.primary)

                #if ENABLE_PROTOCOL_LAB
                Button { app.showLabSheet = true } label: {
                    Image(systemName: "terminal")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(GlacierTheme.cardFill(scheme)))
                        .overlay(Circle().stroke(GlacierTheme.cardBorder(scheme), lineWidth: 1))
                }
                .foregroundColor(.primary)
                #endif
            }
        }
    }

    private var skyMainCard: some View {
        let fg = GlacierTheme.skyCardTextColor(scheme)
        let night = app.activeSleepNight

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(app.ble.connectionPhase.title)
                        .font(.system(size: 11, weight: .semibold))
                        .opacity(0.78)
                    Text("已放行 \(app.allowedAppCount) 款应用 · 短信过滤\(app.smsFilterRules.isEnabled ? "生效中" : "已暂停")")
                        .font(.system(size: 16.5, weight: .bold))
                }
                Spacer()
                Button {
                    app.syncFullHealthToHealthKit()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: app.healthKit.lastCommittedAt == nil ? "heart.fill" : "checkmark.circle.fill")
                            .font(.system(size: 11, weight: .bold))
                        Text(app.isSyncingHealthKit ? "写入中…" : (app.healthKit.lastCommittedAt == nil ? "写入健康" : "已入健康"))
                            .font(.system(size: 12, weight: .bold))
                    }
                    .foregroundColor(app.healthKit.lastCommittedAt == nil ? GlacierTheme.deepBlue : GlacierTheme.okGreen)
                    .fixedSize()
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Capsule().fill(Color.white.opacity(0.95)))
                    .shadow(color: GlacierTheme.deepBlue.opacity(0.16), radius: 8, x: 0, y: 4)
                }
                .disabled(app.isSyncingHealthKit)
            }

            // Inline 4-stage sleep composition ribbon
            GeometryReader { geo in
                let total = Double(max(1, night.totalAsleepMinutes + night.minutes(for: .awake)))
                HStack(spacing: 2) {
                    Capsule().fill(GlacierTheme.stageDeep).frame(width: geo.size.width * CGFloat(Double(night.minutes(for: .deep)) / total))
                    Capsule().fill(Color.white.opacity(0.92)).frame(width: geo.size.width * CGFloat(Double(night.minutes(for: .core)) / total))
                    Capsule().fill(GlacierTheme.stageREM).frame(width: geo.size.width * CGFloat(Double(night.minutes(for: .rem)) / total))
                    Capsule().fill(GlacierTheme.stageAwake)
                }
            }
            .frame(height: 7)

            HStack {
                subMetric(value: SleepNightSummary.formatMinutes(night.minutes(for: .deep)), label: "深度睡眠")
                Spacer()
                subMetric(value: SleepNightSummary.formatMinutes(night.minutes(for: .core)), label: "核心睡眠")
                Spacer()
                subMetric(value: SleepNightSummary.formatMinutes(night.minutes(for: .rem)), label: "快速眼动")
            }
            .padding(.vertical, 9)
            .overlay(
                VStack {
                    Divider().background(Color.white.opacity(0.42))
                    Spacer()
                    Divider().background(Color.white.opacity(0.42))
                }
            )

            // 4 Quick Controls (Find, DND, Wrist Raise, Guided Breathing)
            HStack(spacing: 8) {
                quickTile(icon: "magnifyingglass", title: "找手表", isOn: false) { app.triggerFindWatch() }
                quickTile(icon: "moon.fill", title: "勿扰", isOn: app.settings.dndEnabled) { app.toggleDND() }
                quickTile(icon: "hand.raised.fill", title: "抬腕亮屏", isOn: app.settings.wristRaiseEnabled) { app.toggleWristRaise() }
                quickTile(icon: "wind", title: "呼吸引导", isOn: false) { app.showBreathingSheet = true }
            }

            HStack {
                Text("睡眠 · 压力 · HRV · 呼吸频率 · VO2max")
                    .font(.system(size: 10.5, weight: .semibold))
                    .opacity(0.84)
                Spacer()
                Button("配置过滤 ›") {
                    withAnimation(.easeInOut(duration: 0.2)) { app.selectedTab = .control }
                }
                .font(.system(size: 11, weight: .bold))
            }
        }
        .foregroundColor(fg)
        .skyGlassCard()
    }

    private func subMetric(value: String, label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.system(size: 16.5, weight: .bold, design: .rounded))
            Text(label).font(.system(size: 10.5, weight: .medium)).opacity(0.78)
        }
    }

    private func quickTile(icon: String, title: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 16, weight: .semibold))
                Text(title).font(.system(size: 10.5, weight: .semibold)).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .foregroundColor(isOn ? GlacierTheme.deepBlue : GlacierTheme.skyCardTextColor(scheme))
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(isOn ? Color.white.opacity(0.95) : Color.white.opacity(0.28))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .stroke(Color.white.opacity(isOn ? 1.0 : 0.44), lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
    }
}
