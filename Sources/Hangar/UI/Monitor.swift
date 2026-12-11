import SwiftUI
import AppKit

/// The dashboard of monitor mode: all runners of the organization, grouped by Mac, with the queue.
struct MonitorView: View {
    @Environment(AppState.self) private var app
    @State private var showSettings = false

    var body: some View {
        let fleet = app.fleet
        VStack(spacing: 0) {
            MonitorTopBar(showSettings: $showSettings)
            HStack(alignment: .top, spacing: 18) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        FleetHeader()
                        if let e = fleet.error { ErrorBanner(text: e) { fleet.error = nil } }
                        ForEach(fleet.machines) { MachineSection(machine: $0) }
                        if fleet.runners.isEmpty {
                            Panel(padding: 28) {
                                VStack(alignment: .leading, spacing: 10) {
                                    Text(fleet.lastSync == nil ? "Reading GitHub…" : "No runners").font(HG.ui(18, .semibold)).foregroundStyle(HG.text)
                                    Text(fleet.lastSync == nil ? "The first read takes a few seconds." : "This organization has no self-hosted runners. Install Hangar on a Mac in runner mode to add bays.")
                                        .font(HG.ui(13)).foregroundStyle(HG.dim)
                                }
                            }
                        }
                    }
                    .padding(.bottom, 24)
                }
                .scrollIndicators(.never)
                ScrollView {
                    VStack(spacing: 14) {
                        QueuePanel()
                        RecentPanel()
                        FleetGitHubPanel()
                    }
                    .padding(.bottom, 24)
                }
                .frame(width: 330)
                .scrollIndicators(.never)
            }
            .padding(.horizontal, 22)
            .padding(.top, 4)
        }
        .sheet(isPresented: $showSettings) { MonitorSettingsView().environment(app).preferredColorScheme(.dark) }
        .onAppear { if ProcessInfo.processInfo.environment["HANGAR_OPEN_SETTINGS"] == "1" { showSettings = true } }
    }
}

struct MonitorTopBar: View {
    @Environment(AppState.self) private var app
    @Binding var showSettings: Bool
    @State private var confirmUpdate = false

    var body: some View {
        let u = app.updater
        let fleet = app.fleet
        HStack(spacing: 22) {
            HStack(spacing: 12) {
                HangarMark().frame(width: 24, height: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text("HANGAR").font(HG.mono(15, .bold)).tracking(5).foregroundStyle(HG.text)
                    Text("monitor  ·  \(app.config.org)").font(HG.mono(10.5)).foregroundStyle(HG.dim)
                }
            }
            Spacer()
            if u.installing {
                HStack(spacing: 8) {
                    ProgressView(value: u.progress ?? 0).tint(HG.amber).frame(width: 80)
                    Text("Updating").font(HG.ui(12)).foregroundStyle(HG.dim)
                }
            } else if u.available, let v = u.latest {
                Button { confirmUpdate = true } label: { Label("Update to \(v)", systemImage: "arrow.down.circle.fill") }
                    .buttonStyle(GhostButtonStyle(tint: HG.amber))
                    .confirmationDialog("Update Hangar to \(v)?", isPresented: $confirmUpdate) {
                        Button("Update and restart Hangar") { Task { await u.install() } }
                    }
            }
            TopCount(title: "Macs", value: "\(fleet.machines.count)", color: HG.text)
            TopCount(title: "Running", value: "\(fleet.busyCount)", color: HG.amber)
            TopCount(title: "Ready", value: "\(fleet.readyCount)", color: HG.green)
            TopCount(title: "Queue", value: "\(fleet.queue.count)", color: fleet.queue.isEmpty ? HG.dim : HG.blue)
            Button { showSettings = true } label: { Image(systemName: "slider.horizontal.3") }
                .buttonStyle(IconButtonStyle())
                .help("Settings")
        }
        .padding(.leading, 86)
        .padding(.trailing, 20)
        .frame(height: 66)
    }
}

struct TopCount: View {
    let title: String
    let value: String
    let color: Color
    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Stencil(title, color: HG.faint, size: 8.5)
            Text(value).font(HG.mono(17, .semibold)).foregroundStyle(color).monospacedDigit()
        }
    }
}

struct FleetHeader: View {
    @Environment(AppState.self) private var app
    var body: some View {
        let fleet = app.fleet
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text("Fleet").font(HG.ui(24, .semibold)).foregroundStyle(HG.text)
            HStack(spacing: 12) {
                Label("\(fleet.busyCount) running", systemImage: "circle.fill").foregroundStyle(HG.amber)
                Label("\(fleet.readyCount) ready", systemImage: "circle.fill").foregroundStyle(HG.green)
                if fleet.offlineCount > 0 { Label("\(fleet.offlineCount) offline", systemImage: "circle.fill").foregroundStyle(HG.red) }
                if !fleet.queue.isEmpty { Label("\(fleet.queue.count) in the queue", systemImage: "circle.fill").foregroundStyle(HG.blue) }
            }
            .labelStyle(DotLabelStyle())
            .font(HG.mono(11.5, .medium))
            Spacer()
            if let t = fleet.lastSync { Text("synced \(Fmt.ago(t))").font(HG.mono(9.5)).foregroundStyle(HG.faint) }
        }
        .padding(.top, 6)
    }
}

struct MachineSection: View {
    @Environment(AppState.self) private var app
    let machine: FleetMachine
    @State private var confirmUpdate = false
    @State private var updateError: String?

    var body: some View {
        let peers = app.fleet.peers
        let stats = peers.stats(for: machine.name)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                Image(systemName: "macmini.fill").font(.system(size: 13)).foregroundStyle(stats == nil ? HG.faint : HG.amber)
                VStack(alignment: .leading, spacing: 2) {
                    Text(machine.name).font(HG.mono(14, .semibold)).foregroundStyle(HG.text)
                    Text(detail(stats)).font(HG.mono(10.5)).foregroundStyle(HG.dim).lineLimit(1)
                }
                Spacer()
                if let e = updateError { Text(e).font(HG.ui(11)).foregroundStyle(HG.red).lineLimit(1) }
                if peers.isUpdating(machine.name) {
                    HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Updating Hangar").font(HG.ui(12)).foregroundStyle(HG.dim) }
                } else if let s = stats, s.canUpdate == true, let v = app.updater.newer(than: s.version, reported: s.latest) {
                    Button { confirmUpdate = true } label: { Label("Update to \(v)", systemImage: "arrow.down.circle.fill") }
                        .buttonStyle(GhostButtonStyle(tint: HG.amber))
                        .confirmationDialog("Update Hangar on \(machine.name) to \(v)?", isPresented: $confirmUpdate) {
                            Button("Update Hangar on \(machine.name)") {
                                Task {
                                    let ok = await peers.requestUpdate(machine.name)
                                    updateError = ok ? nil : "\(machine.name) did not accept the update."
                                }
                            }
                        } message: {
                            Text("Hangar restarts on that Mac. Its bays keep running and do not lose their jobs.")
                        }
                }
                if let s = stats {
                    HostGauge(title: "CPU", value: s.cpu, readout: "\(Int(s.cpu * 100))%", color: s.cpu > 0.85 ? HG.red : HG.amber)
                    HostGauge(title: "Memory", value: s.memUsedGB / max(1, s.memTotalGB), readout: String(format: "%.0f/%.0f GB", s.memUsedGB, s.memTotalGB),
                              color: s.pressure >= 4 ? HG.red : (s.pressure >= 2 ? HG.amber : HG.blue))
                    HostGauge(title: "Disk free", value: 1 - s.diskFreeGB / max(1, s.diskTotalGB), readout: Fmt.gb(s.diskFreeGB),
                              color: s.diskFreeGB < 40 ? HG.red : HG.green)
                } else {
                    Chip(text: "NO LOCAL STATS", color: HG.faint)
                        .help("CPU, memory and disk show when this Mac is on your network, Hangar is open on it, and it shares its stats.")
                }
            }
            if let s = stats, let top = s.maxBays { BayCountRow(machine: machine.name, stats: s, top: top) }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300, maximum: 460), spacing: 14)], spacing: 14) {
                ForEach(machine.runners) { r in
                    FleetRunnerCard(runner: r, bay: stats?.bays.first { $0.name == r.name })
                }
            }
        }
        .padding(.top, 8)
    }

    private func detail(_ s: PeerStats?) -> String {
        let n = machine.runners.count
        var parts = ["\(n) \(n == 1 ? "bay" : "bays")"]
        if let s {
            parts.append("\(s.chip) · \(s.cores) cores")
            parts.append("Hangar \(s.version)")
            if s.docker != "off" { parts.append(s.docker == "running" ? "Docker: \(s.containers) containers" : "Docker stopped") }
        }
        return parts.joined(separator: "  ·  ")
    }
}

/// Sets the number of bays of a runner Mac on the local network.
struct BayCountRow: View {
    @Environment(AppState.self) private var app
    let machine: String
    let stats: PeerStats
    let top: Int
    /// The number that the user chose and did not apply yet.
    @State private var wanted: Int?
    @State private var sending = false
    @State private var confirm = false
    @State private var error: String?

    var body: some View {
        let now = stats.bays.count
        let count = wanted ?? now
        HStack(spacing: 12) {
            Stencil("Bays", color: HG.faint)
            if let op = stats.operation {
                ProgressView().controlSize(.small)
                Text(op).font(HG.ui(12)).foregroundStyle(HG.dim).lineLimit(1)
            } else {
                Text("\(count)").font(HG.mono(17, .bold)).foregroundStyle(count == now ? HG.text : HG.amber).monospacedDigit()
                Stepper2(value: Binding(get: { count }, set: { wanted = $0 == now ? nil : $0; error = nil }), range: 1...max(1, top))
                    .disabled(sending)
                if count != now {
                    Button("Apply") { confirm = true }.buttonStyle(GhostButtonStyle(tint: HG.amber)).disabled(sending)
                    Button("Cancel") { wanted = nil }.buttonStyle(GhostButtonStyle()).disabled(sending)
                } else {
                    Text("Maximum \(top)").font(HG.mono(10.5)).foregroundStyle(HG.faint)
                }
                if let e = error ?? stats.bayError { Text(e).font(HG.ui(11)).foregroundStyle(HG.red).lineLimit(1).help(e) }
            }
            Spacer(minLength: 0)
        }
        .frame(height: 32)
        .confirmationDialog("Change \(machine) from \(now) to \(count) \(count == 1 ? "bay" : "bays")?", isPresented: $confirm) {
            Button("Change to \(count) \(count == 1 ? "bay" : "bays")") {
                sending = true
                Task {
                    error = await app.fleet.peers.requestBays(machine, count: count)
                    if error == nil { wanted = nil }
                    sending = false
                }
            }
        } message: {
            Text(count > now ? "The Mac installs the new bays and adds them to GitHub."
                 : "The Mac removes the last bays. A bay that runs a job is removed after the job ends.")
        }
    }
}

struct FleetRunnerCard: View {
    @Environment(AppState.self) private var app
    let runner: FleetRunner
    let bay: PeerStats.Bay?
    @State private var hover = false

    var body: some View {
        let fleet = app.fleet
        let st = fleet.state(runner)
        let job = fleet.jobs[runner.name]
        let history = fleet.history(runner)
        VStack(alignment: .leading, spacing: 0) {
            RunwayLights(color: st.color, active: st == .busy, dimmed: st == .offline)
                .padding(.bottom, 14)
            HStack(alignment: .center) {
                Stencil(String(format: "Bay %02d", runner.index), color: HG.faint)
                Spacer()
                StatusPill(state: st)
            }
            Text(runner.name).font(HG.mono(12)).foregroundStyle(HG.dim).lineLimit(1).padding(.top, 4)

            Group {
                if st == .busy { busy(job) } else { calm(st, last: history.last) }
            }
            .frame(maxWidth: .infinity, minHeight: 92, maxHeight: 92, alignment: .topLeading)
            .padding(.top, 14)

            Rectangle().fill(HG.stroke).frame(height: 1).padding(.vertical, 12)
            HStack(spacing: 14) {
                HistoryStrip(history: history)
                Spacer()
                if let bay {
                    Metric(title: "CPU", value: "\(Int(bay.cpu.rounded()))%")
                    Metric(title: "MEM", value: bay.memMB >= 1024 ? String(format: "%.1f GB", bay.memMB / 1024) : "\(Int(bay.memMB)) MB")
                }
            }
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(st == .busy ? HG.panelHi : HG.panel))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(st == .busy ? HG.amber.opacity(0.32) : (hover && job != nil ? HG.strokeHi : HG.stroke))
        )
        .shadow(color: st == .busy ? HG.amber.opacity(0.10) : .clear, radius: 22)
        .onHover { hover = $0 }
        .contentShape(Rectangle())
        .onTapGesture { open(job?.url) }
        .help(job?.url == nil ? "" : "Open the job on GitHub")
    }

    private func busy(_ job: FleetJob?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(job?.name ?? "Running a job").font(HG.ui(17, .semibold)).foregroundStyle(HG.text).lineLimit(2)
            if let job {
                Text("\(job.repoShort)  ·  \(job.branch)").font(HG.mono(11)).foregroundStyle(HG.dim).lineLimit(1)
            } else {
                Text("GitHub does not show the job yet.").font(HG.ui(12)).foregroundStyle(HG.faint)
            }
            Spacer(minLength: 0)
            if let start = job?.started {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text(Fmt.elapsed(ctx.date.timeIntervalSince(start)))
                        .font(HG.mono(24, .semibold)).foregroundStyle(HG.amber).monospacedDigit()
                }
            }
        }
    }

    private func calm(_ st: RunnerSlot.State, last: JobRecord?) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(st.headline).font(HG.ui(17, .semibold)).foregroundStyle(st == .offline ? HG.dim : HG.text)
            if let last {
                Text("Last: \(last.name)").font(HG.ui(12)).foregroundStyle(HG.dim).lineLimit(1)
                HStack(spacing: 6) {
                    Circle().fill(last.succeeded ? HG.green : (last.failed ? HG.red : HG.faint)).frame(width: 6, height: 6)
                    Text("\(last.result) · \(Fmt.ago(last.finished))").font(HG.mono(11)).foregroundStyle(HG.faint)
                }
            } else {
                Text(st == .offline ? "The Mac is off, asleep or not connected." : "No jobs in the last hour.").font(HG.ui(12)).foregroundStyle(HG.faint)
            }
        }
    }
}

@MainActor private func open(_ url: String?) {
    if let url, let u = URL(string: url) { NSWorkspace.shared.open(u) }
}

// MARK: - Side panels

struct QueuePanel: View {
    @Environment(AppState.self) private var app
    var body: some View {
        let queue = app.fleet.queue
        Panel {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Image(systemName: "tray.full.fill").foregroundStyle(HG.blue)
                    Stencil("Queue", color: HG.text)
                    Spacer()
                    Chip(text: queue.isEmpty ? "EMPTY" : "\(queue.count) WAIT", color: queue.isEmpty ? HG.green : HG.blue)
                }
                if queue.isEmpty {
                    Text("No job waits for a runner.").font(HG.ui(12)).foregroundStyle(HG.dim)
                }
                ForEach(queue.prefix(12)) { job in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline) {
                            Text(job.name).font(HG.ui(12.5, .medium)).foregroundStyle(HG.text).lineLimit(1)
                            Spacer()
                            if let t = job.created {
                                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                                    Text(Fmt.elapsed(ctx.date.timeIntervalSince(t))).font(HG.mono(11, .semibold)).foregroundStyle(HG.blue).monospacedDigit()
                                }
                            }
                        }
                        Text("\(job.repoShort)  ·  \(job.branch)").font(HG.mono(10.5)).foregroundStyle(HG.dim).lineLimit(1)
                        Text(job.labels.joined(separator: " · ")).font(HG.mono(9.5)).foregroundStyle(HG.faint).lineLimit(1)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { open(job.url) }
                    .help("Open the job on GitHub")
                }
                if queue.count > 12 { Text("and \(queue.count - 12) more").font(HG.mono(10)).foregroundStyle(HG.faint) }
            }
        }
    }
}

struct RecentPanel: View {
    @Environment(AppState.self) private var app
    var body: some View {
        let recent = app.fleet.recent
        Panel {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Image(systemName: "clock.arrow.circlepath").foregroundStyle(HG.amber)
                    Stencil("Recent jobs", color: HG.text)
                    Spacer()
                    Stencil("last hour", color: HG.faint, size: 8)
                }
                if recent.isEmpty {
                    Text("No job ended on these runners in the last hour.").font(HG.ui(12)).foregroundStyle(HG.dim)
                }
                ForEach(recent.prefix(10)) { job in
                    HStack(alignment: .top, spacing: 9) {
                        Circle().fill(job.succeeded ? HG.green : (job.failed ? HG.red : HG.faint)).frame(width: 7, height: 7).padding(.top, 4)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(job.name).font(HG.ui(12.5, .medium)).foregroundStyle(HG.text).lineLimit(1)
                            Text(job.repoShort).font(HG.mono(10.5)).foregroundStyle(HG.dim).lineLimit(1).truncationMode(.middle)
                            Text(job.runner ?? "").font(HG.mono(10)).foregroundStyle(HG.faint).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            if let a = job.started, let b = job.finished {
                                Text(Fmt.elapsed(b.timeIntervalSince(a))).font(HG.mono(11)).foregroundStyle(HG.dim).monospacedDigit()
                            }
                            Text(Fmt.ago(job.finished)).font(HG.mono(9.5)).foregroundStyle(HG.faint)
                        }
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { open(job.url) }
                    .help("\(job.result). Open the job on GitHub")
                }
            }
        }
    }
}

struct FleetGitHubPanel: View {
    @Environment(AppState.self) private var app
    var body: some View {
        let fleet = app.fleet
        Panel {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Image(systemName: "point.3.connected.trianglepath.dotted").foregroundStyle(HG.green)
                    Stencil("GitHub", color: HG.text)
                    Spacer()
                    if fleet.error != nil { Chip(text: "ERROR", color: HG.red) }
                }
                KV(key: "Organization", value: app.config.org)
                KV(key: "Runners", value: "\(fleet.runners.count)")
                KV(key: "Repositories read", value: "\(fleet.repoCount)")
                KV(key: "Macs with local stats", value: "\(fleet.machines.filter { fleet.peers.stats(for: $0.name) != nil }.count) of \(fleet.machines.count)")
                Text("Hangar reads the repositories with a push in the last 30 days, every 15 seconds.").font(HG.ui(11)).foregroundStyle(HG.faint).fixedSize(horizontal: false, vertical: true)
                Button {
                    NSWorkspace.shared.open(URL(string: "https://github.com/organizations/\(app.config.org)/settings/actions/runners")!)
                } label: { Label("Runners on GitHub", systemImage: "arrow.up.right") }
                    .buttonStyle(GhostButtonStyle())
            }
        }
    }
}

// MARK: - Settings

struct MonitorSettingsView: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var newToken = ""
    @State private var tokenMessage: String?
    @State private var loginItem = false
    @State private var confirmLeave = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Settings").font(HG.ui(20, .semibold)).foregroundStyle(HG.text)
                Spacer()
                Button { dismiss() } label: { Image(systemName: "xmark") }.buttonStyle(IconButtonStyle())
            }
            .padding(20)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Panel(padding: 18) {
                        VStack(alignment: .leading, spacing: 12) {
                            Stencil("GitHub token", color: HG.text)
                            HStack(alignment: .bottom, spacing: 10) {
                                HGField(title: "New token", text: $newToken, placeholder: "github_pat_…", secure: true)
                                Button("Replace") {
                                    Task { tokenMessage = await app.replaceToken(newToken) ?? "Saved. The new token works."; if tokenMessage?.hasPrefix("Saved") == true { newToken = "" } }
                                }
                                .buttonStyle(GhostButtonStyle())
                                .disabled(newToken.count < 20)
                                .padding(.bottom, 6)
                            }
                            Text("The monitor only reads. The token needs Repository access: All repositories, Actions: Read-only on the repositories, and Self-hosted runners: Read-only on the organization.")
                                .font(HG.ui(11.5)).foregroundStyle(HG.faint).fixedSize(horizontal: false, vertical: true)
                            if let t = tokenMessage { Text(t).font(HG.ui(11.5)).foregroundStyle(t.hasPrefix("Saved") ? HG.green : HG.red) }
                        }
                    }
                    Panel(padding: 18) {
                        VStack(alignment: .leading, spacing: 12) {
                            Stencil("This Mac", color: HG.text)
                            Toggle("Open Hangar at login", isOn: $loginItem)
                                .toggleStyle(.switch).tint(HG.amber).font(HG.ui(12.5)).foregroundStyle(HG.text)
                                .onChange(of: loginItem) { app.launchAtLogin = loginItem }
                            Text("CPU, memory and disk of a runner Mac show when it is on the same network as this Mac. macOS asks one time for permission to find devices on your network.")
                                .font(HG.ui(11.5)).foregroundStyle(HG.faint).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    UpdatesPanel()
                    Panel(padding: 18) {
                        VStack(alignment: .leading, spacing: 10) {
                            Stencil("Mode", color: HG.text)
                            Text("This Mac is a monitor. To run bays on it, go back to setup and choose runner mode. Hangar deletes the token from this Mac and changes nothing on GitHub.")
                                .font(HG.ui(12)).foregroundStyle(HG.dim).fixedSize(horizontal: false, vertical: true)
                            Button("Go back to setup…") { confirmLeave = true }
                                .buttonStyle(GhostButtonStyle())
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }
            .scrollIndicators(.never)
        }
        .frame(width: 600, height: 620)
        .background(HG.bg)
        .onAppear { loginItem = app.launchAtLogin }
        .confirmationDialog("Stop the monitor on this Mac?", isPresented: $confirmLeave) {
            Button("Go back to setup") { app.leaveMonitor(); dismiss() }
        } message: {
            Text("The runners on the other Macs are not changed.")
        }
    }
}
