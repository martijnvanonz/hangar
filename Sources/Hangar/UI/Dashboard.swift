import SwiftUI
import AppKit

struct DashboardView: View {
    @Environment(AppState.self) private var app
    @State private var selected: RunnerSlot?
    @State private var showSettings = false

    var body: some View {
        VStack(spacing: 0) {
            TopBar(showSettings: $showSettings)
            HStack(alignment: .top, spacing: 18) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        BaysHeader()
                        if let e = app.lastError { ErrorBanner(text: e) { app.lastError = nil } }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 300, maximum: 460), spacing: 14)], spacing: 14) {
                            ForEach(app.slots) { slot in
                                BayCard(slot: slot)
                                    .onTapGesture { selected = slot }
                            }
                        }
                        if app.slots.isEmpty { EmptyBays(showSettings: $showSettings) }
                    }
                    .padding(.bottom, 24)
                }
                .scrollIndicators(.never)
                ScrollView {
                    VStack(spacing: 14) {
                        CapacityPanel()
                        DockerPanel()
                        CachePanel()
                        GitHubPanel()
                    }
                    .padding(.bottom, 24)
                }
                .frame(width: 330)
                .scrollIndicators(.never)
            }
            .padding(.horizontal, 22)
            .padding(.top, 4)
        }
        .sheet(item: $selected) { BayDetailView(slot: $0).environment(app).preferredColorScheme(.dark) }
        .sheet(isPresented: $showSettings) { SettingsView().environment(app).preferredColorScheme(.dark) }
        .onAppear { if ProcessInfo.processInfo.environment["HANGAR_OPEN_SETTINGS"] == "1" { showSettings = true } }
    }
}

struct TopBar: View {
    @Environment(AppState.self) private var app
    @Binding var showSettings: Bool
    @State private var confirmUpdate = false

    var body: some View {
        let h = app.host
        let u = app.updater
        HStack(spacing: 22) {
            HStack(spacing: 12) {
                HangarMark().frame(width: 24, height: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text("HANGAR").font(HG.mono(15, .bold)).tracking(5).foregroundStyle(HG.text)
                    Text("\(app.config.machineName)  ·  \(app.config.org)").font(HG.mono(10.5)).foregroundStyle(HG.dim)
                }
            }
            Spacer()
            if let op = app.operation {
                HStack(spacing: 8) { ProgressView().controlSize(.small); Text(op).font(HG.ui(12)).foregroundStyle(HG.dim) }
            }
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
                    } message: {
                        Text("Hangar restarts. The bays keep running and do not lose their jobs.")
                    }
            }
            HStack(spacing: 10) {
                HostGauge(title: "CPU", value: h.cpu, readout: "\(Int(h.cpu * 100))%", color: h.cpu > 0.85 ? HG.red : HG.amber)
                Sparkline(values: h.cpuHistory, color: HG.amber).frame(width: 70, height: 26).opacity(0.9)
            }
            HostGauge(title: "Memory", value: h.memUsedGB / max(1, h.memTotalGB), readout: String(format: "%.0f/%.0f GB", h.memUsedGB, h.memTotalGB),
                      color: h.pressure >= 4 ? HG.red : (h.pressure >= 2 ? HG.amber : HG.blue))
            HostGauge(title: "Disk free", value: 1 - h.diskFreeGB / max(1, h.diskTotalGB), readout: Fmt.gb(h.diskFreeGB),
                      color: h.diskFreeGB < 40 ? HG.red : HG.green)
            Button { showSettings = true } label: { Image(systemName: "slider.horizontal.3") }
                .buttonStyle(IconButtonStyle())
                .help("Settings")
        }
        .padding(.leading, 86)
        .padding(.trailing, 20)
        .frame(height: 66)
    }
}

struct HostGauge: View {
    let title: String
    let value: Double
    let readout: String
    let color: Color
    var body: some View {
        HStack(spacing: 9) {
            Ring(value: value, color: color, line: 3.5).frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 1) {
                Stencil(title, color: HG.faint, size: 8.5)
                Text(readout).font(HG.mono(12, .semibold)).foregroundStyle(HG.text).monospacedDigit()
            }
        }
    }
}

struct BaysHeader: View {
    @Environment(AppState.self) private var app
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 14) {
            Text("Bays").font(HG.ui(24, .semibold)).foregroundStyle(HG.text)
            HStack(spacing: 12) {
                Label("\(app.busyCount) running", systemImage: "circle.fill").foregroundStyle(HG.amber)
                Label("\(app.readyCount) ready", systemImage: "circle.fill").foregroundStyle(HG.green)
                let other = app.slots.count - app.busyCount - app.readyCount
                if other > 0 { Label("\(other) other", systemImage: "circle.fill").foregroundStyle(HG.faint) }
            }
            .labelStyle(DotLabelStyle())
            .font(HG.mono(11.5, .medium))
            if let p = app.power { PowerChip(status: p) }
            if let b = app.battery { BatteryChip(battery: b) }
            Spacer()
            Button { Task { await app.startAll() } } label: { Label("Start all", systemImage: "play.fill") }
                .buttonStyle(GhostButtonStyle())
                .disabled(app.slots.allSatisfy { $0.loaded })
            Button { Task { await app.stopAll() } } label: { Label("Stop all", systemImage: "stop.fill") }
                .buttonStyle(GhostButtonStyle())
                .disabled(app.slots.allSatisfy { !$0.loaded })
        }
        .padding(.top, 6)
    }
}

struct PowerChip: View {
    let status: PowerManager.Status
    var body: some View {
        let (text, color, help): (String, Color, String) =
            status.onBattery ? ("ON BATTERY", HG.red, "Connect the power adapter. Bays use a lot of power.")
            : status.fullyAwake ? ("AWAKE", HG.green, "This Mac does not sleep, also with the lid closed.")
            : ("CAN SLEEP", HG.amber, "This Mac can sleep and the bays then go offline. Change it in Settings › Power.")
        HStack(spacing: 5) {
            Image(systemName: status.onBattery ? "battery.25" : (status.fullyAwake ? "bolt.fill" : "moon.zzz.fill")).font(.system(size: 9))
            Text(text).font(HG.mono(9.5, .bold)).tracking(1.2)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Capsule().fill(color.opacity(0.11)))
        .overlay(Capsule().strokeBorder(color.opacity(0.25)))
        .help(help)
    }
}

struct BatteryChip: View {
    let battery: BatteryStatus
    var body: some View {
        let ok = battery.limitOK || !battery.onAC
        let color = ok ? HG.dim : HG.amber
        HStack(spacing: 5) {
            Image(systemName: battery.charging ? "battery.100percent.bolt" : "battery.75percent").font(.system(size: 10))
            Text(battery.limitOK ? "\(battery.percent)% · LIMIT \(battery.limit ?? 0)%" : (battery.onAC && battery.limitKnown ? "\(battery.percent)% · NO LIMIT" : "\(battery.percent)%"))
                .font(HG.mono(9.5, .bold)).tracking(1.2)
        }
        .foregroundStyle(color)
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(Capsule().fill(color.opacity(0.1)))
        .overlay(Capsule().strokeBorder(color.opacity(0.22)))
        .help(battery.limitOK ? "Health \(battery.healthPercent.map { "\($0)%" } ?? "?") · \(battery.cycles ?? 0) cycles"
                              : "Set a charge limit of 80% in System Settings › Battery › ⓘ next to Charging.")
        .onTapGesture { if !battery.limitOK { NSWorkspace.shared.open(BatteryReader.settingsURL) } }
    }
}

struct DotLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) { configuration.icon.font(.system(size: 6)); configuration.title.foregroundStyle(HG.dim) }
    }
}

struct ErrorBanner: View {
    let text: String
    let dismiss: () -> Void
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(HG.red)
            Text(text).font(HG.ui(12.5)).foregroundStyle(HG.text).textSelection(.enabled)
            Spacer()
            Button(action: dismiss) { Image(systemName: "xmark") }.buttonStyle(IconButtonStyle())
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12).fill(HG.red.opacity(0.1)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(HG.red.opacity(0.3)))
    }
}

struct EmptyBays: View {
    @Binding var showSettings: Bool
    var body: some View {
        Panel(padding: 28) {
            VStack(alignment: .leading, spacing: 10) {
                Text("No bays").font(HG.ui(18, .semibold)).foregroundStyle(HG.text)
                Text("Add bays in Settings to start taking jobs.").font(HG.ui(13)).foregroundStyle(HG.dim)
                Button("Open settings") { showSettings = true }.buttonStyle(AmberButtonStyle()).padding(.top, 4)
            }
        }
    }
}

struct BayCard: View {
    @Environment(AppState.self) private var app
    let slot: RunnerSlot
    @State private var hover = false

    var body: some View {
        let st = slot.state
        VStack(alignment: .leading, spacing: 0) {
            RunwayLights(color: st.color, active: st == .busy, dimmed: st == .stopped)
                .padding(.bottom, 14)
            HStack(alignment: .center) {
                Stencil(String(format: "Bay %02d", slot.index), color: HG.faint)
                Spacer()
                StatusPill(state: st)
            }
            Text(slot.name).font(HG.mono(12)).foregroundStyle(HG.dim).lineLimit(1).padding(.top, 4)

            Group {
                if st == .busy { busy } else { calm(st) }
            }
            .frame(maxWidth: .infinity, minHeight: 92, maxHeight: 92, alignment: .topLeading)
            .padding(.top, 14)

            Rectangle().fill(HG.stroke).frame(height: 1).padding(.vertical, 12)
            HStack(spacing: 14) {
                HistoryStrip(history: slot.history)
                Spacer()
                Metric(title: "CPU", value: "\(Int(slot.cpu.rounded()))%")
                Metric(title: "MEM", value: slot.memMB >= 1024 ? String(format: "%.1f GB", slot.memMB / 1024) : "\(Int(slot.memMB)) MB")
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(st == .busy ? HG.panelHi : HG.panel)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(st == .busy ? HG.amber.opacity(0.32) : (hover ? HG.strokeHi : HG.stroke))
        )
        .shadow(color: st == .busy ? HG.amber.opacity(0.10) : .clear, radius: 22)
        .scaleEffect(hover ? 1.006 : 1)
        .animation(.easeOut(duration: 0.15), value: hover)
        .onHover { hover = $0 }
        .contentShape(Rectangle())
        .contextMenu { BayMenu(slot: slot) }
    }

    private var busy: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(slot.currentJob ?? "Job").font(HG.ui(17, .semibold)).foregroundStyle(HG.text).lineLimit(2)
            if let repo = slot.repo {
                Text(repo.split(separator: "/").last.map(String.init) ?? repo).font(HG.mono(11)).foregroundStyle(HG.dim).lineLimit(1)
            }
            if let wait = slot.installStep, !slot.installing {
                Text(wait).font(HG.mono(10.5)).foregroundStyle(HG.blue).lineLimit(1)
            }
            Spacer(minLength: 0)
            if let start = slot.jobStarted {
                TimelineView(.periodic(from: .now, by: 1)) { ctx in
                    Text(Fmt.elapsed(ctx.date.timeIntervalSince(start)))
                        .font(HG.mono(24, .semibold)).foregroundStyle(HG.amber).monospacedDigit()
                }
            }
        }
    }

    private func calm(_ st: RunnerSlot.State) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(st == .installing ? (slot.installStep ?? st.headline) : st.headline)
                .font(HG.ui(17, .semibold)).foregroundStyle(st == .stopped ? HG.dim : HG.text)
            if let last = slot.history.last {
                Text("Last: \(last.name)").font(HG.ui(12)).foregroundStyle(HG.dim).lineLimit(1)
                HStack(spacing: 6) {
                    Circle().fill(last.succeeded ? HG.green : (last.failed ? HG.red : HG.faint)).frame(width: 6, height: 6)
                    Text("\(last.result) · \(Fmt.ago(last.finished))").font(HG.mono(11)).foregroundStyle(HG.faint)
                }
            } else {
                Text(st == .stopped ? "Click to start it again." : "No jobs yet.").font(HG.ui(12)).foregroundStyle(HG.faint)
            }
        }
    }
}

struct HistoryStrip: View {
    let history: [JobRecord]
    var body: some View {
        HStack(spacing: 3) {
            let last = Array(history.suffix(16))
            ForEach(0..<16, id: \.self) { i in
                let off = i - (16 - last.count)
                let rec = off >= 0 ? last[off] : nil
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(rec == nil ? Color.white.opacity(0.06) : (rec!.succeeded ? HG.green : (rec!.failed ? HG.red : HG.faint)))
                    .frame(width: 4, height: 14)
                    .help(rec.map { "\($0.name): \($0.result)" } ?? "")
            }
        }
    }
}

struct Metric: View {
    let title: String
    let value: String
    var body: some View {
        VStack(alignment: .trailing, spacing: 1) {
            Stencil(title, color: HG.faint, size: 8)
            Text(value).font(HG.mono(11.5, .semibold)).foregroundStyle(HG.text).monospacedDigit()
        }
    }
}

struct BayMenu: View {
    @Environment(AppState.self) private var app
    let slot: RunnerSlot
    var body: some View {
        if slot.loaded {
            Button("Restart") { Task { await app.restartSlot(slot) } }
            Button("Stop") { Task { await app.stopSlot(slot) } }
        } else {
            Button("Start") { Task { await app.startSlot(slot) } }
        }
        Divider()
        Button("Show in Finder") { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: slot.dir) }
        Button("Open log") { NSWorkspace.shared.open(URL(fileURLWithPath: slot.logPath)) }
    }
}

// MARK: - Side panels

struct DockerPanel: View {
    @Environment(AppState.self) private var app
    var body: some View {
        let d = app.docker
        Panel {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Image(systemName: "shippingbox.fill").foregroundStyle(HG.blue)
                    Stencil("Docker", color: HG.text)
                    Spacer()
                    if let op = d.operation { HStack(spacing: 6) { ProgressView().controlSize(.mini); Text(op).font(HG.mono(10)).foregroundStyle(HG.dim) } }
                    else if d.mode == .none { Chip(text: "OFF") }
                    else { Chip(text: d.running ? "RUNNING" : "STOPPED", color: d.running ? HG.green : HG.red) }
                }
                if d.mode == .none {
                    Text("Docker is off for this Mac. Jobs that need Docker do not come here.").font(HG.ui(12)).foregroundStyle(HG.dim)
                } else {
                    VStack(spacing: 7) {
                        KV(key: "Engine", value: d.mode == .colima ? "Colima \(d.colimaVersion ?? "")" : "Existing Docker")
                        KV(key: "Docker", value: d.version ?? "–")
                        KV(key: "VM", value: d.cpus.map { "\($0) CPU · \(String(format: "%.0f", d.memGB ?? 0)) GB" } ?? "–")
                        KV(key: "Containers", value: "\(d.containersRunning) running")
                    }
                    if d.running && d.totalSize > 0 { DockerUsageBar(d: d) }
                    if let e = d.lastError { Text(e).font(HG.ui(11)).foregroundStyle(HG.red).lineLimit(3) }
                    HStack(spacing: 8) {
                        if d.mode == .colima {
                            if d.running {
                                Button("Restart") { Task { await d.apply(app.config) } }.buttonStyle(GhostButtonStyle())
                                Button("Stop") { Task { await d.stop(app.config) } }.buttonStyle(GhostButtonStyle())
                            } else {
                                Button("Start") { Task { await d.start(app.config) } }.buttonStyle(GhostButtonStyle(tint: HG.green))
                            }
                        }
                        Spacer()
                        Menu {
                            Button("Build cache") { Task { await d.prune(.buildCache, config: app.config) } }
                            Button("Unused images") { Task { await d.prune(.images, config: app.config) } }
                            Divider()
                            Button("Unused volumes (dependency caches)") { Task { await d.prune(.volumes, config: app.config) } }
                        } label: { Label("Clean", systemImage: "sparkles") }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                            .disabled(!d.running)
                    }
                    .disabled(d.operation != nil)
                }
            }
        }
    }
}

struct DockerUsageBar: View {
    let d: DockerController
    var body: some View {
        let parts: [(String, Int64, Color)] = [("Images", d.images, HG.blue), ("Build cache", d.buildCache, HG.amber), ("Volumes", d.volumes, HG.green), ("Containers", d.containers, HG.faint)]
        let total = Double(max(1, d.totalSize))
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(Fmt.bytes(d.totalSize)).font(HG.mono(15, .semibold)).foregroundStyle(HG.text)
                Spacer()
                Text("\(Fmt.bytes(d.reclaimable)) can go").font(HG.mono(10.5)).foregroundStyle(HG.dim)
            }
            GeometryReader { g in
                HStack(spacing: 2) {
                    ForEach(parts, id: \.0) { p in
                        RoundedRectangle(cornerRadius: 2).fill(p.2).frame(width: max(2, (g.size.width - 6) * Double(p.1) / total))
                    }
                }
            }
            .frame(height: 6)
            FlowRow(spacing: 10) {
                ForEach(parts, id: \.0) { p in
                    HStack(spacing: 5) {
                        Circle().fill(p.2).frame(width: 6, height: 6)
                        Text("\(p.0) \(Fmt.bytes(p.1))").font(HG.mono(10)).foregroundStyle(HG.dim)
                    }
                }
            }
        }
    }
}

struct CapacityPanel: View {
    @Environment(AppState.self) private var app
    var body: some View {
        let cap = app.capacity
        Panel {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Image(systemName: "gauge.with.dots.needle.67percent").foregroundStyle(HG.amber)
                    Stencil("Capacity", color: HG.text)
                    Spacer()
                    Chip(text: app.config.autoCapacity ? "AUTO" : "MANUAL", color: app.config.autoCapacity ? HG.amber : HG.faint)
                }
                if let v = cap.verdict {
                    let color: Color = switch v.kind { case .add: HG.green; case .remove: HG.red; case .hold: HG.text; case .learning: HG.blue }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(v.headline).font(HG.ui(15, .semibold)).foregroundStyle(color)
                        Text(v.detail).font(HG.ui(11.5)).foregroundStyle(HG.dim).fixedSize(horizontal: false, vertical: true)
                    }
                    if v.kind == .learning {
                        GeometryReader { g in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color.white.opacity(0.07))
                                Capsule().fill(HG.blue).frame(width: max(4, g.size.width * min(1, v.fullLoadHours / v.neededHours)))
                            }
                        }
                        .frame(height: 4)
                    }
                    Sparkline(values: cap.hourlyCPU, color: HG.amber).frame(height: 34).opacity(0.85)
                    HStack {
                        Stencil("CPU · 7 days", color: HG.faint, size: 8)
                        Spacer()
                        Stencil("now", color: HG.faint, size: 8)
                    }
                    VStack(spacing: 6) {
                        KV(key: "Full load", value: String(format: "%.1f h", v.fullLoadHours))
                        KV(key: "CPU at full load (p95)", value: v.p95CPU.map { "\(Int(($0 * 100).rounded()))%" } ?? "–")
                        KV(key: "Memory at full load (p95)", value: v.p95Mem.map { "\(Int(($0 * 100).rounded()))%" } ?? "–")
                        KV(key: "Memory pressure", value: "\(Int((v.pressureShare * 100).rounded()))% of time")
                        KV(key: "Safe maximum", value: "\(v.maxBays) bays")
                    }
                    if app.config.autoCapacity {
                        if cap.waitingForIdle {
                            Text("Waits until the last bay is idle, then removes it.").font(HG.ui(11)).foregroundStyle(HG.amber)
                        } else if let end = cap.cooldownEnds, v.kind == .add || v.kind == .remove {
                            Text("Next change possible \(Fmt.ago(end)).").font(HG.ui(11)).foregroundStyle(HG.faint)
                        }
                    }
                } else {
                    Text("Hangar measures every minute and learns how many bays this Mac can carry.").font(HG.ui(12)).foregroundStyle(HG.dim)
                }
                if let d = cap.decisions.last {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: d.to > d.from ? "plus.circle.fill" : "minus.circle.fill").foregroundStyle(d.to > d.from ? HG.green : HG.red)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(d.from) → \(d.to) bays · \(Fmt.ago(Date(timeIntervalSince1970: d.t)))").font(HG.mono(11, .semibold)).foregroundStyle(HG.text)
                            Text(d.reason).font(HG.ui(10.5)).foregroundStyle(HG.faint).lineLimit(3)
                        }
                    }
                }
            }
        }
    }
}

struct KV: View {
    let key: String
    let value: String
    var body: some View {
        HStack {
            Text(key).font(HG.ui(12)).foregroundStyle(HG.dim)
            Spacer()
            Text(value).font(HG.mono(11.5, .medium)).foregroundStyle(HG.text).lineLimit(1)
        }
    }
}

struct CachePanel: View {
    @Environment(AppState.self) private var app
    @State private var confirm: CacheItem?
    var body: some View {
        let c = app.caches
        Panel {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Image(systemName: "internaldrive.fill").foregroundStyle(HG.amber)
                    Stencil("Caches", color: HG.text)
                    Spacer()
                    Text(Fmt.bytes(c.total)).font(HG.mono(12, .semibold)).foregroundStyle(HG.text)
                    Button { Task { await c.refresh(slots: app.config.slots) } } label: {
                        if c.refreshing { ProgressView().controlSize(.mini) } else { Image(systemName: "arrow.clockwise") }
                    }
                    .disabled(c.refreshing)
                    .buttonStyle(IconButtonStyle())
                    .help("Measure again")
                }
                if c.items.isEmpty {
                    Text(c.refreshing ? "Measuring…" : "Not measured yet.").font(HG.ui(12)).foregroundStyle(HG.dim)
                }
                ForEach(c.items) { item in
                    HStack(spacing: 10) {
                        Image(systemName: item.icon).font(.system(size: 12)).foregroundStyle(HG.dim).frame(width: 18)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.title).font(HG.ui(12.5, .medium)).foregroundStyle(HG.text)
                            Text(item.detail).font(HG.ui(10.5)).foregroundStyle(HG.faint).lineLimit(1)
                        }
                        Spacer()
                        Text(Fmt.bytes(item.bytes)).font(HG.mono(11)).foregroundStyle(HG.dim)
                        Button { confirm = item } label: { Image(systemName: "trash") }
                            .buttonStyle(IconButtonStyle())
                            .disabled(item.bytes == 0 || c.operation != nil)
                            .help("Clean \(item.title)")
                    }
                }
                if let t = c.lastRefresh { Text("Measured \(Fmt.ago(t))").font(HG.mono(9.5)).foregroundStyle(HG.faint) }
            }
        }
        .confirmationDialog("Clean \(confirm?.title ?? "")?", isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }), presenting: confirm) { item in
            Button("Clean \(Fmt.bytes(item.bytes))", role: .destructive) {
                let idle = app.slots.filter { $0.state != .busy }.map(\.name)
                Task { await c.clean(item.kind, idleSlots: idle, allSlots: app.config.slots) }
            }
        } message: { item in
            Text(item.kind == .workspaces ? "Hangar cleans only bays that do not run a job. The next job does a full checkout." : "The next jobs download these files again.")
        }
    }
}

struct GitHubPanel: View {
    @Environment(AppState.self) private var app
    var body: some View {
        Panel {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Image(systemName: "point.3.connected.trianglepath.dotted").foregroundStyle(HG.green)
                    Stencil("GitHub", color: HG.text)
                    Spacer()
                    if app.githubError != nil { Chip(text: "ERROR", color: HG.red) }
                    else if let t = app.lastGitHubSync { Text("synced \(Fmt.ago(t))").font(HG.mono(9.5)).foregroundStyle(HG.faint) }
                }
                KV(key: "Organization", value: app.config.org)
                KV(key: "Runner group", value: app.config.runnerGroupName)
                FlowRow { ForEach(app.config.allLabels, id: \.self) { Chip(text: $0) } }
                if let e = app.githubError { Text(e).font(HG.ui(11)).foregroundStyle(HG.red).lineLimit(4) }
                Button {
                    NSWorkspace.shared.open(URL(string: "https://github.com/organizations/\(app.config.org)/settings/actions/runners")!)
                } label: { Label("Runners on GitHub", systemImage: "arrow.up.right") }
                    .buttonStyle(GhostButtonStyle())
            }
        }
    }
}
