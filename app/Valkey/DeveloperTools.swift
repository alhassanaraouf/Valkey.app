import Foundation
import CryptoKit

struct InfoStats: Codable {
    var memoryBytes = 0, clients = 0, ops = 0, keys = 0
    var memory = ""
    var hitRate: Int?   // percent; nil until there's been a lookup

    static func parse(_ out: String, expectedPID: Int32) -> InfoStats? {
        var info: [String: String] = [:]
        var keys = 0
        for line in out.split(whereSeparator: \.isNewline) {
            let kv = line.split(separator: ":", maxSplits: 1)
            guard kv.count == 2 else { continue }
            info[String(kv[0])] = String(kv[1])
            if kv[0].hasPrefix("db"), let n = kv[1].split(separator: ",").first?.split(separator: "=").last { keys += Int(n) ?? 0 }
        }
        guard info["process_id"] == String(expectedPID), let mem = info["used_memory_human"] else { return nil }
        let hits = Double(info["keyspace_hits"] ?? "") ?? 0, misses = Double(info["keyspace_misses"] ?? "") ?? 0
        guard hits >= 0, misses >= 0, (hits + misses).isFinite else { return nil }
        return InfoStats(memoryBytes: Int(info["used_memory"] ?? "") ?? 0, clients: Int(info["connected_clients"] ?? "") ?? 0,
                     ops: Int(info["instantaneous_ops_per_sec"] ?? "") ?? 0, keys: keys, memory: mem,
                     hitRate: hits + misses > 0 ? Int(hits / (hits + misses) * 100) : nil)
    }
}

enum DeveloperError: LocalizedError {
    case invalid(String)
    var errorDescription: String? {
        switch self { case .invalid(let reason): return reason }
    }
}

enum Snippet: String, CaseIterable {
    case python, node, go

    func code(port: Int, username: String?, authenticated: Bool) throws -> String {
        // JSON string escaping also protects quotes and control characters in ACL names.
        let user = String(decoding: try JSONEncoder().encode(username ?? "default"), as: UTF8.self)
            .replacingOccurrences(of: "\\/", with: "/")
        switch self {
        case .python:
            let auth = authenticated ? ", username=\(user), password=os.environ[\"VALKEY_PASSWORD\"]" : ""
            return """
            import os
            import valkey

            client = valkey.Valkey(host="127.0.0.1", port=\(port)\(auth))
            print(client.ping())
            """
        case .node:
            let auth = authenticated ? ", username: \(user), password: process.env.VALKEY_PASSWORD" : ""
            return """
            import { createClient } from "redis";

            const client = createClient({ socket: { host: "127.0.0.1", port: \(port) }\(auth) });
            await client.connect();
            console.log(await client.ping());
            await client.quit();
            """
        case .go:
            let auth = authenticated ? ", Username: \(user), Password: os.Getenv(\"VALKEY_PASSWORD\")" : ""
            return """
            package main

            import (
                "context"
                "fmt"\(authenticated ? "\n    \"os\"" : "")
                "github.com/redis/go-redis/v9"
            )

            func main() {
                client := redis.NewClient(&redis.Options{Addr: "127.0.0.1:\(port)"\(auth)})
                defer client.Close()
                fmt.Println(client.Ping(context.Background()).Result())
            }
            """
        }
    }
}

/// Stopped-server snapshots. Stage on the same volume so each replacement is an
/// atomic exchange. No config, credentials, logs or unrelated files are copied.
struct SnapshotStore {
    let directory: URL
    let serverID: UUID
    let version: String
    let modules: [String]

    private var root: URL { directory.appendingPathComponent(".valkey-snapshots") }
    private let fm = FileManager.default
    private typealias Failure = DeveloperError

    private struct Manifest: Codable, Equatable {
        let serverID: UUID
        let version: String
        let modules: [String]
        let hashes: [String: String]
        var createdAt: Date?
        var automatic: Bool?
    }

    struct Details: Encodable {
        let name: String
        let createdAt: String?
        let automatic: Bool
        let restoreProblem: String?
    }

    /// Check metadata only here. Restore still verifies every file before replacement.
    func details() throws -> [Details] {
        let entries = try names()
        let current = Result { try layout() }
        let formatter = ISO8601DateFormatter()
        return entries.map { name in
            let file = root.appendingPathComponent(name).appendingPathComponent("snapshot.json")
            var date: Date?
            var automatic = name.hasPrefix("before-") && UUID(uuidString: String(name.dropFirst(7))) != nil
            var problem: String?
            do {
                try require(file, .typeRegular)
                let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: file))
                automatic = manifest.automatic ?? automatic
                date = manifest.createdAt ?? (try? file.resourceValues(forKeys: [.creationDateKey]).creationDate)
                if manifest.serverID != serverID {
                    problem = "Created for a different server."
                } else if manifest.version != version {
                    problem = "Requires Valkey \(manifest.version)."
                } else if manifest.modules != modules {
                    problem = "Required modules: " + (manifest.modules.isEmpty ? "none" : manifest.modules.joined(separator: ", "))
                } else if try current.get().contains("appendonlydir") != (manifest.hashes["appendonly.aof.manifest"] != nil) {
                    problem = "The snapshot and server use different AOF settings."
                }
            } catch { problem = error.localizedDescription }
            return Details(name: name, createdAt: date.map(formatter.string(from:)),
                           automatic: automatic, restoreProblem: problem)
        }.sorted { ($0.createdAt ?? "") > ($1.createdAt ?? "") }
    }

    private func require(_ url: URL, _ type: FileAttributeType) throws {
        let attributes = try fm.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == type else {
            throw Failure.invalid("Unexpected file or symbolic link: \(url.lastPathComponent).")
        }
    }

    private func valid(_ name: String) -> Bool {
        name.range(of: #"\A[A-Za-z0-9][A-Za-z0-9_-]{0,63}\z"#, options: .regularExpression) != nil
    }

    func names() throws -> [String] {
        guard fm.fileExists(atPath: root.path) else { return [] }
        try require(root, .typeDirectory)
        return try fm.contentsOfDirectory(atPath: root.path).filter {
            valid($0) && (try? require(root.appendingPathComponent($0), .typeDirectory)) != nil
        }.sorted()
    }

    /// Only support the app's standard persistence paths and unambiguous config syntax.
    private func layout() throws -> [String] {
        try require(directory, .typeDirectory)
        let files = try fm.contentsOfDirectory(atPath: directory.path)
        guard !files.contains("valkey.pid") else {
            throw Failure.invalid("A PID file remains. Verify the server has shut down cleanly first.")
        }
        let conf = directory.appendingPathComponent("valkey.conf")
        try require(conf, .typeRegular)
        var aof: Bool?
        var save = false
        let unsupported = Failure.invalid("Snapshots require standard dump.rdb persistence with optional multipart AOF. Custom or disabled layouts aren't supported.")
        for line in try String(contentsOf: conf, encoding: .utf8).split(whereSeparator: \.isNewline) {
            let words = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard let key = words.first?.lowercased(), !key.hasPrefix("#") else { continue }
            switch key {
            case "bind", "protected-mode", "maxmemory", "maxmemory-policy", "appendfsync": continue
            case "save":
                guard words.count == 3, let seconds = Int(words[1]), seconds > 0,
                      let changes = Int(words[2]), changes >= 0 else { throw unsupported }
                save = true
            case "appendonly":
                guard aof == nil, words.count == 2, ["yes", "no"].contains(words[1]) else { throw unsupported }
                aof = words[1] == "yes"
            case "dbfilename", "appendfilename", "appenddirname":
                let expected = ["dbfilename": "dump.rdb", "appendfilename": "appendonly.aof", "appenddirname": "appendonlydir"]
                guard words.count == 2, words[1] == expected[key] else { throw unsupported }
            default: throw unsupported
            }
        }
        guard save, !files.contains("appendonly.aof"), files.contains("appendonlydir") == (aof == true),
              files.contains("dump.rdb") else { throw unsupported }
        return aof == true ? ["dump.rdb", "appendonlydir"] : ["dump.rdb"]
    }

    private func hash(_ url: URL) throws -> String {
        try require(url, .typeRegular)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var digest = SHA256()
        while let data = try handle.read(upToCount: 1 << 20), !data.isEmpty { digest.update(data: data) }
        return Data(digest.finalize()).base64EncodedString()
    }

    private func inspect(_ base: URL, items: [String]) throws -> Manifest {
        try require(base, .typeDirectory)
        let dump = base.appendingPathComponent("dump.rdb")
        var hashes = ["dump.rdb": try hash(dump)]
        guard (try dump.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) > 9 else {
            throw Failure.invalid("Invalid RDB file.")
        }
        if items.contains("appendonlydir") {
            let dir = base.appendingPathComponent("appendonlydir")
            try require(dir, .typeDirectory)
            let manifest = dir.appendingPathComponent("appendonly.aof.manifest")
            hashes[manifest.lastPathComponent] = try hash(manifest)
            let invalid = Failure.invalid("Incomplete or unsupported AOF manifest.")
            var hasBase = false
            for line in try String(contentsOf: manifest, encoding: .utf8).split(whereSeparator: \.isNewline) {
                let fields = line.split(separator: " ")
                guard fields.count == 6, fields[0] == "file", fields[2] == "seq", Int(fields[3]) != nil,
                      fields[4] == "type", ["b", "i"].contains(fields[5]) else { throw invalid }
                let file = String(fields[1])
                let suffix = fields[5] == "b" ? "base.rdb" : "incr.aof"
                guard file == "appendonly.aof.\(fields[3]).\(suffix)", hashes[file] == nil else { throw invalid }
                if fields[5] == "b" { hasBase = true }
                hashes[file] = try hash(dir.appendingPathComponent(file))
            }
            guard hasBase, try fm.contentsOfDirectory(atPath: dir.path).count == hashes.count - 1 else { throw invalid }
        }
        return Manifest(serverID: serverID, version: version, modules: modules, hashes: hashes)
    }

    struct Prepared {
        let staging: URL
        let destination: URL
        let items: [String]
        let backup: String?
        func clean() { try? FileManager.default.removeItem(at: staging) }
    }

    func prepare(_ name: String, restore: Bool) throws -> Prepared {
        try prepare(name, restore: restore, automatic: false)
    }

    private func prepare(_ name: String, restore: Bool, automatic: Bool) throws -> Prepared {
        guard valid(name) else { throw Failure.invalid("Use 1–64 letters, numbers, hyphens or underscores, starting with a letter or number.") }
        let items = try layout()
        if !fm.fileExists(atPath: root.path) {
            try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        try require(root, .typeDirectory)
        let target = root.appendingPathComponent(name)
        if !restore && fm.fileExists(atPath: target.path) { throw Failure.invalid("Snapshot already exists.") }

        let source = restore ? target : directory
        let expected = try inspect(source, items: items)
        if restore {
            let metadata = target.appendingPathComponent("snapshot.json")
            try require(metadata, .typeRegular)
            var recorded = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: metadata))
            // Creation metadata isn't part of the persisted data fingerprint.
            recorded.createdAt = nil
            recorded.automatic = nil
            guard recorded == expected else {
                throw Failure.invalid("Snapshot damaged or incompatible with this server, version, modules or persistence mode.")
            }
        }
        let stage = root.appendingPathComponent(".stage-\(UUID())")
        try fm.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            for item in items {
                try fm.copyItem(at: source.appendingPathComponent(item), to: stage.appendingPathComponent(item))
            }
            guard try inspect(stage, items: items) == expected else { throw Failure.invalid("Snapshot verification failed.") }
            var manifest = expected
            manifest.createdAt = Date()
            manifest.automatic = automatic
            try JSONEncoder().encode(manifest).write(to: stage.appendingPathComponent("snapshot.json"))
            let backup = restore ? "before-\(UUID())" : nil
            if let backup {
                let copy = try prepare(backup, restore: false, automatic: true)
                defer { copy.clean() }
                try commit(copy)
            }
            return Prepared(staging: stage, destination: target, items: items, backup: backup)
        } catch {
            try? fm.removeItem(at: stage)
            throw error
        }
    }

    /// Called synchronously after rechecking server state. Swap AOF last (the authoritative dataset).
    func commit(_ plan: Prepared) throws {
        guard try layout() == plan.items else { throw Failure.invalid("Persistence settings changed.") }
        guard let backup = plan.backup else {
            try fm.moveItem(at: plan.staging, to: plan.destination)
            return
        }
        let saved = root.appendingPathComponent(backup)
        try require(saved, .typeDirectory)
        func exchange(_ item: String) throws {
            guard renamex_np(plan.staging.appendingPathComponent(item).path,
                             directory.appendingPathComponent(item).path, UInt32(RENAME_SWAP)) == 0 else {
                throw Failure.invalid("Cannot replace \(item). Backup: \(backup).")
            }
        }
        try exchange("dump.rdb")
        if plan.items.contains("appendonlydir") {
            do { try exchange("appendonlydir") }
            catch {
                do { try exchange("dump.rdb") }
                catch { throw Failure.invalid("Rollback failed. Do not start the server. Recover from \(backup).") }
                throw error
            }
        }
    }
}
