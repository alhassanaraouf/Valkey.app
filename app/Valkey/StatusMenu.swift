import SwiftUI

/// Contents of the menu-bar menu: each server with its own actions, then app-level items.
struct StatusMenu: View {
    @EnvironmentObject var store: ServerStore
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        ForEach(store.servers) { ServerMenu(server: $0) }
        if store.servers.isEmpty {
            Text("No servers")
        }
        Divider()
        Button("Open Valkey…") {
            showWindow { openWindow(id: "main") }
        }
        .onAppear { MainWindow.open = { openWindow(id: "main") } }
        settingsItem
        CheckForUpdatesButton()
        SendFeedbackButtons()
        Divider()
        // No ⌘Q hint: ⌘Q only closes to the menu bar, while this really quits.
        Button("Quit Valkey.app") { AppDelegate.quitCompletely() }
    }

    /// No ⌘, hint here: shortcuts only work in the app's own menu, not while this menu is open.
    @ViewBuilder private var settingsItem: some View {
        if #available(macOS 14, *) {
            OpenSettingsButton()
        } else {
            Button("Settings…") {
                showWindow { NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) }
            }
        }
    }
}

/// With no window open the app is menu-bar only and inactive. Opening a window then is unreliable: it
/// stays behind other apps, and Settings sometimes doesn't open while the app is inactive. So join the
/// Dock, open, activate, and if the window still isn't there once the menu has closed, open it again.
/// (Activating first instead makes SwiftUI also open the main window.)
private func showWindow(_ open: @escaping () -> Void) {
    let titled = { NSApp.windows.filter { $0.isVisible && $0.styleMask.contains(.titled) } }
    let before = Set(titled().map(ObjectIdentifier.init))
    NSApp.setActivationPolicy(.regular)
    open()
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
        NSApp.activate(ignoringOtherApps: true)
        if titled().allSatisfy({ before.contains(ObjectIdentifier($0)) }) { open() }
        DispatchQueue.main.async {
            titled().last?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        }
    }
}

/// SettingsLink can't activate the app first, so open Settings programmatically instead.
@available(macOS 14, *)
private struct OpenSettingsButton: View {
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button("Settings…") {
            showWindow { openSettings() }
        }
    }
}

private struct ServerMenu: View {
    @ObservedObject var server: ValkeyServer

    var body: some View {
        Menu {
            Button(server.isStopping ? "Stopping…" : server.isRunning ? "Stop" : "Start") {
                server.isRunning ? server.stop() : server.start()
            }
            .disabled(server.isStopping || server.snapshotBusy)
            Button("Connect…") { server.openCLI() }.disabled(!server.isRunning || server.isStopping)
            CopyURLButton(server: server)
            Button("Show Data Folder in Finder") { server.showDataDir() }
        } label: {
            Label("\(server.config.name) — Port \(String(server.config.port))",
                  systemImage: server.isRunning ? "checkmark.circle.fill" : "circle")
        }
    }
}

/// Passwords require an explicit clipboard action, including for ACL users.
struct CopyURLButton: View {
    @ObservedObject var server: ValkeyServer
    @AppStorage(ConnectionScheme.key) private var scheme = ConnectionScheme.valkey

    @ViewBuilder
    private func choices(for user: ValkeyServer.Config.User?) -> some View {
        Button("Copy URL Without Password") { server.copyConnectionURL(for: user) }
        Button("Copy URL With Password") { server.copyConnectionURL(for: user, includePassword: true) }
    }

    var body: some View {
        if server.config.accounts.isEmpty && server.config.password == nil {
            Button("Copy URL") { server.copyConnectionURL() }
                .help("Copy the \(scheme.rawValue):// connection URL")
        } else {
            Menu("Copy URL") {
                if server.config.accounts.isEmpty {
                    choices(for: nil)
                } else {
                    if server.config.password == nil {
                        Button("Default user") { server.copyConnectionURL() }
                    } else {
                        Menu("Default user") { choices(for: nil) }
                    }
                    Divider()
                    ForEach(server.config.accounts) { user in
                        Menu(user.name) { choices(for: user) }
                    }
                }
            }
        }
    }
}
