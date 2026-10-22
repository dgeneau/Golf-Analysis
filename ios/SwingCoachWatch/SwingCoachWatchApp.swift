import SwiftUI
import HealthKit
import WatchKit

@main
struct SwingCoachWatchApp: App {
    @WKApplicationDelegateAdaptor(WatchAppDelegate.self) private var appDelegate
    @ObservedObject private var motion = WatchMotionManager.shared

    var body: some Scene {
        WindowGroup {
            WatchContentView()
                .environmentObject(motion)
        }
    }
}

/// The phone's "Apple Watch" sensor choice calls HKHealthStore.startWatchApp,
/// which launches this app and hands it a workout configuration here.
final class WatchAppDelegate: NSObject, WKApplicationDelegate {
    func handle(_ workoutConfiguration: HKWorkoutConfiguration) {
        DispatchQueue.main.async { WatchMotionManager.shared.start() }
    }
}
