import Foundation

@main
struct DeveloperToolsTests {
    static func rejects(_ operation: () throws -> Void) {
        do { try operation(); fatalError("Unsafe operation succeeded") } catch {}
    }

    static func main() throws {
        for language in Snippet.allCases {
            let code = try language.code(port: 7421, username: "api\"test", authenticated: true)
            precondition(code.contains("7421") && code.contains("api\\\"test") && code.contains("VALKEY_PASSWORD"))
            let plain = try language.code(port: 6380, username: nil, authenticated: false)
            precondition(!plain.contains("PASSWORD"))
        }
        let info = "process_id:42\r\nused_memory:2048\r\nused_memory_human:2K\r\nconnected_clients:3\r\ninstantaneous_ops_per_sec:8\r\ndb0:keys=4,expires=0\r\n"
        precondition(InfoStats.parse(info, expectedPID: 44) == nil)
        precondition(InfoStats.parse(info, expectedPID: 42)?.hitRate == nil)
        let stats = InfoStats.parse(info + "keyspace_hits:3\nkeyspace_misses:1", expectedPID: 42)!
        precondition(stats.hitRate == 75 && stats.ops == 8 && stats.keys == 4 && stats.clients == 3 && stats.memoryBytes == 2048)

        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let store = SnapshotStore(directory: dir, serverID: UUID(), version: "9", modules: [])
        func file(_ path: String) -> URL { dir.appendingPathComponent(path) }
        func write(_ path: String, _ text: String) throws {
            try text.write(to: file(path), atomically: true, encoding: .utf8)
        }
        func apply(_ name: String, restore: Bool = false) throws -> String? {
            let plan = try store.prepare(name, restore: restore)
            defer { plan.clean() }
            try store.commit(plan)
            return plan.backup
        }
        try write("valkey.conf", "save 60 1\nappendonly no")
        try write("dump.rdb", "REDIS0011-original")
        _ = try apply("original")
        rejects { _ = try apply("../escape") }
        rejects { _ = try apply("original") }
        try write("valkey.pid", "42")
        rejects { _ = try apply("original", restore: true) }
        try fm.removeItem(at: file("valkey.pid"))
        for extra in ["dbfilename other.rdb", "include custom.conf", "save \"\"", "appenddirname other"] {
            try write("valkey.conf", "save 60 1\n\(extra)")
            rejects { _ = try apply("unsafe") }
        }
        try write("valkey.conf", "save 60 1\nappendonly yes")
        try fm.createDirectory(at: file("appendonlydir"), withIntermediateDirectories: false)
        let base = "appendonlydir/appendonly.aof.1.base.rdb"
        try write(base, "REDIS0011-base")
        try write("appendonlydir/appendonly.aof.manifest", "file appendonly.aof.1.base.rdb seq 1 type b\n")
        rejects { _ = try apply("original", restore: true) }
        let mismatched = try store.details()
        precondition(mismatched.first?.restoreProblem?.contains("AOF") == true)
        _ = try apply("both")
        try write("dump.rdb", "REDIS0011-current")
        try write(base, "REDIS0011-new")
        let failure = try store.prepare("both", restore: true)
        try fm.removeItem(at: failure.staging.appendingPathComponent("appendonlydir"))
        rejects { try store.commit(failure) }
        failure.clean()
        precondition((try? String(contentsOf: file("dump.rdb"), encoding: .utf8)) == "REDIS0011-current")
        let backup = try apply("both", restore: true)!
        precondition((try? store.names())?.contains(backup) == true)
        let details = try store.details()
        precondition(details.contains { $0.name == backup && $0.automatic && $0.createdAt != nil && $0.restoreProblem == nil })
        precondition(details.contains { $0.name == "both" && !$0.automatic })
        _ = try JSONEncoder().encode(details)
        precondition((try? String(contentsOf: file(base), encoding: .utf8)) == "REDIS0011-base")
        _ = try apply(backup, restore: true)
        precondition((try? String(contentsOf: file(base), encoding: .utf8)) == "REDIS0011-new")
        try write(".valkey-snapshots/both/dump.rdb", "REDIS0011-corrupted")
        rejects { _ = try apply("both", restore: true) }
        try fm.removeItem(at: file(base))
        try fm.createSymbolicLink(at: file(base), withDestinationURL: file("dump.rdb"))
        rejects { _ = try apply("linked") }
        print("Developer tools passed")
    }
}
