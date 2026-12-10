import Foundation
import Observation

/// One minute of host data.
struct StatSample: Codable {
    let t: Double      // unix time
    let c: Double      // CPU 0...1
    let m: Double      // memory used 0...1
    let p: Int         // memory pressure: 1 normal, 2 warning, 4 critical
    let s: Double      // swap used, GB
    let b: Int         // busy bays
    let a: Int         // running bays
    var fullLoad: Bool { a > 0 && b >= a }
}

struct CapacityDecision: Codable, Identifiable {
    var id: Double { t }
    let t: Double
    let from: Int
    let to: Int
    let reason: String
}

struct CapacityVerdict {
    enum Kind { case add, remove, hold, learning }
    let kind: Kind
    let headline: String
    let detail: String
    let fullLoadHours: Double
    let neededHours: Double
    let p95CPU: Double?
    let p95Mem: Double?
    let pressureShare: Double
    let swapGrowth: Double
    let maxBays: Int
}

/// Learns from the history how many bays this Mac can carry, and changes the number slowly.
@MainActor @Observable
final class CapacityController {
    var samples: [StatSample] = []
    var decisions: [CapacityDecision] = []
    var verdict: CapacityVerdict?
    var waitingForIdle = false

    static let dir = Paths.root + "/stats"
    static let samplesFile = dir + "/samples.jsonl"
    static let decisionsFile = dir + "/decisions.json"
    static let keepDays = 30.0
    /// Memory pressure, swap and a hot CPU count over this period, so an old problem does not count for weeks.
    static let windowDays = 7.0
    /// Full load counts over this period, so a Mac with little work also gets to `neededHours`.
    static let learnDays = 30.0
    static let neededHours = 5.0
    static let cooldown: TimeInterval = 24 * 3600

    @ObservationIgnored private var idleTicks = 0

    func load() {
        try? FileManager.default.createDirectory(atPath: Self.dir, withIntermediateDirectories: true)
        let cutoff = Date().timeIntervalSince1970 - Self.keepDays * 86400
        let text = (try? String(contentsOfFile: Self.samplesFile, encoding: .utf8)) ?? ""
        let dec = JSONDecoder()
        let all = text.split(separator: "\n").compactMap { try? dec.decode(StatSample.self, from: Data($0.utf8)) }
        samples = all.filter { $0.t >= cutoff }
        if samples.count < all.count { rewriteSamples() }
        if let d = FileManager.default.contents(atPath: Self.decisionsFile) {
            decisions = (try? JSONDecoder().decode([CapacityDecision].self, from: d)) ?? []
        }
    }

    private func rewriteSamples() {
        let enc = JSONEncoder()
        let body = samples.compactMap { try? enc.encode($0) }.map { String(decoding: $0, as: UTF8.self) }.joined(separator: "\n")
        try? (body.isEmpty ? "" : body + "\n").write(toFile: Self.samplesFile, atomically: true, encoding: .utf8)
    }

    private func append(_ s: StatSample) {
        samples.append(s)
        guard let data = try? JSONEncoder().encode(s) else { return }
        let line = Data((String(decoding: data, as: UTF8.self) + "\n").utf8)
        if let h = FileHandle(forWritingAtPath: Self.samplesFile) {
            h.seekToEndOfFile()
            h.write(line)
            try? h.close()
        } else {
            FileManager.default.createFile(atPath: Self.samplesFile, contents: line)
        }
    }

    private func saveDecisions() {
        if let d = try? JSONEncoder().encode(decisions) { try? d.write(to: URL(fileURLWithPath: Self.decisionsFile)) }
    }

    static func swapGB() -> Double {
        var x = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &x, &size, nil, 0) == 0 else { return 0 }
        return Double(x.xsu_used) / 1_073_741_824
    }

    /// The safe top: one bay per performance core, 3.5 GB of memory per bay after 6 GB for macOS, at most 12.
    static func maxBays(_ hw: HardwareInfo) -> Int {
        max(1, min(12, hw.pCores, Int((hw.memGB - 6) / 3.5)))
    }

    /// Hangar never goes below this number by itself: half of the recommended number, rounded up.
    static func minBays(_ hw: HardwareInfo, docker: Bool) -> Int {
        min(maxBays(hw), max(1, (HardwareProbe.recommend(hw, docker: docker).count + 1) / 2))
    }

    static func percentile(_ values: [Double], _ p: Double) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))]
    }

    func evaluate(running: Int, hw: HardwareInfo, docker: Bool) -> CapacityVerdict {
        let now = Date().timeIntervalSince1970
        let since = max(now - Self.learnDays * 86400, decisions.last?.t ?? 0)
        let learned = samples.filter { $0.t >= since && $0.a > 0 }
        let full = learned.filter(\.fullLoad)
        let win = learned.filter { $0.t >= now - Self.windowDays * 86400 }
        let recentFull = win.filter(\.fullLoad)
        let fullHours = Double(full.count) / 60
        let pressureShare = win.isEmpty ? 0 : Double(win.filter { $0.p >= 2 }.count) / Double(win.count)
        let swapGrowth = max(0, (win.last?.s ?? 0) - (win.map(\.s).min() ?? 0))
        let p95c = Self.percentile(full.map(\.c), 0.95)
        let p95m = Self.percentile(full.map(\.m), 0.95)
        let hotShare = recentFull.isEmpty ? 0 : Double(recentFull.filter { $0.c > 0.95 }.count) / Double(recentFull.count)
        let top = Self.maxBays(hw)
        let floor = Self.minBays(hw, docker: docker)
        func v(_ k: CapacityVerdict.Kind, _ h: String, _ d: String) -> CapacityVerdict {
            CapacityVerdict(kind: k, headline: h, detail: d, fullLoadHours: fullHours, neededHours: Self.neededHours,
                            p95CPU: p95c, p95Mem: p95m, pressureShare: pressureShare, swapGrowth: swapGrowth, maxBays: top)
        }

        // macOS keeps old data in swap when there is no problem, so swap counts only together with memory pressure.
        var tooMany: String?
        if pressureShare > 0.05 {
            tooMany = "Memory pressure in \(Int(pressureShare * 100))% of the time."
        } else if swapGrowth > 2 && pressureShare > 0.01 {
            tooMany = String(format: "Swap grew by %.1f GB and there was memory pressure.", swapGrowth)
        } else if recentFull.count >= 120 && hotShare > 0.3 {
            tooMany = "At full load the CPU was at its maximum \(Int(hotShare * 100))% of the time."
        }
        if let tooMany {
            if running > floor { return v(.remove, "Too many bays", tooMany + " One bay less gives the others more room.") }
            return v(.hold, "At the minimum", tooMany + " Hangar does not go below \(floor) \(floor == 1 ? "bay" : "bays") by itself.")
        }
        if fullHours < Self.neededHours {
            return v(.learning, "Learning", String(format: "%.1f of %.0f hours at full load (all bays busy) measured.", fullHours, Self.neededHours))
        }
        if let c = p95c, c < 0.70, pressureShare < 0.01, hw.diskFreeGB > 60, running < top {
            return v(.add, "Room for one more bay", "At full load the CPU stayed below \(Int((c * 100).rounded()))%, without memory pressure.")
        }
        if running >= top {
            return v(.hold, "At the safe maximum", "\(top) bays is the top for this Mac's cores and memory.")
        }
        return v(.hold, "Right size", "At full load this Mac is busy but healthy. Hangar keeps the number of bays.")
    }

    var cooldownEnds: Date? {
        guard let last = decisions.last else { return nil }
        let end = Date(timeIntervalSince1970: last.t + Self.cooldown)
        return end > Date() ? end : nil
    }

    /// Hourly CPU averages for the chart (last 7 days).
    var hourlyCPU: [Double] {
        let now = Date().timeIntervalSince1970
        var buckets = [[Double]](repeating: [], count: 168)
        for s in samples where s.t > now - 7 * 86400 {
            let i = 167 - Int((now - s.t) / 3600)
            if i >= 0 && i < 168 { buckets[i].append(s.c) }
        }
        return buckets.map { $0.isEmpty ? 0 : $0.reduce(0, +) / Double($0.count) }
    }

    /// Called once a minute.
    func tick(_ app: AppState) async {
        let running = app.slots.filter(\.loaded).count
        let busy = app.slots.filter { $0.state == .busy }.count
        let h = app.host
        let recent = h.cpuHistory.suffix(30)
        append(StatSample(t: Date().timeIntervalSince1970, c: recent.reduce(0, +) / Double(max(1, recent.count)),
                          m: h.memUsedGB / max(1, h.memTotalGB), p: h.pressure, s: Self.swapGB(), b: busy, a: running))
        let hw = HardwareProbe.info()
        let v = evaluate(running: running, hw: hw, docker: app.config.dockerMode != .none)
        verdict = v
        guard app.config.autoCapacity, app.operation == nil, cooldownEnds == nil, app.token != nil else { waitingForIdle = false; return }

        switch v.kind {
        case .add:
            if let stopped = app.slots.first(where: { !$0.loaded }) {
                await app.startSlot(stopped)
            } else {
                await app.setBayCount(app.slots.count + 1)
            }
            record(from: running, to: running + 1, reason: v.detail)
        case .remove:
            // Only an idle bay, idle for two checks in a row, so GitHub does not give it a job at that moment.
            guard let last = app.slots.last(where: \.loaded) else { return }
            if last.state == .idle && !last.ghBusy { idleTicks += 1 } else { idleTicks = 0 }
            waitingForIdle = idleTicks < 2
            guard idleTicks >= 2 else { return }
            idleTicks = 0
            waitingForIdle = false
            await app.refreshGitHub()
            guard !last.ghBusy else { return }
            if last.index == app.slots.count { await app.setBayCount(app.slots.count - 1) } else { await app.stopSlot(last) }
            record(from: running, to: running - 1, reason: v.detail)
        case .hold, .learning:
            waitingForIdle = false
        }
    }

    /// A change by hand is a new start: new measurements, and a new wait before Hangar changes the number.
    func recordManual(from: Int, to: Int) {
        guard from != to else { return }
        idleTicks = 0
        waitingForIdle = false
        record(from: from, to: to, reason: "Changed by hand. Hangar measures again from here.")
    }

    private func record(from: Int, to: Int, reason: String) {
        decisions.append(CapacityDecision(t: Date().timeIntervalSince1970, from: from, to: to, reason: reason))
        if decisions.count > 50 { decisions.removeFirst(decisions.count - 50) }
        saveDecisions()
    }
}
