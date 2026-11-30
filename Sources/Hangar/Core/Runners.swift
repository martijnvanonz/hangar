import Foundation
import Observation

struct JobRecord: Identifiable, Hashable {
    var id: String { "\(finished.timeIntervalSince1970)-\(name)" }
    let name: String
    let started: Date?
    let finished: Date
    let result: String
    var succeeded: Bool { result == "Succeeded" }
    var failed: Bool { result == "Failed" }
}

@MainActor @Observable
final class RunnerSlot: Identifiable {
    enum State { case busy, idle, starting, stopped, offline, installing, error }

    let name: String
    var index: Int = 1
    nonisolated var id: String { name }

    var loaded = false
    var pid: Int?
    var installing = false
    var installStep: String?

    var ghStatus: String?
    var ghBusy = false
    var ghID: Int?

    var currentJob: String?
    var jobStarted: Date?
    var repo: String?
    var listening = false
    var history: [JobRecord] = []

    var cpu: Double = 0
    var memMB: Double = 0

    init(name: String) { self.name = name }

    nonisolated var dir: String { Paths.runners + "/" + name }
    nonisolated var label: String { "com.hangar.runner." + name }
    nonisolated var logPath: String { dir + "/hangar.log" }

    var state: State {
        if installing { return .installing }
        if !loaded { return .stopped }
        if pid == nil { return .error }
        if ghBusy || currentJob != nil { return .busy }
        if ghStatus == "offline" && !listening { return .starting }
        if ghStatus == "online" || listening { return .idle }
        return .starting
    }
}

enum RunnerLog {
    struct Parsed {
        var history: [JobRecord] = []
        var current: String?
        var started: Date?
        var listening = false
    }

    static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss'Z'"
        return f
    }()

    static func tail(_ path: String, bytes: UInt64 = 256_000) -> String {
        guard let h = FileHandle(forReadingAtPath: path) else { return "" }
        defer { try? h.close() }
        let end = (try? h.seekToEnd()) ?? 0
        try? h.seek(toOffset: end > bytes ? end - bytes : 0)
        return String(decoding: h.readDataToEndOfFile(), as: UTF8.self)
    }

    /// Reads the lines the runner prints: "<stamp>: Running job: X", "<stamp>: Job X completed with result: Y",
    /// "<stamp>: Listening for Jobs".
    static func parse(_ path: String) -> Parsed {
        var p = Parsed()
        for line in tail(path).split(separator: "\n") {
            guard line.count > 22, let date = stamp.date(from: String(line.prefix(20))) else { continue }
            let rest = line.dropFirst(22)
            if rest.hasPrefix("Running job: ") {
                p.current = String(rest.dropFirst(13))
                p.started = date
                p.listening = false
            } else if rest.hasPrefix("Job "), let r = rest.range(of: " completed with result: ") {
                let name = String(rest[rest.index(rest.startIndex, offsetBy: 4)..<r.lowerBound])
                p.history.append(JobRecord(name: name, started: p.current == name ? p.started : nil, finished: date, result: String(rest[r.upperBound...])))
                p.current = nil
                p.started = nil
                p.listening = true
            } else if rest.hasPrefix("Listening for Jobs") {
                p.listening = true
                p.current = nil
                p.started = nil
            }
        }
        if p.history.count > 60 { p.history = Array(p.history.suffix(60)) }
        return p
    }

    /// The repository of the newest job: the runner keeps _work/_PipelineMapping/<owner>/<repo>.
    static func latestRepo(_ dir: String) -> String? {
        let base = dir + "/_work/_PipelineMapping"
        let fm = FileManager.default
        var best: (String, Date)?
        for owner in (try? fm.contentsOfDirectory(atPath: base)) ?? [] {
            for repo in (try? fm.contentsOfDirectory(atPath: base + "/" + owner)) ?? [] {
                let f = base + "/\(owner)/\(repo)/PipelineFolder.json"
                if let d = (try? fm.attributesOfItem(atPath: f))?[.modificationDate] as? Date, d > (best?.1 ?? .distantPast) {
                    best = ("\(owner)/\(repo)", d)
                }
            }
        }
        return best?.0
    }
}

enum RunnerInstaller {
    static func latestPackage(token: String?) async throws -> (asset: GitHubAPI.Release.Asset, version: String) {
        let rel = try await GitHubAPI.latestRelease("actions/runner", token: token)
        guard let a = rel.assets.first(where: { $0.name.hasPrefix("actions-runner-osx-arm64-") && $0.name.hasSuffix(".tar.gz") }) else {
            throw HangarError("No macOS ARM64 package in runner release \(rel.tag_name).")
        }
        return (a, rel.tag_name)
    }

    static func ensurePackage(token: String?, progress: @escaping (Double) -> Void) async throws -> String {
        let (asset, _) = try await latestPackage(token: token)
        return try await Downloader.asset(asset, progress: progress)
    }

    /// The runner reads .env and .path from its own folder when it starts.
    static func writeEnvironment(dir: String, config: HangarConfig) throws {
        var env: [String] = ["LANG=en_US.UTF-8", "HANGAR=1", "CI_COMPOSER_CACHE=\(Paths.composerCache)"]
        if config.dockerMode == .colima { env.append("DOCKER_HOST=unix://\(Paths.dockerSock)") }
        if config.sharedToolCache {
            env.append("AGENT_TOOLSDIRECTORY=\(Paths.toolCache)")
            env.append("RUNNER_TOOL_CACHE=\(Paths.toolCache)")
        }
        try (env.joined(separator: "\n") + "\n").write(toFile: dir + "/.env", atomically: true, encoding: .utf8)
        try (Paths.searchPath + "\n").write(toFile: dir + "/.path", atomically: true, encoding: .utf8)
    }

    static func agentEnvironment(_ config: HangarConfig) -> [String: String] {
        var e = ["PATH": Paths.searchPath, "LANG": "en_US.UTF-8", "HOME": Paths.home]
        if config.dockerMode == .colima { e["DOCKER_HOST"] = "unix://\(Paths.dockerSock)" }
        return e
    }

    static func writeAgent(name: String, config: HangarConfig) throws {
        let dir = Paths.runners + "/" + name
        try Launchd.write(label: "com.hangar.runner." + name, program: [dir + "/run.sh"], cwd: dir, log: dir + "/hangar.log", env: agentEnvironment(config))
    }

    /// Unpacks, registers with GitHub and starts one runner. Safe to run again: it replaces the old one.
    static func install(name: String, config: HangarConfig, token: String, package: String, step: @escaping (String) -> Void) async throws {
        let dir = Paths.runners + "/" + name
        let label = "com.hangar.runner." + name
        await Launchd.remove(label)
        step("Unpacking runner")
        try? FileManager.default.removeItem(atPath: dir)
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let tar = await Shell.run("/usr/bin/tar", ["-xzf", package, "-C", dir])
        guard tar.ok else { throw HangarError("Could not unpack the runner: \(tar.lastLines)") }

        step("Registering with GitHub")
        try await configure(dir: dir, name: name, config: config, token: token)

        step("Starting")
        try await start(name: name, config: config)
    }

    /// Registers the runner in dir with GitHub under name.
    static func configure(dir: String, name: String, config: HangarConfig, token: String) async throws {
        let reg = try await GitHubAPI(token: token).registrationToken(config.org)
        var args = ["--unattended", "--url", "https://github.com/\(config.org)", "--token", reg,
                    "--name", name, "--runnergroup", config.runnerGroupName, "--work", "_work", "--replace"]
        if !config.labels.isEmpty { args += ["--labels", config.labels.joined(separator: ",")] }
        let cfg = await Shell.run("/bin/bash", [dir + "/config.sh"] + args, cwd: dir)
        guard cfg.ok else { throw HangarError("Runner registration failed: \(cfg.lastLines)") }
    }

    static func start(name: String, config: HangarConfig) async throws {
        let dir = Paths.runners + "/" + name
        try writeEnvironment(dir: dir, config: config)
        try writeAgent(name: name, config: config)
        let r = await Launchd.load("com.hangar.runner." + name)
        guard r.ok else { throw HangarError("launchd could not start \(name): \(r.lastLines)") }
    }

    /// Removes the GitHub registration of the runner in dir. Falls back to the API and then deletes the local
    /// registration files, so config.sh accepts a new registration.
    static func unregister(dir: String, config: HangarConfig, token: String, githubID: Int?) async {
        let api = GitHubAPI(token: token)
        var removed = false
        if let rm = try? await api.removeToken(config.org), Paths.exists(dir + "/config.sh") {
            removed = await Shell.run("/bin/bash", [dir + "/config.sh", "remove", "--token", rm], cwd: dir).ok
        }
        if !removed {
            if let id = githubID { try? await api.deleteRunner(config.org, id: id) }
            for f in [".runner", ".credentials", ".credentials_rsaparams"] { try? FileManager.default.removeItem(atPath: dir + "/" + f) }
        }
    }

    /// Gives a runner a new name and keeps its folder (work folder, log, history).
    static func rename(from old: String, to new: String, config: HangarConfig, token: String, githubID: Int?, step: @escaping (String) -> Void) async throws {
        let oldDir = Paths.runners + "/" + old
        let newDir = Paths.runners + "/" + new
        step("Stopping")
        await Launchd.remove("com.hangar.runner." + old)
        step("Removing the old name from GitHub")
        await unregister(dir: oldDir, config: config, token: token, githubID: githubID)
        step("Renaming the folder")
        let fm = FileManager.default
        if fm.fileExists(atPath: newDir) { try fm.removeItem(atPath: newDir) }
        try fm.moveItem(atPath: oldDir, toPath: newDir)
        step("Registering as \(new)")
        try await configure(dir: newDir, name: new, config: config, token: token)
        step("Starting")
        try await start(name: new, config: config)
    }

    /// Stops the runner, removes it from GitHub and deletes its folder.
    static func uninstall(name: String, config: HangarConfig, token: String?, githubID: Int?) async {
        let dir = Paths.runners + "/" + name
        await Launchd.remove("com.hangar.runner." + name)
        if let token {
            var removed = false
            if let rm = try? await GitHubAPI(token: token).removeToken(config.org), Paths.exists(dir + "/config.sh") {
                removed = await Shell.run("/bin/bash", [dir + "/config.sh", "remove", "--token", rm], cwd: dir).ok
            }
            if !removed, let id = githubID { try? await GitHubAPI(token: token).deleteRunner(config.org, id: id) }
        }
        try? FileManager.default.removeItem(atPath: dir)
    }
}
