import AppKit
import SwiftUI

@main
struct MacAsGatewayApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var controller = GatewayController()

    var body: some Scene {
        Window("Mac as Gateway", id: "main") {
            ContentView()
                .environmentObject(controller)
                .frame(minWidth: 520, idealWidth: 560, minHeight: 560, idealHeight: 680)
        }
        .windowResizability(.contentMinSize)

        // Vises i menylinjen så lenge gatewayen kjører
        MenuBarExtra(isInserted: Binding(get: { controller.isActive }, set: { _ in })) {
            MenuBarContent()
                .environmentObject(controller)
        } label: {
            Image(systemName: controller.vpnWarning == nil ? "network" : "exclamationmark.triangle.fill")
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Lukkes vinduet mens gatewayen kjører, fortsetter appen i menylinjen, slik at
    /// overvåkingen og «Hold Macen våken» fortsetter. Ellers avsluttes appen.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !FileManager.default.fileExists(atPath: GatewayController.statePath)
    }
}

struct MenuBarContent: View {
    @EnvironmentObject private var c: GatewayController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if let a = c.active {
            Text("Gateway aktiv – \(a.mode.title)")
            if a.mode == .resource {
                Text("Ressurs: \(a.target)")
            }
            if a.dhcp {
                Text("DHCP på \(a.lanIf): \(c.leases.count) \(c.leases.count == 1 ? "enhet" : "enheter")")
            }
            if a.killSwitch {
                Text("Kill switch på")
            }
            if c.vpnWarning != nil {
                Text("⚠︎ Advarsel – åpne vinduet for detaljer")
            }
            Divider()
        }
        Button("Vis vindu") {
            openWindow(id: "main")
            NSApp.activate(ignoringOtherApps: true)
        }
        Button("Stopp gateway") {
            Task { await c.stop() }
        }
        .disabled(c.busy || !c.isActive)
        Divider()
        Button("Avslutt Mac as Gateway") {
            NSApp.terminate(nil)
        }
    }
}
