import SwiftUI

@main
struct ScrollShotApp: App {
    @StateObject private var controller = CaptureController()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(controller)
        }
    }
}
