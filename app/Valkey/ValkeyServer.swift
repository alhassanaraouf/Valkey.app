import AppKit
import UserNotifications

/// One Valkey server: its saved configuration plus the running process and its log.
@MainActor
final class ValkeyServer: ObservableObject, Identifiable {
    struct Config: Codable, Equatable {
        var id = UUID()
        var name: String
        var version: String          // an installed version, see VersionStore
        var port: Int
        var dataDirectory: String
        var startAutomatically = false
        /// Names of modules to load ("json", "bloom", …). Optional so configs saved before modules decode.
        var modules: [String]?
        /// Optional so configs saved before these settings decode; nil = Valkey's default.
        var maxMemory: String?          // "256mb"; nil = no limit
        var evictionPolicy: String?     // nil = noeviction
        var persistence: Bool?          // nil = on
        var autoRestart: Bool?          // restart after a crash; nil = on
        /// Password of the default user. Kept in the Keychain (see Secrets.swift), never in the saved JSON.
        var password: String?
        /// Extra ACL users; optional for old configs. Their passwords are in the Keychain too.
        var users: [User]?

        struct User: Codable, Equatable, Identifiable {
            var id = UUID()
            var name = ""
            var readOnly = false
            var password = ""
            private enum CodingKeys: String, CodingKey { case id, name, readOnly }
        }
        private enum CodingKeys: String, CodingKey {
            case id, name, version, port, dataDirectory, startAutomatically, modules, maxMemory, evictionPolicy, persistence, autoRestart, users
        }

        var accounts: [User] {
            get { users ?? [] }
            set { users = newValue.isEmpty ? nil : newValue }
        }

        var enabledModules: [String] {
            get { modules ?? [] }
            set { modules = newValue.isEmpty ? nil : newValue }
        }
    }

    nonisolated static let rootDir = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Valkey", isDirectory: true)
    @Published var config: Config {
        didSet {
            for gone in oldValue.accounts where !config.accounts.contains(where: { $0.id == gone.id }) {
                Keychain.set(config.userAccount(gone), nil)
            }
            onConfigChange?()
            if isRunning && (config.port != oldValue.port || config.version != oldValue.version
                             || config.enabledModules != oldValue.enabledModules
                             || config.maxMemory != oldValue.maxMemory
                             || config.evictionPolicy != oldValue.evictionPolicy
                             || config.persistence != oldValue.persistence
                             || config.password != oldValue.password
                             || config.users != oldValue.users) { restart() }
        }
    }
    /// True while the process is alive (including while it shuts down).
    @Published private(set) var isRunning = false
    @Published private(set) var isStopping = false
    @Published private(set) var failure: String?
    @Published private(set) var log = ""
    var pid: Int32? { process?.processIdentifier }
    var onConfigChange: (() -> Void)?

    private var process: Process?
    private var restartPending = false
    private var pendingCrashRestart: DispatchWorkItem?
    @Published private(set) var snapshotBusy = false
    private var crashes: [Date] = []
    private var onStopped: [() -> Void] = []

    nonisolated let id: UUID
    var dataDir: URL { URL(fileURLWithPath: config.dataDirectory, isDirectory: true) }
    var logURL: URL { dataDir.appendingPathComponent("valkey.log") }
    private var confURL: URL { dataDir.appendingPathComponent("valkey.conf") }
    private var pidURL: URL { dataDir.appendingPathComponent("valkey.pid") }
    private func binary(_ name: String) -> URL {
        VersionStore.shared.binary(name, version: config.version)
    }

    init(config: Config) {
        id = config.id
        self.config = config
        loadLogTail()
        stopOrphanedServer()
    }

    /// Creates the data directory, default config and log; sets `failure` and returns false if it can't.
    private func ensureDataDir() -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: dataDir, withIntermediateDirectories: true)
            if !fm.fileExists(atPath: confURL.path),
               let def = Bundle.main.url(forResource: "valkey.conf.default", withExtension: nil) {
                try fm.copyItem(at: def, to: confURL)
            }
        } catch {
            failure = "Couldn't prepare the data directory \(dataDir.path): \(error.localizedDescription)"
            return false
        }
        if !fm.fileExists(atPath: logURL.path) {
            fm.createFile(atPath: logURL.path, contents: nil)
        }
        return true
    }

    private func loadLogTail() {
        guard let h = try? FileHandle(forReadingFrom: logURL) else { return }
        let size = h.seekToEndOfFile()
        h.seek(toFileOffset: size > 32_768 ? size - 32_768 : 0)
        appendLog(String(decoding: h.readDataToEndOfFile(), as: UTF8.self))
        try? h.close()
    }

    /// A server left behind by a crashed app still holds the port; shut it down gracefully.
    // ponytail: blocks launch up to 10s per orphan, crash recovery only; adopt the process instead if that matters.
    private func stopOrphanedServer() {
        guard let text = try? String(contentsOf: pidURL, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)), pid > 0 else { return }
        var path = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0,
              String(cString: path).hasSuffix("/valkey-server") else { return }
        kill(pid, SIGTERM)
        var waited = 0
        while kill(pid, 0) == 0 && waited < 100 { usleep(100_000); waited += 1 }
    }

    func start() {
        guard !snapshotBusy else {
            failure = "A snapshot operation is in progress. Try again when it finishes."
            return
        }
        pendingCrashRestart?.cancel()
        pendingCrashRestart = nil
        guard process == nil else { return }
        failure = nil
        let server = binary("valkey-server")
        guard FileManager.default.isExecutableFile(atPath: server.path) else {
            failure = "Valkey \(config.version) isn't installed. Install it from Versions…, or choose another version in Server Settings."
            return
        }
        // Refuse to start without an enabled module: data saved with it won't load without it.
        var moduleArgs: [String] = []
        for name in config.enabledModules {
            guard let module = VersionStore.shared.installedModule(name, for: config.version) else {
                failure = "The \(name) module isn't installed for Valkey \(VersionStore.line(of: config.version)). "
                    + "Open Server Settings to install it, or turn it off."
                return
            }
            moduleArgs += ["--loadmodule", VersionStore.shared.modulePath(module).path]
        }
        guard ensureDataDir() else { return }
        let p = Process()
        p.executableURL = server
        // Credentials go in on stdin, not the command line, where other users could read them with ps.
        let needsStdin = config.password != nil || !config.accounts.isEmpty
        // logfile "" = stdout, so startup errors (bad config, port in use) reach the log too.
        p.arguments = [needsStdin ? "-" : confURL.path, "--port", "\(config.port)", "--dir", dataDir.path,
                       "--pidfile", pidURL.path, "--logfile", "", "--daemonize", "no"] + moduleArgs
        if let m = config.maxMemory { p.arguments! += ["--maxmemory", m] }
        if let e = config.evictionPolicy { p.arguments! += ["--maxmemory-policy", e] }
        if config.persistence == false { p.arguments! += ["--appendonly", "no", "--save", ""] }
        let stdin = Pipe()
        if needsStdin { p.standardInput = stdin }

        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        let logFile = try? FileHandle(forWritingTo: logURL)
        logFile?.seekToEndOfFile()
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                try? logFile?.close()
                return
            }
            logFile?.write(data)
            let text = String(decoding: data, as: UTF8.self)
            DispatchQueue.main.async { self?.appendLog(text) }
        }
        p.terminationHandler = { [weak self] p in
            DispatchQueue.main.async { self?.didExit(status: p.terminationStatus) }
        }

        do {
            try p.run()
            if needsStdin {
                var conf = "include \(confQuote(confURL.path))\n"
                if let pw = config.password { conf += "requirepass \(confQuote(pw))\n" }
                for u in config.accounts {
                    conf += "user \(confQuote(u.name)) on \(confQuote(">" + u.password)) ~* &* "
                        + (u.readOnly ? "+@read +@connection +info\n" : "+@all\n")
                }
                stdin.fileHandleForWriting.write(Data(conf.utf8))
                try? stdin.fileHandleForWriting.close()
            }
            process = p
            isRunning = true
        } catch {
            failure = "Failed to launch valkey-server: \(error.localizedDescription)"
        }
    }

    /// Sends SIGTERM (valkey saves and exits cleanly); `then` runs once the process has exited.
    func stop(then: (() -> Void)? = nil) {
        pendingCrashRestart?.cancel()
        pendingCrashRestart = nil
        guard let p = process else { then?(); return }
        if let then { onStopped.append(then) }
        guard !isStopping else { return }
        isStopping = true
        p.terminate()
    }

    func restart() {
        guard process != nil else { return start() }
        restartPending = true
        stop()
    }

    private func didExit(status: Int32) {
        let crashed = !isStopping
        if crashed { failure = "Exited unexpectedly (status \(status)). See the log for details." }
        process = nil
        isRunning = false
        isStopping = false
        let callbacks = onStopped
        onStopped = []
        callbacks.forEach { $0() }
        if restartPending {
            restartPending = false
            start()
        } else if crashed {
            crashes = (crashes + [Date()]).filter { $0.timeIntervalSinceNow > -60 }
            // A server that keeps dying (port taken, bad config) is left stopped after 3 tries in a minute.
            let willRestart = config.autoRestart != false && crashes.count <= 3
            notifyCrash(restarting: willRestart)
            guard willRestart else { return }
            failure = nil
            appendLog("[Valkey.app] Exited unexpectedly (status \(status)); restarting…\n")
            let work = DispatchWorkItem { [weak self] in self?.start() }
            pendingCrashRestart = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
        }
    }

    private func notifyCrash(restarting: Bool) {
        let center = UNUserNotificationCenter.current()
        let content = UNMutableNotificationContent()
        content.title = "“\(config.name)” stopped unexpectedly"
        content.body = restarting ? "Valkey.app is restarting it." : "It keeps failing, so it was left stopped. Check its log."
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            guard granted else { return }
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    private func appendLog(_ text: String) {
        log = (log + text)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .suffix(500)
            .joined(separator: "\n")
    }

    func openCLI() {
        // A .command file runs in any terminal app without needing Apple Events permission.
        let script = dataDir.appendingPathComponent("valkey-cli.command")
        func sq(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        // The script holds the password, so it deletes itself as soon as it runs.
        let auth = config.password.map { "export REDISCLI_AUTH=\(sq($0))\nrm -f \"$0\"\n" } ?? ""
        do {
            try "#!/bin/sh\n\(auth)exec \(sq(binary("valkey-cli").path)) -p \(config.port)\n".write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: config.password == nil ? 0o755 : 0o700], ofItemAtPath: script.path)
        } catch {
            failure = "Couldn't open the CLI: \(error.localizedDescription)"
            return
        }
        TerminalApps.open(script)
    }

    /// Opens valkey.conf in the default text editor; changes apply on the next restart.
    func openConfig() {
        guard ensureDataDir() else { return }
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = ["-t", confURL.path]
        try? open.run()
    }

    func showDataDir() {
        guard ensureDataDir() else { return }
        NSWorkspace.shared.open(dataDir)
    }

    /// valkey://[user:password@]127.0.0.1:port, for the default user or one of the ACL users.
    func connectionURL(for user: Config.User? = nil) -> String {
        let name = user?.name ?? "", password = user?.password ?? config.password
        let allowed = CharacterSet.urlUserAllowed.subtracting(CharacterSet(charactersIn: ":@/"))
        let auth = password.map {
            "\(name.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""):"
                + "\($0.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")@"
        } ?? ""
        return "valkey://\(auth)127.0.0.1:\(config.port)"
    }

    func copyConnectionURL(for user: Config.User? = nil) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(connectionURL(for: user), forType: .string)
    }

    func snippet(_ language: String, user: String?) throws -> String {
        guard let template = Snippet(rawValue: language) else {
            throw DeveloperError.invalid("Choose python, node or go.")
        }
        if let user, !config.accounts.contains(where: { $0.name == user }) {
            throw DeveloperError.invalid("Unknown ACL user.")
        }
        return try template.code(port: config.port, username: user, authenticated: user != nil || config.password != nil)
    }

    var snapshots: SnapshotStore {
        SnapshotStore(directory: dataDir, serverID: id, version: config.version, modules: config.enabledModules)
    }

    func snapshot(_ name: String, restore: Bool = false) async throws -> String? {
        func checkStopped() throws {
            guard !isRunning, !isStopping, process == nil, !restartPending, pendingCrashRestart == nil,
                  ServerStore.shared.server(id: id) === self else {
                throw DeveloperError.invalid("Stop the server and wait for it to exit before taking or restoring snapshots.")
            }
            guard config.persistence != false else { throw DeveloperError.invalid("Persistence is disabled.") }
        }
        try checkStopped()
        guard !snapshotBusy else { throw DeveloperError.invalid("Another snapshot operation is in progress.") }
        snapshotBusy = true
        defer { snapshotBusy = false }
        let original = config, store = snapshots
        let plan = try await Task.detached { try store.prepare(name, restore: restore) }.value
        defer { plan.clean() }
        try checkStopped()
        guard config == original else { throw DeveloperError.invalid("Server settings changed. Retry.") }
        try store.commit(plan)
        return plan.backup
    }

    typealias Stats = InfoStats

    /// Numbers from INFO; nil if the server doesn't answer.
    func fetchStats() async -> Stats? {
        guard isRunning, !isStopping, let expectedPID = pid else { return nil }
        let cli = binary("valkey-cli"), port = config.port, password = config.password
        return await Task.detached {
            let p = Process()
            p.executableURL = cli
            p.arguments = ["-p", "\(port)", "-t", "2", "INFO"]
            if let password { p.environment = ["REDISCLI_AUTH": password] }
            let pipe = Pipe()
            p.standardOutput = pipe
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return nil }
            let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            p.waitUntilExit()
            return Stats.parse(out, expectedPID: expectedPID)
        }.value
    }
}
