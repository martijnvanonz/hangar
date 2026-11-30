import SwiftUI
import AppKit

struct BayDetailView: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    let slot: RunnerSlot
    @State private var log = ""

    var body: some View {
        let st = slot.state
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Stencil(String(format: "Bay %02d", slot.index), color: HG.faint)
                    Text(slot.name).font(HG.mono(18, .semibold)).foregroundStyle(HG.text)
                }
                StatusPill(state: st)
                Spacer()
                if slot.loaded {
                    Button { Task { await app.restartSlot(slot) } } label: { Label("Restart", systemImage: "arrow.clockwise") }.buttonStyle(GhostButtonStyle())
                    Button { Task { await app.stopSlot(slot) } } label: { Label("Stop", systemImage: "stop.fill") }.buttonStyle(GhostButtonStyle())
                } else {
                    Button { Task { await app.startSlot(slot) } } label: { Label("Start", systemImage: "play.fill") }.buttonStyle(GhostButtonStyle(tint: HG.green))
                }
                Button { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: slot.dir) } label: { Image(systemName: "folder") }
                    .buttonStyle(IconButtonStyle()).help("Show in Finder")
                Button { dismiss() } label: { Image(systemName: "xmark") }.buttonStyle(IconButtonStyle())
            }
            .padding(20)
            RunwayLights(color: st.color, active: st == .busy, dimmed: st == .stopped, count: 40).padding(.horizontal, 20)

            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 10) {
                    Stencil("Recent jobs")
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            if let job = slot.currentJob {
                                JobRow(name: job, result: "Running", color: HG.amber, when: slot.jobStarted)
                            }
                            ForEach(slot.history.reversed()) { r in
                                JobRow(name: r.name, result: r.result, color: r.succeeded ? HG.green : (r.failed ? HG.red : HG.faint), when: r.finished)
                            }
                            if slot.history.isEmpty && slot.currentJob == nil {
                                Text("No jobs yet.").font(HG.ui(12)).foregroundStyle(HG.faint)
                            }
                        }
                    }
                    .scrollIndicators(.never)
                }
                .frame(width: 230)

                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Stencil("Runner output")
                        Spacer()
                        Button("Open full log") { NSWorkspace.shared.open(URL(fileURLWithPath: slot.logPath)) }
                            .buttonStyle(.plain).font(HG.ui(11)).foregroundStyle(HG.dim)
                    }
                    ScrollViewReader { proxy in
                        ScrollView {
                            Text(log.isEmpty ? "No output yet." : log)
                                .font(HG.mono(11))
                                .foregroundStyle(HG.text.opacity(0.85))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                                .padding(12)
                            Color.clear.frame(height: 1).id("end")
                        }
                        .background(RoundedRectangle(cornerRadius: 10).fill(HG.well))
                        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(HG.stroke))
                        .onChange(of: log) { proxy.scrollTo("end", anchor: .bottom) }
                    }
                }
            }
            .padding(20)
        }
        .frame(width: 860, height: 580)
        .background(HG.bg)
        .task {
            while !Task.isCancelled {
                let path = slot.logPath
                let text = await Task.detached { RunnerLog.tail(path, bytes: 24_000) }.value
                if text != log { log = text }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }
}

struct JobRow: View {
    let name: String
    let result: String
    let color: Color
    let when: Date?
    var body: some View {
        HStack(alignment: .top, spacing: 9) {
            Circle().fill(color).frame(width: 7, height: 7).padding(.top, 5)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(HG.ui(12.5, .medium)).foregroundStyle(HG.text).lineLimit(2)
                Text("\(result) · \(Fmt.ago(when))").font(HG.mono(10)).foregroundStyle(HG.faint)
            }
        }
    }
}
