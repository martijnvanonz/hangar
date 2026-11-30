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
    var operation: String?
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

    func start() async {
        guard !started else { return }
        started = true
        Paths.ensure()
        host.start()
        updater.startLoop()
        if demo { DemoData.apply(self); return }
        if config.setupComplete { token = TokenStore.read() }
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
            if config.setupComplete {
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
        Task { await loop() }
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

    /// Adds bays at the end or removes them from the end.
    func setBayCount(_ n: Int) async {
        guard let token, n != slots.count, n >= 0 else { return }
        lastError = nil
        if n > slots.count {
            operation = "Adding bays"
            do {
                let pkg = try await RunnerInstaller.ensurePackage(token: token) { _ in }
                for i in (slots.count + 1)...n {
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
            }
        } else {
            operation = "Removing bays"
            for s in slots.suffix(slots.count - n).reversed() {
                s.installing = true
                s.installStep = "Removing"
                await RunnerInstaller.uninstall(name: s.name, config: config, token: token, githubID: s.ghID)
                config.slots.removeAll { $0 == s.name }
                config.save()
            }
        }
        rebuildSlots()
        operation = nil
        await refreshLocal()
        await refreshGitHub()
    }

    /// Renames all bays one at a time: waits until a bay is idle, then re-registers it under the new name.
    /// Returns an error text, or nil.
    func renameMac(to raw: String) async -> String? {
        let new = HardwareProbe.sanitize(raw)
        guard let token else { return "No GitHub token. Add one in Settings." }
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
            await refreshGitHub()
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
