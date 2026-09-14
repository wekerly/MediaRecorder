import SwiftUI

@main
struct MediaRecorderApp: App {
    @StateObject private var settings: AppSettings
    @StateObject private var coordinator: RecorderCoordinator

    init() {
        let settings = AppSettings()
        _settings = StateObject(wrappedValue: settings)
        _coordinator = StateObject(wrappedValue: RecorderCoordinator(settings: settings))
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(coordinator)
                .environmentObject(settings)
        }
        .windowResizability(.contentSize)
        .defaultSize(width: 480, height: 700)
    }
}
