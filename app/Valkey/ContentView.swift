import SwiftUI
import Charts

struct SheetRequest: Identifiable {
    let id = UUID()
    let config: ValkeyServer.Config
    let isNew: Bool
}

struct ContentView: View {
    @EnvironmentObject var store: ServerStore
    @EnvironmentObject var versions: VersionStore
    @State private var selection: UUID?
    @State private var showingVersions = false
    @State private var sheet: SheetRequest?
    @State private var removing: ValkeyServer?
    @State private var columns = NavigationSplitViewVisibility.all
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        NavigationSplitView(columnVisibility: $columns) {
            List(store.servers, selection: $selection) { server in
                ServerRow(server: server).tag(server.id)
            }
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 12) {
                    Button { sheet = SheetRequest(config: store.newConfig(), isNew: true) } label: {
                        Image(systemName: "plus")
                    }.help("Add server")
                    Button { removing = store.server(id: selection) } label: {
                        Image(systemName: "minus")
                    }.help("Remove server").disabled(selection == nil)
                    Spacer()
                    Button("Versions…") { showingVersions = true }.help("Install or remove Valkey versions")
                }
                .buttonStyle(.borderless).padding(10)
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 230)
        } detail: {
            if let server = store.server(id: selection) {
                ServerDetailView(server: server) {
                    sheet = SheetRequest(config: server.config, isNew: false)
                }
                .id(server.id)
            } else if store.servers.isEmpty {
                VStack(spacing: 12) {
                    Text("No servers yet").font(.title2)
                    Button("Create Server…") { sheet = SheetRequest(config: store.newConfig(), isNew: true) }
                        .controlSize(.large)
                }
            } else {
                Text("Select a server.").foregroundColor(.secondary)
            }
        }
        .frame(minWidth: 760, minHeight: 480)
        .onAppear {
            selection = selection ?? store.servers.first?.id
            MainWindow.open = { openWindow(id: "main") }
        }
        .sheet(item: $sheet) { request in
            ServerSettingsView(request: request) { config in
                if request.isNew { selection = config.id }
            }
            .environmentObject(store)
            .environmentObject(versions)
        }
        .sheet(isPresented: $showingVersions) {
            VersionsView().environmentObject(store).environmentObject(versions)
        }
        .alert("Remove “\(removing?.config.name ?? "")”?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { server in
            Button("Remove", role: .destructive) {
                store.remove(server)
                selection = store.servers.first?.id
            }
            Button("Cancel", role: .cancel) {}
        } message: { server in
            Text("This stops the server and removes its settings and saved passwords. Data and snapshots stay at \(server.config.dataDirectory).")
        }
    }
}

private struct StatusIcon: View {
    @ObservedObject var server: ValkeyServer

    var body: some View {
        if server.isStopping {
            Image(systemName: "hourglass.circle.fill").foregroundColor(.orange)
        } else if server.isRunning {
            Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
        } else if server.failure != nil {
            Image(systemName: "exclamationmark.circle.fill").foregroundColor(.red)
        } else {
            Image(systemName: "circle").foregroundColor(.secondary)
        }
    }
}

private struct ServerRow: View {
    @ObservedObject var server: ValkeyServer

    var body: some View {
        HStack(spacing: 10) {
            StatusIcon(server: server).font(.title2)
            VStack(alignment: .leading, spacing: 2) {
                Text(server.config.name).font(.headline)
                Text("Port \(String(server.config.port)) – v\(server.config.version)")
                    .font(.subheadline).foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 6)
    }
}

private struct ServerDetailView: View {
    @ObservedObject var server: ValkeyServer
    let openSettings: () -> Void
    @State private var history: [ValkeyServer.Stats] = []
    @State private var logFilter = ""
    @State private var visible = false
    @State private var showingSnippets = false
    @State private var showingSnapshots = false

    private func actions(compact: Bool) -> some View {
        HStack {
            if !compact {
                Button("Server Settings…", action: openSettings)
                connectButton
                CopyURLButton(server: server)
            }
            Menu("Tools") {
                if compact {
                    Button("Server Settings…", action: openSettings)
                    connectButton
                    CopyURLButton(server: server)
                    Divider()
                }
                Button("Connection Snippets…") { showingSnippets = true }
                Button("Snapshots…") { showingSnapshots = true }
                Divider()
                Button("Edit valkey.conf") { server.openConfig() }
                Button("Show Data Folder in Finder") { server.showDataDir() }
            }
            .help("Developer tools and server files")
            Spacer()
            if server.isRunning {
                Button("Stop") { server.stop() }.disabled(server.isStopping)
            }
            Button(server.isRunning ? "Restart" : "Start") { server.isRunning ? server.restart() : server.start() }
                .disabled(server.isStopping || server.snapshotBusy)
        }
        .controlSize(.large)
    }

    private var connectButton: some View {
        Button("Connect…") { server.openCLI() }
            .disabled(!server.isRunning || server.isStopping)
            .help(server.isRunning ? "Open valkey-cli in your selected terminal" : "Start the server to connect")
    }

    private var shownLog: String {
        guard !logFilter.isEmpty else { return server.log }
        return server.log.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.localizedCaseInsensitiveContains(logFilter) }.joined(separator: "\n")
    }

    private var statusText: String {
        server.isStopping ? "Stopping…" : server.isRunning ? "Running" : "Not running"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(server.config.name).font(.largeTitle)
                    HStack(spacing: 8) {
                        StatusIcon(server: server)
                        Text(statusText).font(.title3)
                    }
                    if !server.config.enabledModules.isEmpty {
                        Text("Modules: " + server.config.enabledModules.map { name in
                            VersionStore.shared.knownModules.first { $0.name == name }?.title ?? name
                        }.joined(separator: ", "))
                        .font(.callout).foregroundColor(.secondary)
                    }
                    if let failure = server.failure {
                        ErrorMessage(message: failure)
                    }
                }
                Spacer()
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 88, height: 88)
            }

            ViewThatFits(in: .horizontal) {
                actions(compact: false)
                actions(compact: true)
            }
            .padding(.top, 20)

            if let latest = history.last {
                StatsView(latest: latest, history: history).padding(.top, 16)
            }

            Divider().padding(.vertical, 16)

            HStack {
                Text("Log").font(.headline)
                Spacer()
                HStack(spacing: 4) {
                    TextField("Filter log", text: $logFilter).textFieldStyle(.plain)
                    if !logFilter.isEmpty {
                        Button { logFilter = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear log filter")
                            .help("Clear log filter")
                    }
                }
                .padding(5).frame(width: 160)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                Button("Open Log File") { NSWorkspace.shared.open(server.logURL) }
                    .buttonStyle(.link)
                    .disabled(!FileManager.default.fileExists(atPath: server.logURL.path))
            }
            .padding(.bottom, 8)
            LogView(text: shownLog, placeholder: logFilter.isEmpty ? "No log output yet." : "No matching lines.")
        }
        .padding(24)
        .background(WindowVisibility(visible: $visible))
        .sheet(isPresented: $showingSnippets) { SnippetsView(server: server) }
        .sheet(isPresented: $showingSnapshots) { SnapshotsView(server: server) }
        .task(id: visible && !server.isStopping && server.isRunning ? server.pid : nil) {
            history = []
            guard visible, let pid = server.pid else { return }
            while !Task.isCancelled && server.isRunning && !server.isStopping && server.pid == pid {
                let sample = await server.fetchStats()
                guard !Task.isCancelled, server.pid == pid else { return }
                history = sample.map { Array((history + [$0]).suffix(60)) } ?? []
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }
}

/// A retained SwiftUI window can stay mounted while minimized or fully covered.
private struct WindowVisibility: NSViewRepresentable {
    @Binding var visible: Bool

    final class Probe: NSView {
        var report: (Bool) -> Void = { _ in }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self, name: NSWindow.didChangeOcclusionStateNotification, object: nil)
            if let window {
                center.addObserver(self, selector: #selector(updateVisibility),
                                   name: NSWindow.didChangeOcclusionStateNotification, object: window)
            }
            updateVisibility()
        }
        @objc private func updateVisibility() {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                report(window?.occlusionState.contains(.visible) == true)
            }
        }
    }

    func makeNSView(context: Context) -> Probe {
        let view = Probe()
        view.report = { visible = $0 }
        return view
    }
    func updateNSView(_ view: Probe, context: Context) {}
}

private struct SnapshotsView: View {
    @ObservedObject var server: ValkeyServer
    @Environment(\.dismiss) private var dismiss
    @State private var snapshots: [SnapshotStore.Details] = []
    @State private var name = ""
    @State private var restore: String?
    @State private var message = ""

    private func reload() {
        do { snapshots = try server.snapshots.details() }
        catch { snapshots = []; message = error.localizedDescription }
    }

    private func run(_ target: String, restoring: Bool) {
        Task {
            do {
                let backup = try await server.snapshot(target, restore: restoring)
                message = backup.map { "Restored. Previous data saved as \($0)." } ?? "Created \(target)."
                name = ""
            } catch { message = error.localizedDescription }
            reload()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Snapshots · \(server.config.name)").font(.title2.bold())
            Group {
                if server.config.persistence == false {
                    Text("Enable persistence in Server Settings to use snapshots.")
                } else if server.isRunning || server.isStopping {
                    Text("Stop the server before creating or restoring a snapshot.")
                } else {
                    Text("Restoring a snapshot first backs up your current data.")
                }
            }.foregroundStyle(.secondary)
            snapshotControls
        }
        .frame(width: 540).padding(20)
        .interactiveDismissDisabled(server.snapshotBusy)
    }
}

private struct SnippetsView: View {
    @ObservedObject var server: ValkeyServer
    @Environment(\.dismiss) private var dismiss
    @State private var language = Snippet.python
    @State private var account: UUID?
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Connection Snippets · \(server.config.name)").font(.title2.bold())
            HStack {
                Picker("Language", selection: $language) {
                    ForEach(Snippet.allCases, id: \.self) {
                        Text($0.rawValue == "node" ? "Node.js" : $0.rawValue.capitalized).tag($0)
                    }
                }
                if !server.config.accounts.isEmpty {
                    Picker("User", selection: $account) {
                        Text("Default").tag(UUID?.none)
                        ForEach(server.config.accounts) { Text($0.name).tag(Optional($0.id)) }
                    }
                }
            }
            let user = server.config.accounts.first { $0.id == account }
            if let code = try? server.snippet(language.rawValue, user: user?.name) {
                ScrollView([.horizontal, .vertical]) {
                    Text(code).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        .padding(10)
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .frame(height: 230)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
                .onChange(of: code) { _ in copied = false }
                if user != nil || server.config.password != nil {
                    Text("Set VALKEY_PASSWORD in your environment.").foregroundStyle(.secondary)
                }
                HStack {
                    Button(copied ? "Copied" : "Copy Snippet") {
                        NSPasteboard.general.clearContents()
                        copied = NSPasteboard.general.setString(code, forType: .string)
                    }
                    Spacer()
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            } else {
                Text("Couldn’t create a snippet for this user.")
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }.frame(width: 540).padding(20)
    }
}

private extension SnapshotsView {
    var snapshotControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField("Snapshot name", text: $name)
                Button("Create") { run(name, restoring: false) }.disabled(name.isEmpty)
                if server.snapshotBusy { ProgressView().controlSize(.small) }
            }.disabled(server.isRunning || server.isStopping || server.snapshotBusy || server.config.persistence == false)
            List(snapshots, id: \.name) { item in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.name).textSelection(.enabled)
                        HStack {
                            Text(item.automatic ? "Automatic backup" : "Snapshot")
                            if let stamp = item.createdAt, let date = try? Date(stamp, strategy: .iso8601) {
                                Text(date.formatted(date: .abbreviated, time: .standard))
                            }
                        }.font(.caption).foregroundStyle(.secondary)
                        if !server.isRunning, !server.isStopping, let problem = item.restoreProblem {
                            Text(problem).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer()
                    Button("Restore…") { restore = item.name }
                        .disabled(item.restoreProblem != nil || server.isRunning || server.isStopping || server.snapshotBusy || server.config.persistence == false)
                }
            }.frame(height: 210)
                .overlay {
                    if snapshots.isEmpty { Text("No snapshots yet").foregroundStyle(.secondary) }
                }
            HStack {
                Text(message).textSelection(.enabled)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                    .disabled(server.snapshotBusy)
            }
        }
        .onAppear { reload() }
        .onChange(of: server.snapshotBusy) { if !$0 { reload() } }
        .onChange(of: server.isRunning) { _ in reload() }
        .onChange(of: server.isStopping) { _ in reload() }
        .onChange(of: server.config) { _ in reload() }
        .alert("Replace current data?", isPresented: Binding(
            get: { restore != nil }, set: { if !$0 { restore = nil } }
        ), presenting: restore) { target in
            Button("Restore", role: .destructive) { run(target, restoring: true) }
            Button("Cancel", role: .cancel) {}
        } message: { target in
            Text("Back up the current data for \(server.config.name), then replace it with \(target). The server will remain stopped.")
        }
    }
}

private struct LogView: View {
    let text: String
    let placeholder: String

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    Text(text.isEmpty ? placeholder : text)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(text.isEmpty ? .secondary : .primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                    Color.clear.frame(height: 1).id("end")
                }
            }
            .background(Color(nsColor: .textBackgroundColor))
            .cornerRadius(6)
            .onAppear { proxy.scrollTo("end") }
            .onChange(of: text) { _ in proxy.scrollTo("end") }
        }
    }
}

/// Tiles for the latest INFO numbers, with a sparkline for memory and ops/s over the last few minutes.
private struct StatsView: View {
    let latest: ValkeyServer.Stats
    let history: [ValkeyServer.Stats]

    var body: some View {
        HStack(spacing: 10) {
            tile("Memory", latest.memory, history.map(\.memoryBytes))
            tile("Ops/s", "\(latest.ops)", history.map(\.ops))
            tile("Clients", "\(latest.clients)", history.map(\.clients))
            tile("Keys", "\(latest.keys)")
            tile("Hit rate", latest.hitRate.map { "\($0)%" } ?? "—", history.compactMap(\.hitRate))
        }
    }

    private func tile(_ title: String, _ value: String, _ series: [Int]? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundColor(.secondary)
            Text(value).font(.title3.monospacedDigit())
            if let series {
                Chart(Array(series.enumerated()), id: \.offset) {
                    LineMark(x: .value("Sample", $0.offset), y: .value(title, $0.element))
                }
                .chartXAxis(.hidden).chartYAxis(.hidden)
                .chartYScale(domain: 0...(Swift.max(series.max() ?? 1, 1)))
                .frame(height: 22)
            } else {
                Spacer().frame(height: 22)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor))
        .cornerRadius(6)
    }
}
