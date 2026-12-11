import Foundation

struct HangarConfig: Codable, Equatable {
    enum DockerMode: String, Codable, CaseIterable { case colima, existing, none }
    /// runner: this Mac runs bays. monitor: this Mac only shows the runners of the organization.
    enum Mode: String, Codable { case runner, monitor }

    var mode: Mode = .runner
    var shareStats: Bool = true
    /// A monitor on the local network can start a Hangar update on this Mac.
    var remoteUpdate: Bool = true
    /// A monitor on the local network can change the number of bays on this Mac.
    var remoteBays: Bool = true

    var org: String = ""
    var machineName: String = ""
    var extraLabels: [String] = []
    var runnerGroupID: Int = 1
    var runnerGroupName: String = "Default"
    var dockerMode: DockerMode = .colima
    var dockerCPU: Int = 4
    var dockerMemoryGB: Int = 8
    var dockerDiskGB: Int = 100
    var sharedToolCache: Bool = true
    var setupComplete: Bool = false
    var slots: [String] = []
    var keepAwake: Bool = true
    var lidAwake: Bool = true
    var previousACSleep: Int = 1
    var autoCapacity: Bool = true
    var displayAwake: Bool = false
    var previousDisplaySleep: Int = 10

    init() {}

    /// Reads old config files too: a missing key keeps its default value.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = HangarConfig()
        mode = try c.decodeIfPresent(Mode.self, forKey: .mode) ?? d.mode
        shareStats = try c.decodeIfPresent(Bool.self, forKey: .shareStats) ?? d.shareStats
        remoteUpdate = try c.decodeIfPresent(Bool.self, forKey: .remoteUpdate) ?? d.remoteUpdate
        remoteBays = try c.decodeIfPresent(Bool.self, forKey: .remoteBays) ?? d.remoteBays
        org = try c.decodeIfPresent(String.self, forKey: .org) ?? d.org
        machineName = try c.decodeIfPresent(String.self, forKey: .machineName) ?? d.machineName
        extraLabels = try c.decodeIfPresent([String].self, forKey: .extraLabels) ?? d.extraLabels
        runnerGroupID = try c.decodeIfPresent(Int.self, forKey: .runnerGroupID) ?? d.runnerGroupID
        runnerGroupName = try c.decodeIfPresent(String.self, forKey: .runnerGroupName) ?? d.runnerGroupName
        dockerMode = try c.decodeIfPresent(DockerMode.self, forKey: .dockerMode) ?? d.dockerMode
        dockerCPU = try c.decodeIfPresent(Int.self, forKey: .dockerCPU) ?? d.dockerCPU
        dockerMemoryGB = try c.decodeIfPresent(Int.self, forKey: .dockerMemoryGB) ?? d.dockerMemoryGB
        dockerDiskGB = try c.decodeIfPresent(Int.self, forKey: .dockerDiskGB) ?? d.dockerDiskGB
        sharedToolCache = try c.decodeIfPresent(Bool.self, forKey: .sharedToolCache) ?? d.sharedToolCache
        setupComplete = try c.decodeIfPresent(Bool.self, forKey: .setupComplete) ?? d.setupComplete
        slots = try c.decodeIfPresent([String].self, forKey: .slots) ?? d.slots
        keepAwake = try c.decodeIfPresent(Bool.self, forKey: .keepAwake) ?? d.keepAwake
        lidAwake = try c.decodeIfPresent(Bool.self, forKey: .lidAwake) ?? d.lidAwake
        previousACSleep = try c.decodeIfPresent(Int.self, forKey: .previousACSleep) ?? d.previousACSleep
        autoCapacity = try c.decodeIfPresent(Bool.self, forKey: .autoCapacity) ?? d.autoCapacity
        displayAwake = try c.decodeIfPresent(Bool.self, forKey: .displayAwake) ?? d.displayAwake
        previousDisplaySleep = try c.decodeIfPresent(Int.self, forKey: .previousDisplaySleep) ?? d.previousDisplaySleep
    }

    /// Custom labels. GitHub adds self-hosted, macOS and ARM64 itself.
    var labels: [String] {
        var l = extraLabels
        if dockerMode != .none && !l.contains("docker") { l.insert("docker", at: 0) }
        return l
    }
    var allLabels: [String] { ["self-hosted", "macOS", "ARM64"] + labels }

    func slotName(_ index: Int) -> String { "\(machineName)-\(index)" }

    static func load() -> HangarConfig {
        guard let data = FileManager.default.contents(atPath: Paths.config),
              let c = try? JSONDecoder().decode(HangarConfig.self, from: data) else { return HangarConfig() }
        return c
    }

    func save() {
        Paths.ensure()
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(self) { try? data.write(to: URL(fileURLWithPath: Paths.config)) }
    }
}
