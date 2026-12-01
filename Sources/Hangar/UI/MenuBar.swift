import SwiftUI
import AppKit

struct MenuBarLabel: View {
    @Environment(AppState.self) private var app
    var body: some View {
        let busy = app.isMonitor ? app.fleet.busyCount : app.busyCount
        let total = app.isMonitor ? app.fleet.runners.count : app.slots.count
        let waiting = app.isMonitor ? app.fleet.queue.count : 0
        HStack(spacing: 3) {
            Image(systemName: busy > 0 ? "airplane.departure" : "airplane")
            if total > 0 { Text(waiting > 0 ? "\(busy)/\(total) +\(waiting)" : "\(busy)/\(total)").monospacedDigit() }
        }
    }
}

struct MenuBarView: View {
    @Environment(AppState.self) private var app
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                HangarMark().frame(width: 18, height: 16)
                Text("HANGAR").font(HG.mono(12, .bold)).tracking(3.5).foregroundStyle(HG.text)
                Spacer()
                Text(app.isMonitor ? "\(app.fleet.busyCount) running · \(app.fleet.readyCount) ready · \(app.fleet.queue.count) in queue" : "\(app.busyCount) running · \(app.readyCount) ready").font(HG.mono(10.5)).foregroundStyle(HG.dim)
            }
            Rectangle().fill(HG.stroke).frame(height: 1)
            if app.isMonitor { MenuBarFleet() } else if app.slots.isEmpty {
                Text(app.config.setupComplete ? "No bays." : "Hangar is not set up yet.").font(HG.ui(12)).foregroundStyle(HG.dim)
            }
            ForEach(app.isMonitor ? [] : app.slots) { s in
                let st = s.state
                HStack(spacing: 8) {
                    PulseDot(color: st.color, pulsing: st == .busy, size: 6)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(s.name).font(HG.mono(11.5, .medium)).foregroundStyle(HG.text)
                        Text(st == .busy ? (s.currentJob ?? "Job") : st.headline).font(HG.ui(11)).foregroundStyle(HG.dim).lineLimit(1)
                    }
                    Spacer()
                    if st == .busy, let start = s.jobStarted {
                        TimelineView(.periodic(from: .now, by: 1)) { ctx in
                            Text(Fmt.elapsed(ctx.date.timeIntervalSince(start))).font(HG.mono(11, .semibold)).foregroundStyle(HG.amber)
                        }
                    }
                }
            }
            if app.updater.available, let v = app.updater.latest {
                Text("Update \(v) is available. Open Hangar to install it.").font(HG.ui(11)).foregroundStyle(HG.amber)
            }
            Rectangle().fill(HG.stroke).frame(height: 1)
            HStack {
                Button("Open Hangar") {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
                .buttonStyle(AmberButtonStyle())
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
                    .buttonStyle(GhostButtonStyle())
                    .help("The bays keep running when Hangar is closed.")
            }
        }
        .padding(16)
        .frame(width: 320)
        .background(HG.bg)
    }
}

/// The menu bar list of monitor mode: the runners that are not idle first, then a count of the rest.
struct MenuBarFleet: View {
    @Environment(AppState.self) private var app
    var body: some View {
        let fleet = app.fleet
        let shown = fleet.machines.flatMap(\.runners).filter { fleet.state($0) != .idle }
        if fleet.runners.isEmpty {
            Text(fleet.lastSync == nil ? "Reading GitHub…" : "No runners.").font(HG.ui(12)).foregroundStyle(HG.dim)
        }
        ForEach(shown.prefix(12)) { r in
            let st = fleet.state(r)
            let job = fleet.jobs[r.name]
            HStack(spacing: 8) {
                PulseDot(color: st.color, pulsing: st == .busy, size: 6)
                VStack(alignment: .leading, spacing: 1) {
                    Text(r.name).font(HG.mono(11.5, .medium)).foregroundStyle(HG.text)
                    Text(st == .busy ? (job?.name ?? "Job") : st.headline).font(HG.ui(11)).foregroundStyle(HG.dim).lineLimit(1)
                }
                Spacer()
                if let start = job?.started {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text(Fmt.elapsed(ctx.date.timeIntervalSince(start))).font(HG.mono(11, .semibold)).foregroundStyle(HG.amber)
                    }
                }
            }
        }
        if fleet.readyCount > 0 {
            Text("\(fleet.readyCount) \(fleet.readyCount == 1 ? "runner is" : "runners are") ready for jobs.").font(HG.ui(11)).foregroundStyle(HG.green)
        }
    }
}
