import Foundation
import Security

struct HangarError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser.path
    static let root = home + "/.hangar"
    static let runners = root + "/runners"
    static let tools = root + "/tools"
    static let bin = tools + "/bin"
    static let lima = tools + "/lima"
    static let limaBin = lima + "/bin"
    static let cache = root + "/cache"
    static let toolCache = cache + "/toolcache"
    static let composerCache = cache + "/composer"
    static let downloads = root + "/downloads"
    static let logs = root + "/logs"
    static let config = root + "/config.json"
    static let launchAgents = home + "/Library/LaunchAgents"
    static let dockerSock = home + "/.colima/default/docker.sock"
    static let cliPlugins = home + "/.docker/cli-plugins"

    static var searchPath: String {
        [bin, limaBin, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"].joined(separator: ":")
    }

    static func ensure() {
        for dir in [root, runners, bin, cache, toolCache, composerCache, downloads, logs, launchAgents] {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }
    }

    static func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }
}

struct ShellResult {
    let status: Int32
    let out: String
    var ok: Bool { status == 0 }
    var lastLines: String { out.split(separator: "\n").suffix(6).joined(separator: "\n") }
}

enum Shell {
    static func run(_ exe: String, _ args: [String], cwd: String? = nil, env: [String: String] = [:]) async -> ShellResult {
        await withCheckedContinuation { (cont: CheckedContinuation<ShellResult, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: exe)
                p.arguments = args
                if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
                var e = ProcessInfo.processInfo.environment
                e["PATH"] = Paths.searchPath
                for (k, v) in env { e[k] = v }
                p.environment = e
                let pipe = Pipe()
                p.standardOutput = pipe
                p.standardError = pipe
                p.standardInput = FileHandle.nullDevice
                do { try p.run() } catch {
                    cont.resume(returning: ShellResult(status: -1, out: error.localizedDescription))
                    return
                }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                p.waitUntilExit()
                cont.resume(returning: ShellResult(status: p.terminationStatus, out: String(decoding: data, as: UTF8.self)))
            }
        }
    }
}

/// Wraps launchctl for per-user LaunchAgents (gui/<uid> domain).
enum Launchd {
    static var domain: String { "gui/\(getuid())" }
    static func plistPath(_ label: String) -> String { Paths.launchAgents + "/\(label).plist" }

    static func write(label: String, program: [String], cwd: String?, log: String, env: [String: String]) throws {
        var dict: [String: Any] = [
            "Label": label,
            "ProgramArguments": program,
            "RunAtLoad": true,
            "KeepAlive": true,
            "ThrottleInterval": 15,
            "ProcessType": "Interactive",
            "StandardOutPath": log,
            "StandardErrorPath": log,
            "EnvironmentVariables": env,
        ]
        if let cwd { dict["WorkingDirectory"] = cwd }
        let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
        try FileManager.default.createDirectory(atPath: Paths.launchAgents, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: plistPath(label)))
    }

    /// Enables the agent and (re)loads it. Retries, because a bootout right before can still be running.
    @discardableResult
    static func load(_ label: String) async -> ShellResult {
        _ = await Shell.run("/bin/launchctl", ["enable", "\(domain)/\(label)"])
        _ = await Shell.run("/bin/launchctl", ["bootout", "\(domain)/\(label)"])
        var last = ShellResult(status: -1, out: "")
        for _ in 0..<6 {
            last = await Shell.run("/bin/launchctl", ["bootstrap", domain, plistPath(label)])
            if last.ok { return last }
            try? await Task.sleep(for: .seconds(1))
        }
        return last
    }

    /// Stops the agent and keeps it stopped after the next login.
    static func unload(_ label: String) async {
        _ = await Shell.run("/bin/launchctl", ["bootout", "\(domain)/\(label)"])
        _ = await Shell.run("/bin/launchctl", ["disable", "\(domain)/\(label)"])
    }

    static func restart(_ label: String) async {
        _ = await Shell.run("/bin/launchctl", ["kickstart", "-k", "\(domain)/\(label)"])
    }

    static func remove(_ label: String) async {
        _ = await Shell.run("/bin/launchctl", ["bootout", "\(domain)/\(label)"])
        _ = await Shell.run("/bin/launchctl", ["enable", "\(domain)/\(label)"])
        try? FileManager.default.removeItem(atPath: plistPath(label))
    }

    /// label -> pid (nil when loaded but not running)
    static func list(prefix: String) async -> [String: Int?] {
        let r = await Shell.run("/bin/launchctl", ["list"])
        var out: [String: Int?] = [:]
        for line in r.out.split(separator: "\n") {
            let cols = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard cols.count >= 3, cols[2].hasPrefix(prefix) else { continue }
            out[String(cols[2])] = Int(cols[0])
        }
        return out
    }
}

/// The GitHub token in ~/.hangar/token (mode 600). A file, not the Keychain: an ad-hoc signed app
/// changes its signature with every update, and the Keychain would then ask for the password each time.
enum TokenStore {
    static var path: String { Paths.root + "/token" }

    static func read() -> String? {
        if let s = try? String(contentsOfFile: path, encoding: .utf8) {
            let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty { return t }
        }
        // Older builds kept the token in the Keychain. Move it once.
        if let k = Keychain.read() {
            if save(k) { Keychain.delete() }
            return k
        }
        return nil
    }

    @discardableResult
    static func save(_ token: String) -> Bool {
        Paths.ensure()
        let fm = FileManager.default
        guard fm.createFile(atPath: path, contents: Data(token.utf8), attributes: [.posixPermissions: 0o600]) else { return false }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        return true
    }

    static func delete() {
        try? FileManager.default.removeItem(atPath: path)
        Keychain.delete()
    }
}

enum Keychain {
    static let service = "Hangar GitHub token"
    static let account = "github"

    @discardableResult
    static func save(_ token: String) -> Bool {
        delete()
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(token.utf8),
        ]
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }

    static func read() -> String? {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete() {
        let q: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(q as CFDictionary)
    }
}

/// One ps snapshot, used to sum CPU and memory over each runner's process tree.
struct ProcessTable {
    struct Row { let ppid: Int; let cpu: Double; let rssKB: Double }
    var rows: [Int: Row] = [:]
    var children: [Int: [Int]] = [:]

    static func snapshot() async -> ProcessTable {
        let r = await Shell.run("/bin/ps", ["-axo", "pid=,ppid=,pcpu=,rss="])
        var t = ProcessTable()
        for line in r.out.split(separator: "\n") {
            let c = line.split(separator: " ", omittingEmptySubsequences: true)
            guard c.count >= 4, let pid = Int(c[0]), let ppid = Int(c[1]) else { continue }
            t.rows[pid] = Row(ppid: ppid, cpu: Double(c[2]) ?? 0, rssKB: Double(c[3]) ?? 0)
            t.children[ppid, default: []].append(pid)
        }
        return t
    }

    func usage(root: Int) -> (cpu: Double, memMB: Double) {
        var cpu = 0.0, mem = 0.0
        var stack = [root]
        var seen = Set<Int>()
        while let pid = stack.popLast() {
            guard seen.insert(pid).inserted else { continue }
            if let r = rows[pid] { cpu += r.cpu; mem += r.rssKB / 1024 }
            stack.append(contentsOf: children[pid] ?? [])
        }
        return (cpu, mem)
    }
}

enum Fmt {
    static func bytes(_ b: Int64) -> String {
        b <= 0 ? "0 B" : ByteCountFormatter.string(fromByteCount: b, countStyle: .file)
    }
    static func gb(_ v: Double) -> String { String(format: v >= 100 ? "%.0f GB" : "%.1f GB", v) }
    static func elapsed(_ s: TimeInterval) -> String {
        let t = Int(max(0, s))
        return t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%02d:%02d", t / 60, t % 60)
    }
    static func ago(_ d: Date?) -> String {
        guard let d else { return "" }
        if abs(d.timeIntervalSinceNow) < 15 { return "just now" }
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f.localizedString(for: d, relativeTo: Date())
    }
}
