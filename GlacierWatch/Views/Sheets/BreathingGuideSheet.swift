import SwiftUI

struct BreathingGuideSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var app: AppState

    @State private var isInhaling: Bool = true
    @State private var elapsedSeconds: Int = 0
    @State private var timer: Timer?

    var body: some View {
        NavigationView {
            VStack(spacing: 24) {
                Spacer()

                ZStack {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [GlacierTheme.mint.opacity(0.45), GlacierTheme.accentBlue.opacity(0.16), .clear],
                                center: .center,
                                startRadius: 10,
                                endRadius: 120
                            )
                        )
                        .frame(width: 220, height: 220)
                        .scaleEffect(isInhaling ? 1.18 : 0.82)

                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [GlacierTheme.mint, GlacierTheme.accentBlue],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 132, height: 132)
                        .scaleEffect(isInhaling ? 1.18 : 0.84)
                        .shadow(color: GlacierTheme.accentBlue.opacity(0.35), radius: 22, x: 0, y: 10)

                    VStack(spacing: 4) {
                        Text(isInhaling ? "慢吸气" : "缓呼气")
                            .font(.system(size: 20, weight: .bold))
                            .foregroundColor(.white)
                        Text("\(elapsedSeconds)s")
                            .font(.system(size: 13, weight: .semibold, design: .rounded))
                            .foregroundColor(.white.opacity(0.86))
                    }
                }
                .animation(.easeInOut(duration: 4.0), value: isInhaling)

                VStack(spacing: 6) {
                    Text("4 秒深吸 · 4 秒缓呼")
                        .font(.system(size: 15, weight: .bold))
                    Text("与 Redmi Watch 2 表端呼吸训练同源，降低交感神经压力。\n完成后自动将正念分钟写入 Apple 健康。")
                        .font(.system(size: 12.5))
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                }

                Spacer()

                Button {
                    stopTimer()
                    app.commitBreathingMindfulSession(durationSeconds: TimeInterval(max(60, elapsedSeconds)))
                    dismiss()
                } label: {
                    Text("完成并写入 Apple 健康「正念分钟」")
                        .font(.system(size: 14.5, weight: .bold))
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(GlacierTheme.accentBlue))
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 16)
            }
            .navigationTitle("冰川呼吸引导")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        stopTimer()
                        dismiss()
                    }
                }
            }
            .onAppear { startTimer() }
            .onDisappear { stopTimer() }
        }
        .navigationViewStyle(.stack)
    }

    private func startTimer() {
        elapsedSeconds = 0
        isInhaling = true
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            elapsedSeconds += 1
            if elapsedSeconds % 4 == 0 {
                isInhaling.toggle()
            }
        }
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }
}
