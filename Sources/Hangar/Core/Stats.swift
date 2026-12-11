import Foundation
import Network
import Observation

/// What a runner Mac tells monitors on the local network. Only numbers: no token and no job names.
struct PeerStats: Codable, Sendable {
    struct Bay: Codable, Sendable {
        var name: String
        var cpu: Double
        var memMB: Double
    }
    var v = 1
    var machine: String
    var org: String
    var version: String
    var chip: String
    var cores: Int
    var cpu: Double
    var memUsedGB: Double
    var memTotalGB: Double
    var pressure: Int
    var diskFreeGB: Double
    var diskTotalGB: Double
    /// "running", "stopped" or "off"
    var docker: String
    var containers: Int
    var bays: [Bay]
    /// The newer Hangar version that this Mac can install, if there is one.
    var latest: String?
    var updating: Bool?
    /// This Mac lets a monitor start the update.
    var canUpdate: Bool?
    /// This Mac lets a monitor change the number of bays, from 1 to this number. Nil: it does not.
    var maxBays: Int?
    /// The change of the bays that is in progress, for example "Adding bay 3".
    var operation: String?
    /// Why the last change that a monitor asked for did not work.
    var bayError: String?
}

/// The answer of a runner Mac to a monitor that asks for another number of bays.
struct BayAnswer: Codable, Sendable {
    var ok: Bool
    var error: String?
}

/// Runner mode: a small service, announced with Bonjour. It answers each connection with one JSON document.
/// It accepts two commands: POST /update starts the update of Hangar to the newest official release, and
/// POST /bays/<number> changes the number of bays.
final class StatsServer: @unchecked Sendable {
    static let serviceType = "_hangar._tcp"

    private let queue = DispatchQueue(label: "hangar.stats.server")
    private let lock = NSLock()
    private var payload = Data("{}".utf8)
    private var allowUpdate = false
    /// Called on the main thread when a monitor asks for the update.
    var onUpdate: (@MainActor @Sendable () -> Void)?
    /// Called on the main thread when a monitor asks for another number of bays. Returns why not, or nil.
    var onBays: (@MainActor @Sendable (Int) -> String?)?
    private var listener: NWListener?
    /// The Bonjour name of the running service. Use it from the main thread only.
    private(set) var name: String?

    func update(_ stats: PeerStats) {
        guard let d = try? JSONEncoder().encode(stats) else { return }
        lock.lock(); payload = d; allowUpdate = stats.canUpdate == true; lock.unlock()
    }

    func start(name: String) {
        guard listener == nil, let l = try? NWListener(using: .tcp) else { return }
        l.service = NWListener.Service(name: name, type: Self.serviceType)
        l.newConnectionHandler = { [weak self] c in self?.serve(c) }
        l.stateUpdateHandler = { [weak self] state in
            if case .failed = state { DispatchQueue.main.async { self?.stop() } }
        }
        l.start(queue: queue)
        listener = l
        self.name = name
    }

    func stop() {
        listener?.cancel()
        listener = nil
        name = nil
    }

    private func serve(_ c: NWConnection) {
        c.start(queue: queue)
        c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, _, err in
            guard let self, err == nil else { c.cancel(); return }
            let request = String(decoding: data ?? Data(), as: UTF8.self)
            self.lock.lock(); var body = self.payload; let allow = self.allowUpdate; self.lock.unlock()
            // The X-Hangar header keeps web pages out: a browser cannot send it without a preflight, which gets no answer.
            let fromMonitor = request.lowercased().contains("\r\nx-hangar: 1")
            var status = "200 OK"
            if request.hasPrefix("POST /bays/") {
                let number = Int(request.dropFirst("POST /bays/".count).prefix { $0 != " " })
                guard fromMonitor, let number, let onBays = self.onBays else {
                    Self.answer(c, "403 Forbidden", Data("{\"ok\":false}".utf8))
                    return
                }
                Task { @MainActor in
                    let error = onBays(number)
                    let body = (try? JSONEncoder().encode(BayAnswer(ok: error == nil, error: error))) ?? Data()
                    Self.answer(c, error == nil ? "202 Accepted" : "409 Conflict", body)
                }
                return
            }
            if request.hasPrefix("POST /update ") {
                if allow, fromMonitor, let onUpdate = self.onUpdate {
                    status = "202 Accepted"
                    body = Data("{\"ok\":true}".utf8)
                    Task { @MainActor in onUpdate() }
                } else {
                    status = "403 Forbidden"
                    body = Data("{\"ok\":false}".utf8)
                }
            }
            Self.answer(c, status, body)
        }
        queue.asyncAfter(deadline: .now() + 5) { c.cancel() }
    }

    private static func answer(_ c: NWConnection, _ status: String, _ body: Data) {
        var out = Data("HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        out.append(body)
        c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
    }
}

/// Monitor mode: finds the runner Macs on the local network and reads their numbers every 5 seconds.
@MainActor @Observable
final class StatsBrowser {
    /// By Mac name in lower case.
    var peers: [String: PeerStats] = [:]

    @ObservationIgnored private var browser: NWBrowser?
    @ObservationIgnored private var endpoints: [NWEndpoint] = []
    @ObservationIgnored private var seen: [String: Date] = [:]
    @ObservationIgnored private var routes: [String: NWEndpoint] = [:]
    /// When this monitor asked a Mac to update, by Mac name in lower case.
    var asked: [String: Date] = [:]
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var org = ""

    func start(org: String) {
        self.org = org.lowercased()
        guard browser == nil else { return }
        let b = NWBrowser(for: .bonjour(type: StatsServer.serviceType, domain: nil), using: .tcp)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            let eps = results.map(\.endpoint)
            Task { @MainActor in self?.endpoints = eps }
        }
        b.start(queue: .main)
        browser = b
        task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.poll()
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    func stop() {
        task?.cancel(); task = nil
        browser?.cancel(); browser = nil
        endpoints = []; seen = [:]; peers = [:]; routes = [:]; asked = [:]
    }

    func stats(for machine: String) -> PeerStats? { peers[machine.lowercased()] }

    /// True while an update that this monitor started is probably still in progress.
    func isUpdating(_ machine: String) -> Bool {
        let key = machine.lowercased()
        if peers[key]?.updating == true { return true }
        return asked[key].map { Date().timeIntervalSince($0) < 90 } ?? false
    }

    /// Asks the runner Mac to install the newest Hangar release. Returns false when the Mac refused or did not answer.
    func requestUpdate(_ machine: String) async -> Bool {
        let key = machine.lowercased()
        guard let e = routes[key] else { return false }
        let raw = await StatsFetch.run(e, request: "POST /update HTTP/1.0\r\nX-Hangar: 1\r\nContent-Length: 0\r\n\r\n")
        let ok = raw.map { String(decoding: $0.prefix(16), as: UTF8.self).contains(" 202") } ?? false
        if ok { asked[key] = Date() }
        return ok
    }

    /// Asks the runner Mac for another number of bays. Returns why it did not start, or nil.
    func requestBays(_ machine: String, count: Int) async -> String? {
        guard let e = routes[machine.lowercased()] else { return "\(machine) is not on the network." }
        guard let raw = await StatsFetch.run(e, request: "POST /bays/\(count) HTTP/1.0\r\nX-Hangar: 1\r\nContent-Length: 0\r\n\r\n"),
              let r = raw.range(of: Data("\r\n\r\n".utf8)),
              let a = try? JSONDecoder().decode(BayAnswer.self, from: raw[r.upperBound...]) else { return "\(machine) did not answer." }
        // The new numbers show the progress at once.
        if a.ok { await poll() }
        return a.ok ? nil : (a.error ?? "\(machine) did not accept the change.")
    }

    private func poll() async {
        let eps = endpoints
        let results = await withTaskGroup(of: (NWEndpoint, PeerStats)?.self) { group -> [(NWEndpoint, PeerStats)] in
            for e in eps {
                group.addTask {
                    guard let raw = await StatsFetch.run(e, request: "GET /stats HTTP/1.0\r\n\r\n"),
                          let r = raw.range(of: Data("\r\n\r\n".utf8)),
                          let s = try? JSONDecoder().decode(PeerStats.self, from: raw[r.upperBound...]) else { return nil }
                    return (e, s)
                }
            }
            var out: [(NWEndpoint, PeerStats)] = []
            for await r in group { if let r { out.append(r) } }
            return out
        }
        let now = Date()
        var next = peers
        for (e, s) in results where s.org.lowercased() == org {
            let key = s.machine.lowercased()
            // A Mac that is back with a new version completed its update.
            if let old = peers[key], old.version != s.version { asked[key] = nil }
            next[key] = s
            seen[key] = now
            routes[key] = e
        }
        // A Mac that did not answer for 20 seconds has no live numbers.
        next = next.filter { now.timeIntervalSince(seen[$0.key] ?? .distantPast) < 20 }
        peers = next
    }
}

/// One read of a runner Mac. All its state stays on its own queue.
private final class StatsFetch: @unchecked Sendable {
    private let queue = DispatchQueue(label: "hangar.stats.fetch")
    private let conn: NWConnection
    private var buffer = Data()
    private var done = false
    private var cont: CheckedContinuation<Data?, Never>?
    private let request: String

    private init(_ endpoint: NWEndpoint, request: String) {
        conn = NWConnection(to: endpoint, using: .tcp)
        self.request = request
    }

    /// Sends one request and returns the full answer (headers and body), or nil.
    static func run(_ endpoint: NWEndpoint, request: String) async -> Data? {
        let f = StatsFetch(endpoint, request: request)
        return await withCheckedContinuation { c in f.queue.async { f.begin(c) } }
    }

    private func begin(_ c: CheckedContinuation<Data?, Never>) {
        cont = c
        conn.stateUpdateHandler = { [self] state in
            switch state {
            case .ready:
                conn.send(content: Data(request.utf8), completion: .contentProcessed { _ in })
                read()
            case .failed, .cancelled, .waiting: finish()
            default: break
            }
        }
        conn.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 4) { [self] in finish() }
    }

    private func read() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [self] data, _, complete, err in
            if let data { buffer.append(data) }
            if complete || err != nil { finish() } else { read() }
        }
    }

    private func finish() {
        guard !done else { return }
        done = true
        conn.stateUpdateHandler = nil
        conn.cancel()
        cont?.resume(returning: buffer.isEmpty ? nil : buffer)
        cont = nil
    }
}
