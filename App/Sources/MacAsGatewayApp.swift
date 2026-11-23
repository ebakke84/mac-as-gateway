import AppKit
import SwiftUI

@main
struct MacAsGatewayApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var controller = GatewayController()

    var body: some Scene {
        WindowGroup("Mac as Gateway") {
            ContentView()
                .environmentObject(controller)
                .frame(minWidth: 520, idealWidth: 560, minHeight: 560, idealHeight: 680)
        }
        .windowResizability(.contentMinSize)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}
