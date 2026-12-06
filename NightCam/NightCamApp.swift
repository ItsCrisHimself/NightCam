import SwiftUI

@main
struct NightCamApp: App {
    @UIApplicationDelegateAdaptor(NightCamAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup {
            CameraView()
                .preferredColorScheme(.dark)
        }
    }
}

