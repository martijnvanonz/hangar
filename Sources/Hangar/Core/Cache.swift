import Foundation
import Observation

struct CacheItem: Identifiable {
    enum Kind: String { case workspaces, toolCache, composer, npm, playwright, downloads }
    let kind: Kind
    var id: String { kind.rawValue }
    let title: String
    let detail: String
    let icon: String
    var bytes: Int64
}

@MainActor @Observable
final class CacheController {
    var items: [CacheItem] = []
    var refreshing = false
    var lastRefresh: Date?
    var operation: String?

    var total: Int64 { items.reduce(0) { $0 + $1.bytes } }

    static func paths(_ kind: CacheItem.Kind, slots: [String]) -> [String] {
        switch kind {
        case .workspaces: slots.map { Paths.runners + "/\($0)/_work" }
        case .toolCache: [Paths.toolCache]
        case .composer: [Paths.composerCache]
        case .npm: [Paths.home + "/.npm/_cacache"]
        case .playwright: [Paths.home + "/Library/Caches/ms-playwright"]
        case .downloads: [Paths.downloads]
        }
    }

    static let catalog: [(CacheItem.Kind, String, String, String)] = [
        (.workspaces, "Workspaces", "Checkouts and build output per bay", "folder"),
        (.toolCache, "Tool cache", "Node, Python and more from setup-* actions, shared", "wrench.and.screwdriver"),
        (.composer, "Composer", "PHP packages (CI_COMPOSER_CACHE), shared", "shippingbox"),
        (.npm, "npm", "Package cache in ~/.npm", "cube"),
        (.playwright, "Playwright", "Browsers for end-to-end tests", "safari"),
        (.downloads, "Downloads", "Runner and Docker packages", "arrow.down.circle"),
    ]

    static func du(_ path: String) async -> Int64 {
        guard Paths.exists(path) else { return 0 }
        let r = await Shell.run("/usr/bin/du", ["-sk", path])
        return (Int64(r.out.split(separator: "\t").first ?? "0") ?? 0) * 1024
    }

    func refresh(slots: [String]) async {
        refreshing = true
        var out: [CacheItem] = []
        for (kind, title, detail, icon) in Self.catalog {
            var total: Int64 = 0
            for p in Self.paths(kind, slots: slots) { total += await Self.du(p) }
            out.append(CacheItem(kind: kind, title: title, detail: detail, icon: icon, bytes: total))
        }
        items = out
        refreshing = false
        lastRefresh = Date()
    }

    /// Workspaces are cleaned only for bays that are not running a job.
    func clean(_ kind: CacheItem.Kind, idleSlots: [String], allSlots: [String]) async {
        operation = "Cleaning"
        let fm = FileManager.default
        let targets = kind == .workspaces ? Self.paths(.workspaces, slots: idleSlots) : Self.paths(kind, slots: allSlots)
        for p in targets {
            for child in (try? fm.contentsOfDirectory(atPath: p)) ?? [] {
                try? fm.removeItem(atPath: p + "/" + child)
            }
        }
        operation = nil
        await refresh(slots: allSlots)
    }
}
