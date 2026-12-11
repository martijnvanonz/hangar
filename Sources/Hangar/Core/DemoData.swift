import Foundation

/// Sample state for screenshots (HANGAR_DEMO=1). It changes nothing on the Mac or on GitHub.
@MainActor
enum DemoData {
    /// HANGAR_DEMO=1 HANGAR_MODE=monitor
    static func applyMonitor(_ s: AppState) {
        s.config.mode = .monitor
        s.config.org = "acme"
        s.config.setupComplete = true
        let now = Date()
        let f = s.fleet
        let names = (1...4).map { "mac-mini-m2-\($0)" } + (1...3).map { "studio-\($0)" } + ["old-imac-1"]
        f.runners = names.enumerated().map { i, n in
            FleetRunner(id: i + 1, name: n, online: n != "old-imac-1", busy: [0, 1, 4].contains(i), labels: ["self-hosted", "macOS", "ARM64", "docker"])
        }
        func job(_ id: Int, _ name: String, _ repo: String, _ branch: String, runner: String?, created: Double, started: Double? = nil, finished: Double? = nil, conclusion: String? = nil) -> FleetJob {
            FleetJob(id: id, name: name, workflow: "CI", title: "", repo: "acme/" + repo, branch: branch, created: now.addingTimeInterval(created),
                     started: started.map { now.addingTimeInterval($0) }, finished: finished.map { now.addingTimeInterval($0) }, conclusion: conclusion,
                     runner: runner, labels: ["self-hosted", "macOS", "docker"], url: nil)
        }
        f.jobs = [
            "mac-mini-m2-1": job(1, "API tests (coverage)", "api", "main", runner: "mac-mini-m2-1", created: -210, started: -194),
            "mac-mini-m2-2": job(2, "e2e · chromium", "web-app", "feature/checkout", runner: "mac-mini-m2-2", created: -690, started: -671),
            "studio-1": job(3, "Build iOS", "mobile", "release/2.4", runner: "studio-1", created: -1300, started: -1262),
        ]
        f.queue = [
            job(10, "e2e · webkit", "web-app", "feature/checkout", runner: nil, created: -48),
            job(11, "Lint", "api", "fix/tokens", runner: nil, created: -12),
        ]
        let results = ["success", "success", "failure", "success", "success", "cancelled", "success", "success", "success", "failure", "success", "success"]
        f.recent = results.enumerated().map { i, c in
            let end = Double(-120 - i * 260)
            return job(100 + i, ["Unit tests", "Lint", "API tests", "e2e · firefox", "Build"][i % 5], ["api", "web-app", "mobile"][i % 3], "main",
                       runner: names[i % 7], created: end - 400, started: end - 380 + Double(i * 9), finished: end, conclusion: c)
        }
        f.repoCount = 14
        f.lastSync = now
        f.peers.peers = [
            "mac-mini-m2": PeerStats(machine: "mac-mini-m2", org: "acme", version: "1.0.0", chip: "Apple M2 Pro", cores: 12, cpu: 0.63, memUsedGB: 21, memTotalGB: 32,
                                     pressure: 1, diskFreeGB: 212, diskTotalGB: 494, docker: "running", containers: 3,
                                     bays: [.init(name: "mac-mini-m2-1", cpu: 312, memMB: 1840), .init(name: "mac-mini-m2-2", cpu: 188, memMB: 2410),
                                            .init(name: "mac-mini-m2-3", cpu: 0.4, memMB: 212), .init(name: "mac-mini-m2-4", cpu: 0.2, memMB: 198)],
                                     latest: "v1.3.0", updating: false, canUpdate: true, maxBays: 7),
        ]
    }

    static func apply(_ s: AppState) {
        s.config.mode = .runner
        s.config.org = "acme"
        s.config.machineName = "mac-mini-m2"
        s.config.dockerMode = .colima
        s.config.dockerCPU = 10
        s.config.dockerMemoryGB = 16
        s.config.slots = (1...4).map { "mac-mini-m2-\($0)" }
        s.config.setupComplete = true
        s.rebuildSlots()
        let now = Date()
        func hist(_ pattern: String) -> [JobRecord] {
            pattern.enumerated().map { i, c in
                JobRecord(name: ["Unit tests", "Lint", "API tests", "e2e", "Build"][i % 5], started: nil,
                          finished: now.addingTimeInterval(Double(-3600 + i * 200)),
                          result: c == "x" ? "Failed" : c == "c" ? "Canceled" : "Succeeded")
            }
        }
        let jobs: [(String?, String?, Double, String, Double, Double)] = [
            ("API tests (coverage)", "acme/api", -194, "ssssxsssssssss", 312, 1840),
            ("e2e · chromium", "acme/web-app", -671, "sssssscsssss", 188, 2410),
            (nil, nil, 0, "sssssxssss", 0.4, 212),
            (nil, nil, 0, "ssssssss", 0.2, 198),
        ]
        for (slot, j) in zip(s.slots, jobs) {
            slot.loaded = true
            slot.pid = 4000 + slot.index
            slot.ghStatus = "online"
            slot.listening = j.0 == nil
            slot.currentJob = j.0
            slot.repo = j.1
            slot.jobStarted = j.0 == nil ? nil : now.addingTimeInterval(j.2)
            slot.ghBusy = j.0 != nil
            slot.history = hist(j.3)
            slot.cpu = j.4
            slot.memMB = j.5
        }
        s.slots[3].loaded = false
        s.slots[3].pid = nil
        s.lastGitHubSync = now
        s.power = PowerManager.Status(hasLid: true, acSleepMinutes: 0, sleepDisabled: true, onBattery: false, acDisplaySleepMinutes: 5)
        s.battery = BatteryStatus(percent: 80, charging: false, onAC: true, healthPercent: 94, cycles: 76, limit: 80, limitKnown: true)
        let d = s.docker
        d.mode = .colima
        d.running = true
        d.version = "29.10.1"
        d.colimaVersion = "v0.10.3"
        d.cpus = 10
        d.memGB = 15.6
        d.containersRunning = 3
        d.images = 14_200_000_000
        d.buildCache = 6_100_000_000
        d.volumes = 3_400_000_000
        d.containers = 220_000_000
        d.reclaimable = 7_900_000_000
        s.caches.items = CacheController.catalog.enumerated().map { i, c in
            CacheItem(kind: c.0, title: c.1, detail: c.2, icon: c.3, bytes: [9_800_000_000, 1_900_000_000, 640_000_000, 2_300_000_000, 1_400_000_000, 420_000_000][i])
        }
        s.caches.lastRefresh = now
        let t0 = now.timeIntervalSince1970
        s.capacity.samples = (0..<(7 * 1440)).compactMap { i -> StatSample? in
            guard i % 5 == 0 else { return nil }
            let t = t0 - Double(i) * 60
            let hour = Calendar.current.component(.hour, from: Date(timeIntervalSince1970: t))
            let work = (9...18).contains(hour)
            let busy = work ? (i % 3 == 0 ? 3 : 2) : 0
            return StatSample(t: t, c: work ? 0.45 + Double(i % 7) * 0.03 : 0.04, m: work ? 0.62 : 0.4, p: 1, s: 0.3, b: busy, a: 3)
        }.reversed()
        s.capacity.decisions = [CapacityDecision(t: t0 - 3 * 86400, from: 2, to: 3, reason: "At full load the CPU stayed below 58%, without memory pressure.")]
        s.capacity.verdict = s.capacity.evaluate(running: 3, hw: HardwareProbe.info(), docker: true)
    }
}
