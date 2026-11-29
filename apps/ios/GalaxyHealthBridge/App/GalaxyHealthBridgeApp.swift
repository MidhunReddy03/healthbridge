import SwiftUI

@main
struct GalaxyHealthBridgeApp: App {
    @StateObject private var coordinator = BLESyncCoordinator()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(coordinator)
                .onOpenURL { url in
                    // The Shortcut calls back here once it has written the batch.
                    if url.scheme == "galaxyhealthbridge", url.host == "ack" {
                        ShortcutBridge.shared.acknowledge()
                    }
                }
        }
    }
}
