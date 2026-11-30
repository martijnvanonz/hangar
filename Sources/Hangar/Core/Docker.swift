import Foundation
import Observation

@MainActor @Observable
final class DockerController {
    var mode: HangarConfig.DockerMode = .none
    var running = false
    var version: String?
    var colimaVersion: String?
    var cpus: Int?
    var memGB: Double?
    var containersRunning = 0
    var images: Int64 = 0
    var buildCache: Int64 = 0
    var volumes: Int64 = 0
    var containers: Int64 = 0
    var reclaimable: Int64 = 0
    var operation: String?
    var lastError: String?

    static let label = "com.hangar.colima"
    static var colima: String { Paths.bin + "/colima" }
    static var cli: String {
        for p in [Paths.bin + "/docker", "/usr/local/bin/docker", "/opt/homebrew/bin/docker", "/Applications/Docker.app/Contents/Resources/bin/docker"]
        where FileManager.default.isExecutableFile(atPath: p) { return p }
        return Paths.bin + "/docker"
    }

    static func env(_ mode: HangarConfig.DockerMode) -> [String: String] {
        mode == .colima ? ["DOCKER_HOST": "unix://\(Paths.dockerSock)"] : [:]
    }

    var totalSize: Int64 { images + buildCache + volumes + containers }

    func refresh(config: HangarConfig) async {
        mode = config.dockerMode
        guard mode != .none else { running = false; return }
        let env = Self.env(mode)
        let info = await Shell.run(Self.cli, ["info", "--format", "{{.ServerVersion}}|{{.NCPU}}|{{.MemTotal}}|{{.ContainersRunning}}"], env: env)
        let parts = info.out.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "|")
        running = info.ok && parts.count == 4
        guard running else { return }
        version = String(parts[0])
        cpus = Int(parts[1])
        memGB = (Double(parts[2]) ?? 0) / 1_073_741_824
        containersRunning = Int(parts[3]) ?? 0
        if mode == .colima, colimaVersion == nil {
            let v = await Shell.run(Self.colima, ["version"])
            colimaVersion = v.out.split(separator: "\n").first?.split(separator: " ").last.map(String.init)
        }
        let df = await Shell.run(Self.cli, ["system", "df", "--format", "{{.Type}}|{{.Size}}|{{.Reclaimable}}"], env: env)
        var rec: Int64 = 0
        for line in df.out.split(separator: "\n") {
            let c = line.split(separator: "|")
            guard c.count == 3 else { continue }
            let size = Self.parseSize(String(c[1]))
            rec += Self.parseSize(String(c[2]))
            switch c[0] {
            case "Images": images = size
            case "Build Cache": buildCache = size
            case "Local Volumes": volumes = size
            case "Containers": containers = size
            default: break
            }
        }
        reclaimable = rec
    }

    /// "1.234GB", "12kB", "3.1GB (40%)" -> bytes
    static func parseSize(_ s: String) -> Int64 {
        let t = s.split(separator: " ").first.map(String.init) ?? s
        let num = Double(t.prefix { $0.isNumber || $0 == "." }) ?? 0
        let unit = t.drop { $0.isNumber || $0 == "." }.uppercased()
        let mult: Double = switch unit {
        case "KB": 1e3
        case "MB": 1e6
        case "GB": 1e9
        case "TB": 1e12
        default: 1
        }
        return Int64(num * mult)
    }

    static func detectExisting() async -> Bool {
        for p in ["/usr/local/bin/docker", "/opt/homebrew/bin/docker", "/Applications/Docker.app/Contents/Resources/bin/docker"]
        where FileManager.default.isExecutableFile(atPath: p) {
            if await Shell.run(p, ["info", "--format", "{{.ServerVersion}}"]).ok { return true }
        }
        return false
    }

    // MARK: - Install Colima, Lima and the Docker CLI into ~/.hangar/tools

    static func installTools(token: String?, step: @escaping (String, Double?) -> Void) async throws {
        Paths.ensure()
        let fm = FileManager.default

        let lima = try await GitHubAPI.latestRelease("lima-vm/lima", token: token)
        guard let la = lima.assets.first(where: { $0.name.hasPrefix("lima-") && $0.name.hasSuffix("-Darwin-arm64.tar.gz") }) else {
            throw HangarError("No Lima package for Apple Silicon in \(lima.tag_name).")
        }
        let limaTar = try await Downloader.asset(la) { step("Downloading Lima \(lima.tag_name)", $0) }
        step("Unpacking Lima", nil)
        try? fm.removeItem(atPath: Paths.lima)
        try fm.createDirectory(atPath: Paths.lima, withIntermediateDirectories: true)
        let t = await Shell.run("/usr/bin/tar", ["-xzf", limaTar, "-C", Paths.lima])
        guard t.ok else { throw HangarError("Could not unpack Lima: \(t.lastLines)") }

        let colima = try await GitHubAPI.latestRelease("abiosoft/colima", token: token)
        guard let ca = colima.assets.first(where: { $0.name == "colima-Darwin-arm64" }) else {
            throw HangarError("No Colima binary for Apple Silicon in \(colima.tag_name).")
        }
        let cPath = try await Downloader.asset(ca) { step("Downloading Colima \(colima.tag_name)", $0) }
        try? fm.removeItem(atPath: Self.colima)
        try fm.copyItem(atPath: cPath, toPath: Self.colima)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: Self.colima)

        step("Finding the newest Docker CLI", nil)
        let index = "https://download.docker.com/mac/static/stable/aarch64/"
        let (data, _) = try await URLSession.shared.data(from: URL(string: index)!)
        let html = String(decoding: data, as: UTF8.self)
        let re = try NSRegularExpression(pattern: #"docker-(\d+)\.(\d+)\.(\d+)\.tgz"#)
        let ns = html as NSString
        let versions: [(String, [Int])] = re.matches(in: html, range: NSRange(location: 0, length: ns.length)).map { m in
            (ns.substring(with: m.range), (1...3).map { Int(ns.substring(with: m.range(at: $0))) ?? 0 })
        }
        guard let newest = versions.max(by: { $0.1.lexicographicallyPrecedes($1.1) }) else {
            throw HangarError("Could not find a Docker CLI download.")
        }
        let dTar = Paths.downloads + "/" + newest.0
        if !fm.fileExists(atPath: dTar) {
            try await Downloader.fetch(URL(string: index + newest.0)!, to: URL(fileURLWithPath: dTar)) { step("Downloading Docker CLI", $0) }
        }
        let tmp = Paths.downloads + "/docker-cli"
        try? fm.removeItem(atPath: tmp)
        try fm.createDirectory(atPath: tmp, withIntermediateDirectories: true)
        guard await Shell.run("/usr/bin/tar", ["-xzf", dTar, "-C", tmp]).ok else { throw HangarError("Could not unpack the Docker CLI.") }
        try? fm.removeItem(atPath: Paths.bin + "/docker")
        try fm.copyItem(atPath: tmp + "/docker/docker", toPath: Paths.bin + "/docker")
        try? fm.removeItem(atPath: tmp)

        // Compose and Buildx plugins. Kept when another Docker install already has them.
        try fm.createDirectory(atPath: Paths.cliPlugins, withIntermediateDirectories: true)
        for (repo, match, target) in [("docker/compose", "docker-compose-darwin-aarch64", "docker-compose"), ("docker/buildx", ".darwin-arm64", "docker-buildx")] {
            let dest = Paths.cliPlugins + "/" + target
            if fm.fileExists(atPath: dest) { continue }
            let rel = try await GitHubAPI.latestRelease(repo, token: token)
            guard let a = rel.assets.first(where: { $0.name == match || ($0.name.hasPrefix("buildx-") && $0.name.hasSuffix(match)) }) else { continue }
            let p = try await Downloader.asset(a) { step("Downloading \(target)", $0) }
            try fm.copyItem(atPath: p, toPath: dest)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dest)
        }
    }

    static func writeAgent(_ config: HangarConfig) throws {
        let program = [colima, "start", "--foreground",
                       "--cpus", "\(config.dockerCPU)", "--memory", "\(config.dockerMemoryGB)", "--disk", "\(config.dockerDiskGB)",
                       "--vm-type", "vz", "--mount-type", "virtiofs", "--mount", "\(Paths.home):w"]
        try Launchd.write(label: label, program: program, cwd: Paths.home, log: Paths.logs + "/colima.log",
                          env: ["PATH": Paths.searchPath, "HOME": Paths.home])
    }

    /// Starts Colima through launchd and waits until the Docker socket answers.
    static func startAndWait(_ config: HangarConfig, timeout: TimeInterval = 900, step: @escaping (String) -> Void) async throws {
        try writeAgent(config)
        let r = await Launchd.load(label)
        guard r.ok else { throw HangarError("launchd could not start Colima: \(r.lastLines)") }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await Shell.run(cli, ["info", "--format", "{{.ServerVersion}}"], env: env(.colima)).ok { return }
            let last = RunnerLog.tail(Paths.logs + "/colima.log", bytes: 4000).split(separator: "\n").last.map(String.init) ?? ""
            step(last.isEmpty ? "Booting the Docker VM" : String(last.suffix(90)))
            try await Task.sleep(for: .seconds(3))
        }
        throw HangarError("Docker did not start in \(Int(timeout / 60)) minutes. See \(Paths.logs)/colima.log.")
    }

    func start(_ config: HangarConfig) async {
        operation = "Starting"
        lastError = nil
        do { try await Self.startAndWait(config, timeout: 600) { _ in } } catch { lastError = error.localizedDescription }
        operation = nil
        await refresh(config: config)
    }

    func stop(_ config: HangarConfig) async {
        operation = "Stopping"
        await Launchd.unload(Self.label)
        _ = await Shell.run(Self.colima, ["stop"])
        operation = nil
        await refresh(config: config)
    }

    /// New CPU/memory/disk values need a stop and a start.
    func apply(_ config: HangarConfig) async {
        operation = "Applying"
        await Launchd.unload(Self.label)
        _ = await Shell.run(Self.colima, ["stop"])
        await start(config)
    }

    enum PruneKind { case buildCache, images, volumes }
    func prune(_ kind: PruneKind, config: HangarConfig) async {
        operation = "Cleaning"
        let env = Self.env(config.dockerMode)
        switch kind {
        case .buildCache: _ = await Shell.run(Self.cli, ["builder", "prune", "-af"], env: env)
        case .images: _ = await Shell.run(Self.cli, ["image", "prune", "-af"], env: env)
        case .volumes: _ = await Shell.run(Self.cli, ["volume", "prune", "-af"], env: env)
        }
        operation = nil
        await refresh(config: config)
    }
}
