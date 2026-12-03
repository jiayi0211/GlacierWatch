import SwiftUI

@main
struct GlacierWatchApp: App {
    @StateObject private var appState = AppState()

    var body: some Scene {
        WindowGroup {
            MainContainerView()
                .environmentObject(appState)
                .preferredColorScheme(colorSchemeOverride)
        }
    }

    private var colorSchemeOverride: ColorScheme? {
        guard let dark = appState.forceDarkMode else { return nil }
        return dark ? .dark : .light
    }
}
