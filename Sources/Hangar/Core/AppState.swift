import Foundation
import Observation
import ServiceManagement

@MainActor @Observable
final class AppState {
    static let shared = AppState()

    var config = HangarConfig.load()
    var slots: [RunnerSlot] = []
    let host = HostMonitor()
    let docker = DockerController()
    let caches = CacheController()
    let updater = Updater()
    let capacity = CapacityController()
    let fleet = FleetController()
    @ObservationIgnored private let statsServer = StatsServer()
    @ObservationIgnored private let hardware = HardwareProbe.info()
    var operation: String?
    /// Why the last change of the bays did not work. Monitors show it too.
    var bayError: String?
    var lastError: String?
    var githubError: String?
    var power: PowerManager.Status?
    var battery: BatteryStatus?
    var lastGitHubSync: Date?
    @ObservationIgnored var token: String?
    let demo = ProcessInfo.processInfo.environment["HANGAR_DEMO"] == "1"
    @ObservationIgnored private var started = false

    var busyCount: Int { slots.filter { $0.state == .busy }.count }
    var readyCount: Int { slots.filter { $0.state == .idle }.count }
    var showDashboard: Bool { config.setupComplete || demo }
    var isMonitor: Bool { config.mode == .monitor }

    func start() async {
        guard !started else { return }
        started = true
        Paths.ensure()
        host.start()
        // A monitor also finds updates for the runner Macs, so it looks more often.
        updater.startLoop { [weak self] in self?.isMonitor == true ? 15 * 60 : 6 * 3600 }
        if demo {
            let env = ProcessInfo.processInfo.environment
            if env["HANGAR_MODE"] == "monitor" {
                DemoData.applyMonitor(self)
                // HANGAR_DEMO_NET=1: real discovery on the network in place of the sample stats.
                if env["HANGAR_DEMO_NET"] == "1" { fleet.peers.peers = [:]; fleet.peers.start(org: config.org) }
            } else {
                DemoData.apply(self)
                // HANGAR_DEMO_NET=1: shares the stats of this Mac under the sample name.
                if env["HANGAR_DEMO_NET"] == "1" { Task { await statsLoop() } }
            }
            return
        }
        if config.setupComplete { token = TokenStore.read() }
        Task { await statsLoop() }
        if isMonitor {
            if config.setupComplete { fleet.peers.start(org: config.org) }
            Task { await loop() }
            return
        }
        capacity.load()
        Task { power = await PowerManager.status(); battery = await BatteryReader.read() }
        rebuildSlots()
        Task { await loop() }
    }

    func rebuildSlots() {
        let old = Dictionary(uniqueKeysWithValues: slots.map { ($0.name, $0) })
        slots = config.slots.enumerated().map { i, name in
            let s = old[name] ?? RunnerSlot(name: name)
            s.index = i + 1
            return s
        }
    }

    private func loop() async {
        var tick = 0
        while true {
            if config.setupComplete && isMonitor {
                if tick % 3 == 0, let token { await fleet.refresh(org: config.org, token: token) }
            } else if config.setupComplete {
                await refreshLocal()
                if tick % 3 == 0 { await refreshGitHub() }
                if tick % 3 == 1 { await docker.refresh(config: config) }
                if tick % 60 == 2 { await caches.refresh(slots: config.slots) }
                if tick % 12 == 0 { power = await PowerManager.status(); battery = await BatteryReader.read() }
                if tick % 12 == 6 { await capacity.tick(self) }
            }
            tick += 1
            try? await Task.sleep(for: .seconds(5))
        }
    }

    /// Runner mode: keeps the local network service in step with the settings and gives it new numbers.
    private func statsLoop() async {
        while true {
            let want = !isMonitor && config.setupComplete && config.shareStats && !config.machineName.isEmpty
            if want {
                if statsServer.onUpdate == nil { statsServer.onUpdate = { [weak self] in self?.remoteUpdateAsked() } }
                if statsServer.onBays == nil { statsServer.onBays = { [weak self] n in
                    guard let self else { return "Hangar is not ready." }
                    return self.remoteBaysAsked(n)
                } }
                if statsServer.name != config.machineName {
                    statsServer.stop()
                    statsServer.start(name: config.machineName)
                }
                statsServer.update(statsSnapshot())
            } else if statsServer.name != nil {
                statsServer.stop()
            }
            try? await Task.sleep(for: .seconds(3))
        }
    }

    private func statsSnapshot() -> PeerStats {
        PeerStats(machine: config.machineName, org: config.org, version: "\(updater.current)", chip: hardware.chip, cores: hardware.totalCores,
                  cpu: host.cpu, memUsedGB: host.memUsedGB, memTotalGB: host.memTotalGB, pressure: host.pressure,
                  diskFreeGB: host.diskFreeGB, diskTotalGB: host.diskTotalGB,
                  docker: config.dockerMode == .none ? "off" : (docker.running ? "running" : "stopped"),
                  containers: docker.containersRunning,
                  bays: slots.map { PeerStats.Bay(name: $0.name, cpu: $0.cpu, memMB: $0.memMB) },
                  latest: updater.available ? updater.latest : nil, updating: updater.installing,
                  // An update restarts Hangar, so it must not stop a change of the bays halfway.
                  canUpdate: config.remoteUpdate && operation == nil,
                  maxBays: config.remoteBays ? remoteMaxBays : nil, operation: operation, bayError: bayError)
    }

    /// The safe maximum. A Mac that has more bays already can keep them.
    private var remoteMaxBays: Int { max(CapacityController.maxBays(hardware), config.slots.count) }

    /// A monitor asked for another number of bays. Returns why Hangar does not do it, or nil when the change starts.
    private func remoteBaysAsked(_ n: Int) -> String? {
        guard config.remoteBays else { return "This Mac does not let a monitor change its bays. See Settings on that Mac." }
        guard (1...remoteMaxBays).contains(n) else { return "This Mac can have 1 to \(remoteMaxBays) bays." }
        guard !updater.installing else { return "Hangar updates on this Mac. Try again in a minute." }
        guard operation == nil else { return "Another change is in progress on this Mac." }
        guard demo || token != nil else { return "This Mac has no GitHub token." }
        guard n != slots.count else { return nil }
        // Set here, so that a second request cannot start before the task runs.
        operation = "Changing bays"
        Task {
            operation = nil
            await setBayCount(n, byHand: true)
        }
        statsServer.update(statsSnapshot())
        return nil
    }

    /// A monitor asked for the update. Hangar installs only the newest official release, the same as the Update button.
    private func remoteUpdateAsked() {
        guard config.remoteUpdate, !updater.installing, operation == nil else { return }
        if demo { print("HANGAR_REMOTE_UPDATE asked"); return }
        Task {
            await updater.check()
            if updater.available { await updater.install() }
        }
    }

    func refreshLocal() async {
        let agents = await Launchd.list(prefix: "com.hangar.runner.")
        let procs = await ProcessTable.snapshot()
        for s in slots where !s.installing {
            let entry = agents[s.label]
            s.loaded = entry != nil
            s.pid = entry ?? nil
            if let pid = s.pid {
                let u = procs.usage(root: pid)
                s.cpu = u.cpu
                s.memMB = u.memMB
            } else {
                s.cpu = 0
                s.memMB = 0
            }
            let path = s.logPath, dir = s.dir
            let (parsed, repo) = await Task.detached { (RunnerLog.parse(path), RunnerLog.latestRepo(dir)) }.value
            s.history = parsed.history
            s.currentJob = parsed.current
            s.jobStarted = parsed.started
            s.listening = parsed.listening
            s.repo = repo
        }
    }

    func refreshGitHub() async {
        guard let token, !config.org.isEmpty else { return }
        do {
            let list = try await GitHubAPI(token: token).runners(config.org)
            let map = Dictionary(list.map { ($0.name, $0) }, uniquingKeysWith: { a, _ in a })
            for s in slots {
                if let r = map[s.name] {
                    s.ghStatus = r.status
                    s.ghBusy = r.busy
                    s.ghID = r.id
                } else {
                    s.ghStatus = "missing"
                    s.ghBusy = false
                }
            }
            githubError = nil
            lastGitHubSync = Date()
        } catch {
            githubError = error.localizedDescription
        }
    }

    // MARK: - Actions

    func finishSetup(_ c: HangarConfig, token: String) {
        self.token = token
        config = c
        config.setupComplete = true
        config.save()
        rebuildSlots()
        if !started { Task { await start() } } else { Task { await refreshLocal(); await refreshGitHub(); await docker.refresh(config: config); await caches.refresh(slots: config.slots) } }
        // start() already runs the one refresh loop.
    }

    /// Monitor mode needs only the organization and a token that can read.
    func finishMonitorSetup(org: String, token: String) {
        TokenStore.save(token)
        self.token = token
        var c = HangarConfig()
        c.mode = .monitor
        c.org = org
        c.setupComplete = true
        config = c
        config.save()
        slots = []
        fleet.reset()
        fleet.peers.start(org: org)
        Task { await fleet.refresh(org: org, token: token) }
    }

    /// Leaves monitor mode and returns to setup. It changes nothing on GitHub.
    func leaveMonitor() {
        fleet.peers.stop()
        fleet.reset()
        TokenStore.delete()
        token = nil
        config = HangarConfig()
        config.save()
    }

    func startSlot(_ s: RunnerSlot) async {
        let r = await Launchd.load(s.label)
        if !r.ok { lastError = "Could not start \(s.name): \(r.lastLines)" }
        await refreshLocal()
    }

    func stopSlot(_ s: RunnerSlot) async {
        await Launchd.unload(s.label)
        await refreshLocal()
    }

    func restartSlot(_ s: RunnerSlot) async {
        if s.loaded { await Launchd.restart(s.label) } else { _ = await Launchd.load(s.label) }
        try? await Task.sleep(for: .seconds(1))
        await refreshLocal()
    }

    func startAll() async { for s in slots where !s.loaded { await startSlot(s) } }
    func stopAll() async { for s in slots where s.loaded { await stopSlot(s) } }

    /// Waits until the bay runs no job, as this Mac and as GitHub see it.
    private func waitUntilFree(_ s: RunnerSlot) async {
        while true {
            await refreshLocal()
            if s.currentJob == nil || !s.loaded { await refreshGitHub() }
            if s.state != .busy { break }
            s.installStep = "Hangar removes this bay after the job"
            operation = "Waits for the job on \(s.name) to end"
            try? await Task.sleep(for: .seconds(5))
        }
        s.installStep = nil
    }

    /// Adds bays at the end or removes them from the end. A bay that runs a job is removed after the job.
    func setBayCount(_ n: Int, byHand: Bool = false) async {
        guard operation == nil, n != slots.count, n >= 0 else { return }
        if demo { await demoBayCount(n); return }
        guard let token else { return }
        let before = config.slots.count
        lastError = nil
        bayError = nil
        if n > slots.count {
            operation = "Adding bays"
            do {
                let pkg = try await RunnerInstaller.ensurePackage(token: token) { _ in }
                for i in (slots.count + 1)...n {
                    operation = "Adding bay \(i)"
                    let name = config.slotName(i)
                    let slot = RunnerSlot(name: name)
                    slot.index = i
                    slot.installing = true
                    slots.append(slot)
                    try await RunnerInstaller.install(name: name, config: config, token: token, package: pkg) { slot.installStep = $0 }
                    slot.installing = false
                    config.slots.append(name)
                    config.save()
                }
            } catch {
                lastError = error.localizedDescription
                bayError = lastError
            }
        } else {
            operation = "Removing bays"
            for s in slots.suffix(slots.count - n).reversed() {
                await waitUntilFree(s)
                operation = "Removing \(s.name)"
                s.installing = true
                s.installStep = "Removing"
                await RunnerInstaller.uninstall(name: s.name, config: config, token: token, githubID: s.ghID)
                config.slots.removeAll { $0 == s.name }
                config.save()
            }
        }
        if byHand { capacity.recordManual(from: before, to: config.slots.count) }
        rebuildSlots()
        operation = nil
        await refreshLocal()
        await refreshGitHub()
    }

    /// Sample data: shows the steps and changes nothing on the Mac or on GitHub.
    private func demoBayCount(_ n: Int) async {
        while slots.count != n {
            let add = n > slots.count
            operation = add ? "Adding bay \(slots.count + 1)" : "Removing \(slots.last?.name ?? "")"
            try? await Task.sleep(for: .seconds(4))
            if add { config.slots.append(config.slotName(slots.count + 1)) } else { config.slots.removeLast() }
            rebuildSlots()
        }
        operation = nil
    }

    /// Renames all bays one at a time: waits until a bay is idle, then re-registers it under the new name.
    /// Returns an error text, or nil.
    func renameMac(to raw: String) async -> String? {
        let new = HardwareProbe.sanitize(raw)
        guard let token else { return "No GitHub token. Add one in Settings." }
        guard operation == nil else { return "Another change is in progress. Try again when it is complete." }
        guard !new.isEmpty else { return "Use letters and numbers for the name." }
        guard new != config.machineName else { return "This is already the name." }
        let wanted = Set(slots.map { "\(new)-\($0.index)" })
        if let others = try? await GitHubAPI(token: token).runners(config.org),
           let clash = others.first(where: { wanted.contains($0.name) }) {
            return "A runner named \(clash.name) already exists on GitHub. Choose another name."
        }
        lastError = nil
        operation = "Renaming bays"
        defer { operation = nil }
        for (i, slot) in slots.enumerated() {
            while slot.state == .busy {
                slot.installStep = "Waits for its job to end"
                try? await Task.sleep(for: .seconds(5))
                await refreshLocal()
            }
            await refreshGitHub()
            if slot.ghBusy { slot.installStep = nil; return "\(slot.name) got a new job. Click Rename again later; renamed bays keep their new name." }
            slot.installing = true
            let newName = "\(new)-\(slot.index)"
            do {
                try await RunnerInstaller.rename(from: slot.name, to: newName, config: config, token: token, githubID: slot.ghID) { slot.installStep = $0 }
            } catch {
                slot.installing = false
                lastError = "Rename of \(slot.name) failed: \(error.localizedDescription)"
                rebuildSlots()
                return lastError
            }
            config.slots[i] = newName
            config.save()
        }
        config.machineName = new
        config.save()
        rebuildSlots()
        await refreshLocal()
        await refreshGitHub()
        return nil
    }

    /// Writes .env/.path and agents again (after a change of Docker mode or cache setting) and restarts idle bays.
    func reapplyEnvironment() async {
        for s in slots {
            try? RunnerInstaller.writeEnvironment(dir: s.dir, config: config)
            try? RunnerInstaller.writeAgent(name: s.name, config: config)
            if s.loaded && s.state != .busy { _ = await Launchd.load(s.label) }
        }
        await refreshLocal()
    }

    func replaceToken(_ t: String) async -> String? {
        do {
            _ = try await GitHubAPI(token: t).runners(config.org)
            TokenStore.save(t)
            token = t
            if isMonitor { await fleet.refresh(org: config.org, token: t) } else { await refreshGitHub() }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Removes every bay from GitHub and this Mac and returns to setup. Tools and caches stay.
    func removeEverything() async {
        operation = "Removing all bays"
        for s in slots {
            s.installing = true
            s.installStep = "Removing"
            await RunnerInstaller.uninstall(name: s.name, config: config, token: token, githubID: s.ghID)
        }
        if config.dockerMode == .colima { await docker.stop(config) }
        await Launchd.remove(DockerController.label)
        TokenStore.delete()
        token = nil
        config = HangarConfig()
        config.save()
        slots = []
        operation = nil
    }

    /// Returns an error text, or nil when the change worked.
    func setPower(keepAwake: Bool, lidAwake: Bool, displayOn: Bool) async -> String? {
        let before = await PowerManager.status()
        if let m = before.acSleepMinutes, m > 0 { config.previousACSleep = m }
        if let m = before.acDisplaySleepMinutes, m > 0 { config.previousDisplaySleep = m }
        do {
            try await PowerManager.apply(keepAwake: keepAwake, lidAwake: lidAwake, displayOn: displayOn,
                                         restoreSleep: config.previousACSleep, restoreDisplay: config.previousDisplaySleep)
            config.keepAwake = keepAwake
            config.lidAwake = lidAwake
            config.displayAwake = displayOn
            config.save()
            power = await PowerManager.status()
            return nil
        } catch {
            power = await PowerManager.status()
            return error.localizedDescription
        }
    }

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do { if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
            catch { lastError = "Login item: \(error.localizedDescription)" }
        }
    }
}
