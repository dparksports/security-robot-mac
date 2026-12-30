import AppKit
import AVKit
import SwiftUI
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Warm the media frameworks before anything materializes: the
        // v1.9.0 crash was the Swift runtime failing to resolve an
        // _AVKit_SwiftUI class's superclass because AVKit itself wasn't
        // loaded. Referencing its ObjC classes links + loads AVKit at
        // launch (see PlayerContainerView for the durable fix).
        _ = AVPlayerView.self
        _ = AVPlayer.self

        // Show alarm notifications as banners even while the app is in the
        // foreground (the alarm banner is visible, but the user may be on
        // another display or the screen may be locked).
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }

        // Auto-install or upgrade the bundled menu-bar helper whenever this
        // app launches with a new version (stops old version, replaces binary,
        // restarts LaunchAgent).
        MenuBarInstaller.syncIfNeeded()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Finalize + sign the last segment and close the manifest even on
        // quit-while-armed. A hard crash leaves the last segment unsigned —
        // the verifier flags that by design.
        CapturePipeline.shared.finishEverythingSync()
    }
}

@main
struct SecurityRobotMacApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    init() {
        // Start observing sleep/wake before any view materializes so armed
        // sessions are cushioned even if the Status tab is never opened,
        // and allowlist the configured push host through the armed network
        // gate (Settings keeps this in sync on edits).
        SleepInterruptionMonitor.shared.applyGateAllowlist()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .frame(minWidth: 1040, minHeight: 660)
        }
    }
}
