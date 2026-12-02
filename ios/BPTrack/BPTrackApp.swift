import SwiftUI
import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Instantiate SyncCoordinator immediately so CoreBluetooth background state restoration
        // (`bluetooth-central`) attaches its delegate even when woken headlessly while locked.
        _ = SyncCoordinator.shared
        return true
    }
}

@main
struct BPTrackApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var coordinator = SyncCoordinator.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView(coordinator: coordinator)
                .onChange(of: scenePhase) { newPhase in
                    switch newPhase {
                    case .active:
                        coordinator.onAppAppear()
                    case .background:
                        coordinator.onAppBackground()
                    default:
                        break
                    }
                }
        }
    }
}
