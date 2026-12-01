import Foundation

struct GitHubAPI {
    let token: String

    struct Org: Decodable { let login: String; let name: String? }
    struct RunnerGroup: Decodable, Identifiable, Hashable {
        let id: Int
        let name: String
        let visibility: String?
        let allows_public_repositories: Bool?
    }
    struct Runner: Decodable, Identifiable {
        struct Label: Decodable { let name: String }
        let id: Int
        let name: String
        let os: String
        let status: String
        let busy: Bool
        let labels: [Label]
    }
    struct Token: Decodable { let token: String }
    struct Release: Decodable {
        struct Asset: Decodable { let name: String; let browser_download_url: String; let digest: String?; let size: Int }
        let tag_name: String
        let assets: [Asset]
    }

    struct Repo: Decodable {
        let full_name: String
        let `private`: Bool?
        let archived: Bool?
        let disabled: Bool?
        let pushed_at: String?
    }
    struct Run: Decodable {
        let id: Int
        let name: String?
        let display_title: String?
        let status: String?
        let conclusion: String?
        let head_branch: String?
        let updated_at: String?
        let html_url: String?
    }
    struct Job: Decodable {
        let id: Int
        let run_id: Int
        let name: String
        let status: String
        let conclusion: String?
        let created_at: String?
        let started_at: String?
        let completed_at: String?
        let runner_name: String?
        let labels: [String]
        let html_url: String?
    }

    /// Answers that did not change come back as 304. GitHub does not count those against the rate limit.
    actor ETagCache {
        static let shared = ETagCache()
        private var store: [String: (etag: String, data: Data)] = [:]
        func get(_ key: String) -> (etag: String, data: Data)? { store[key] }
        func put(_ key: String, etag: String, data: Data) {
            if store.count > 600 { store.removeAll() }
            store[key] = (etag, data)
        }
    }

    private static let uncached: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil
        c.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: c)
    }()

    /// GET with If-None-Match, for the calls that the monitor repeats every few seconds.
    static func cachedGet(_ path: String, token: String) async throws -> Data {
        var req = URLRequest(url: URL(string: "https://api.github.com/" + path)!)
        req.timeoutInterval = 20
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        req.setValue("Hangar", forHTTPHeaderField: "User-Agent")
        let key = path + "|" + String(token.suffix(6))
        let cached = await ETagCache.shared.get(key)
        if let cached { req.setValue(cached.etag, forHTTPHeaderField: "If-None-Match") }
        let (data, resp) = try await uncached.data(for: req)
        let http = resp as? HTTPURLResponse
        let code = http?.statusCode ?? 0
        if code == 304, let cached { return cached.data }
        guard (200..<300).contains(code) else {
            let msg = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["message"] as? String ?? ""
            if code == 401 { throw HangarError("GitHub does not accept this token. It is not valid or it has expired.") }
            if code == 403 || code == 429, msg.lowercased().contains("rate limit") { throw HangarError("GitHub rate limit reached. Hangar tries again later.") }
            throw HangarError("GitHub answered \(code). \(msg)")
        }
        if let etag = http?.value(forHTTPHeaderField: "ETag") { await ETagCache.shared.put(key, etag: etag, data: data) }
        return data
    }

    /// Repositories of the organization, newest push first.
    func repos(_ org: String) async throws -> [Repo] {
        try JSONDecoder().decode([Repo].self, from: try await Self.cachedGet("orgs/\(org)/repos?sort=pushed&direction=desc&per_page=100&type=all", token: token))
    }

    func runs(_ repo: String) async throws -> [Run] {
        struct R: Decodable { let workflow_runs: [Run] }
        return try JSONDecoder().decode(R.self, from: try await Self.cachedGet("repos/\(repo)/actions/runs?per_page=30", token: token)).workflow_runs
    }

    func jobs(_ repo: String, run: Int) async throws -> [Job] {
        struct R: Decodable { let jobs: [Job] }
        return try JSONDecoder().decode(R.self, from: try await Self.cachedGet("repos/\(repo)/actions/runs/\(run)/jobs?per_page=100&filter=latest", token: token)).jobs
    }

    static func request(_ method: String, _ path: String, token: String?, body: [String: Any]? = nil) async throws -> Data {
        var req = URLRequest(url: URL(string: "https://api.github.com/" + path)!)
        req.httpMethod = method
        req.timeoutInterval = 30
        if let token { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        req.setValue("Hangar", forHTTPHeaderField: "User-Agent")
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let msg = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["message"] as? String ?? ""
            switch code {
            case 401: throw HangarError("GitHub does not accept this token. It is not valid or it has expired.")
            case 403: throw HangarError("The token has no permission for self-hosted runners in this organization. \(msg)")
            case 404: throw HangarError("GitHub cannot find this organization, or the token cannot see it.")
            default: throw HangarError("GitHub answered \(code). \(msg)")
            }
        }
        return data
    }

    private func get<T: Decodable>(_ path: String) async throws -> T {
        try JSONDecoder().decode(T.self, from: try await Self.request("GET", path, token: token))
    }

    func org(_ org: String) async throws -> Org { try await get("orgs/\(org)") }

    /// The organizations that this token can see.
    func myOrgs() async throws -> [Org] { try await get("user/orgs?per_page=100") }

    func runnerGroups(_ org: String) async throws -> [RunnerGroup] {
        struct R: Decodable { let runner_groups: [RunnerGroup] }
        let r: R = try await get("orgs/\(org)/actions/runner-groups?per_page=100")
        return r.runner_groups
    }

    func runners(_ org: String) async throws -> [Runner] {
        struct R: Decodable { let total_count: Int; let runners: [Runner] }
        var all: [Runner] = []
        var page = 1
        while page < 20 {
            let r: R = try await get("orgs/\(org)/actions/runners?per_page=100&page=\(page)")
            all += r.runners
            if all.count >= r.total_count || r.runners.isEmpty { break }
            page += 1
        }
        return all
    }

    func registrationToken(_ org: String) async throws -> String {
        let data = try await Self.request("POST", "orgs/\(org)/actions/runners/registration-token", token: token)
        return try JSONDecoder().decode(Token.self, from: data).token
    }

    func removeToken(_ org: String) async throws -> String {
        let data = try await Self.request("POST", "orgs/\(org)/actions/runners/remove-token", token: token)
        return try JSONDecoder().decode(Token.self, from: data).token
    }

    func deleteRunner(_ org: String, id: Int) async throws {
        _ = try await Self.request("DELETE", "orgs/\(org)/actions/runners/\(id)", token: token)
    }

    static func latestRelease(_ repo: String, token: String?) async throws -> Release {
        try JSONDecoder().decode(Release.self, from: try await request("GET", "repos/\(repo)/releases/latest", token: token))
    }
}
