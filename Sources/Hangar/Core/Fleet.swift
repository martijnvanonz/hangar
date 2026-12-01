import Foundation
import Observation

/// One self-hosted runner of the organization, as GitHub reports it.
struct FleetRunner: Identifiable, Hashable {
    let id: Int
    let name: String
    let online: Bool
    let busy: Bool
    let labels: [String]

    /// "mac-mini-m2-3" is bay 3 of the Mac "mac-mini-m2".
    var machine: String { Self.split(name).machine }
    var index: Int { Self.split(name).index }

    static func split(_ name: String) -> (machine: String, index: Int) {
        guard let dash = name.lastIndex(of: "-"), dash != name.startIndex,
              let n = Int(name[name.index(after: dash)...]) else { return (name, 1) }
        return (String(name[..<dash]), n)
    }
}

struct FleetMachine: Identifiable {
    let name: String
    let runners: [FleetRunner]
    var id: String { name }
}

struct FleetJob: Identifiable, Hashable {
    let id: Int
    let name: String
    let workflow: String
    let title: String
    let repo: String
    let branch: String
    let created: Date?
    let started: Date?
    let finished: Date?
    let conclusion: String?
    let runner: String?
    let labels: [String]
    let url: String?

    var repoShort: String { repo.split(separator: "/").last.map(String.init) ?? repo }
    var succeeded: Bool { conclusion == "success" }
    var failed: Bool { conclusion == "failure" || conclusion == "timed_out" }
    var result: String {
        switch conclusion {
        case "success": "Succeeded"
        case "failure": "Failed"
        case "cancelled": "Canceled"
        case "timed_out": "Timed out"
        case "skipped": "Skipped"
        default: conclusion?.capitalized ?? "Done"
        }
    }
    /// A job for a GitHub-hosted runner (ubuntu-latest and so on). The monitor does not show those.
    var hosted: Bool {
        if labels.contains(where: { $0.lowercased() == "self-hosted" }) { return false }
        return labels.contains { l in ["ubuntu-", "windows-", "macos-"].contains { l.lowercased().hasPrefix($0) } }
    }
}

/// Monitor mode: the runners of the organization, their jobs and the queue. All data comes from the GitHub API.
@MainActor @Observable
final class FleetController {
    var runners: [FleetRunner] = []
    /// The job that runs now, by runner name.
    var jobs: [String: FleetJob] = [:]
    var queue: [FleetJob] = []
    /// Completed jobs of our runners, newest first.
    var recent: [FleetJob] = []
    var repoCount = 0
    var lastSync: Date?
    var error: String?
    let peers = StatsBrowser()

    @ObservationIgnored private var repos: [String] = []
    @ObservationIgnored private var tick = 0
    @ObservationIgnored private var refreshing = false
    /// False when the token sees only public repositories: then the jobs of most runners stay hidden.
    @ObservationIgnored private var seesPrivate = true

    var busyCount: Int { runners.filter { state($0) == .busy }.count }
    var readyCount: Int { runners.filter { state($0) == .idle }.count }
    var offlineCount: Int { runners.filter { !$0.online }.count }

    var machines: [FleetMachine] {
        Dictionary(grouping: runners, by: \.machine)
            .map { FleetMachine(name: $0.key, runners: $0.value.sorted { ($0.index, $0.name) < ($1.index, $1.name) }) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func state(_ r: FleetRunner) -> RunnerSlot.State {
        if !r.online { return .offline }
        return r.busy || jobs[r.name] != nil ? .busy : .idle
    }

    func history(_ r: FleetRunner) -> [JobRecord] {
        recent.filter { $0.runner == r.name }.reversed().compactMap { j in
            j.finished.map { JobRecord(name: j.name, started: j.started, finished: $0, result: j.result) }
        }
    }

    func reset() {
        runners = []; jobs = [:]; queue = []; recent = []; repos = []; repoCount = 0; lastSync = nil; error = nil; tick = 0
    }

    private static let iso = ISO8601DateFormatter()
    private static func date(_ s: String?) -> Date? { s.flatMap { iso.date(from: $0) } }

    private static func parallel<T: Sendable, R: Sendable>(_ items: [T], limit: Int = 8, _ work: @escaping @Sendable (T) async -> R?) async -> [R] {
        var out: [R] = []
        var start = 0
        while start < items.count {
            let chunk = Array(items[start..<min(items.count, start + limit)])
            await withTaskGroup(of: R?.self) { group in
                for item in chunk { group.addTask { await work(item) } }
                for await r in group { if let r { out.append(r) } }
            }
            start += limit
        }
        return out
    }

    func refresh(org: String, token: String) async {
        guard !refreshing, !org.isEmpty else { return }
        refreshing = true
        defer { refreshing = false }
        let api = GitHubAPI(token: token)

        let list: [GitHubAPI.Runner]
        do { list = try await api.runners(org) } catch {
            self.error = error.localizedDescription
            return
        }
        runners = list.map { FleetRunner(id: $0.id, name: $0.name, online: $0.status == "online", busy: $0.busy, labels: $0.labels.map(\.name)) }
        let names = Set(list.map(\.name))
        var problem: String?

        // The repositories with a push in the last 30 days, 40 at most. Read again every 5 minutes.
        // With a token that sees too little, read each time: the warning must go away soon after the token is corrected.
        if tick % 20 == 0 || repos.isEmpty || !seesPrivate {
            do {
                let cutoff = Date().addingTimeInterval(-30 * 86400)
                let visible = try await api.repos(org)
                seesPrivate = visible.contains { $0.private == true }
                repos = visible
                    .filter { $0.archived != true && $0.disabled != true && (Self.date($0.pushed_at) ?? .distantPast) > cutoff }
                    .prefix(40).map(\.full_name)
                repoCount = repos.count
            } catch {
                problem = "Hangar cannot read the repositories of \(org): \(error.localizedDescription)"
            }
        }
        tick += 1

        struct Tracked: Sendable { let repo: String; let run: GitHubAPI.Run }
        let perRepo = await Self.parallel(repos) { repo -> [Tracked]? in
            (try? await api.runs(repo))?.map { Tracked(repo: repo, run: $0) }
        }
        if perRepo.isEmpty && !repos.isEmpty && problem == nil {
            problem = "The token cannot read the workflow runs. Give it the repository permission Actions: Read-only."
        }
        let all = perRepo.flatMap { $0 }
        let hourAgo = Date().addingTimeInterval(-3600)
        let active = all.filter { $0.run.status != "completed" }.prefix(60)
        let done = all.filter { $0.run.status == "completed" && (Self.date($0.run.updated_at) ?? .distantPast) > hourAgo }
            .sorted { ($0.run.updated_at ?? "") > ($1.run.updated_at ?? "") }.prefix(40)
        let tracked = Array(active) + Array(done)

        struct Batch: Sendable { let t: Tracked; let jobs: [GitHubAPI.Job] }
        let batches = await Self.parallel(tracked) { t -> Batch? in
            (try? await api.jobs(t.repo, run: t.run.id)).map { Batch(t: t, jobs: $0) }
        }

        var running: [String: FleetJob] = [:]
        var waiting: [FleetJob] = []
        var finished = Dictionary(recent.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for b in batches {
            for j in b.jobs {
                let job = FleetJob(id: j.id, name: j.name, workflow: b.t.run.name ?? "", title: b.t.run.display_title ?? "",
                                   repo: b.t.repo, branch: b.t.run.head_branch ?? "", created: Self.date(j.created_at),
                                   started: Self.date(j.started_at), finished: Self.date(j.completed_at), conclusion: j.conclusion,
                                   runner: j.runner_name, labels: j.labels, url: j.html_url)
                switch j.status {
                case "in_progress":
                    if let r = j.runner_name, names.contains(r) { running[r] = job }
                case "queued":
                    if !job.hosted { waiting.append(job) }
                case "completed":
                    if let r = j.runner_name, names.contains(r), job.finished != nil, j.conclusion != "skipped" { finished[j.id] = job }
                default: break
                }
            }
        }
        if problem == nil, !seesPrivate, running.isEmpty, runners.contains(where: { $0.online && $0.busy }) {
            problem = "Runners are busy, but this token sees no private repositories, so Hangar cannot read their jobs or the queue. On GitHub, edit the token: set Repository access to All repositories, and set Repository permissions → Actions to Read-only."
        }
        jobs = running
        queue = waiting.sorted { ($0.created ?? .distantFuture) < ($1.created ?? .distantFuture) }
        recent = Array(finished.values.sorted { ($0.finished ?? .distantPast) > ($1.finished ?? .distantPast) }.prefix(80))
        error = problem
        lastSync = Date()
    }
}
