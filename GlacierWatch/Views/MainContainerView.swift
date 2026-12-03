import SwiftUI

struct MainContainerView: View {
    @Environment(\.colorScheme) private var scheme
    @EnvironmentObject private var app: AppState

    var body: some View {
        ZStack(alignment: .bottom) {
            GlacierTheme.pageBackground(scheme)

            Group {
                switch app.selectedTab {
                case .overview:
                    OverviewTabView()
                case .health:
                    HealthSleepTabView()
                case .control:
                    ControlWatchfaceTabView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Soft Bottom Fade Mask behind Liquid Glass Dock
            LinearGradient(
                colors: [
                    Color.clear,
                    (scheme == .dark ? Color(red: 0.035, green: 0.051, blue: 0.094) : Color(red: 0.945, green: 0.957, blue: 0.984)).opacity(0.94)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 98)
            .allowsHitTesting(false)
            .ignoresSafeArea(edges: .bottom)

            floatingDock
                .padding(.horizontal, 16)
                .padding(.bottom, 10)

            // Floating Toast
            if let message = app.toastMessage {
                VStack {
                    HStack(spacing: 8) {
                        Image(systemName: app.toastIcon)
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(GlacierTheme.stageREM)
                        Text(message)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundColor(.white)
                            .lineLimit(2)
                    }
                    .padding(.horizontal, 15)
                    .padding(.vertical, 10)
                    .background(
                        Capsule()
                            .fill(Color(red: 0.067, green: 0.094, blue: 0.153).opacity(0.92))
                            .shadow(color: Color.black.opacity(0.24), radius: 14, x: 0, y: 6)
                    )
                    .padding(.top, 8)
                    Spacer()
                }
                .transition(.move(edge: .top).combined(with: .opacity))
                .zIndex(50)
            }
        }
        .animation(.spring(response: 0.30, dampingFraction: 0.85), value: app.toastMessage)
        .sheet(isPresented: $app.showPairingSheet) {
            PairingAuthSheet().environmentObject(app)
        }
        .sheet(isPresented: $app.showBreathingSheet) {
            BreathingGuideSheet().environmentObject(app)
        }
        #if ENABLE_PROTOCOL_LAB
        .sheet(isPresented: $app.showLabSheet) {
            ProtocolLabSheet().environmentObject(app)
        }
        #endif
    }

    private var floatingDock: some View {
        HStack(spacing: 10) {
            HStack(spacing: 4) {
                ForEach(MainTab.allCases) { tab in
                    let isSelected = app.selectedTab == tab
                    Button {
                        app.haptic(.light)
                        withAnimation(.easeInOut(duration: 0.2)) {
                            app.selectedTab = tab
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: tab.systemImage)
                                .font(.system(size: 13, weight: .semibold))
                            Text(tab.title)
                                .font(.system(size: 12, weight: .bold))
                                .lineLimit(1)
                        }
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .foregroundColor(isSelected ? GlacierTheme.deepBlue : .secondary)
                        .background(
                            Capsule()
                                .fill(isSelected ? GlacierTheme.accentBlue.opacity(scheme == .dark ? 0.24 : 0.14) : Color.clear)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(5)
            .background(
                Capsule()
                    .fill(scheme == .dark ? Color(red: 0.086, green: 0.122, blue: 0.196).opacity(0.90) : Color.white.opacity(0.88))
                    .overlay(Capsule().stroke(Color.white.opacity(scheme == .dark ? 0.16 : 0.96), lineWidth: 1.2))
                    .shadow(color: Color.black.opacity(scheme == .dark ? 0.44 : 0.11), radius: 18, x: 0, y: 8)
            )

            Button {
                app.performFullSync()
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(.primary)
                    .rotationEffect(.degrees(app.isSyncingBLE ? 360 : 0))
                    .animation(
                        app.isSyncingBLE ? .linear(duration: 0.85).repeatForever(autoreverses: false) : .default,
                        value: app.isSyncingBLE
                    )
                    .frame(width: 54, height: 54)
                    .background(
                        Circle()
                            .fill(scheme == .dark ? Color(red: 0.086, green: 0.122, blue: 0.196).opacity(0.92) : Color.white.opacity(0.90))
                            .overlay(Circle().stroke(Color.white.opacity(scheme == .dark ? 0.16 : 0.96), lineWidth: 1.2))
                            .shadow(color: Color.black.opacity(scheme == .dark ? 0.44 : 0.11), radius: 18, x: 0, y: 8)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("立即蓝牙同步")
        }
    }
}
