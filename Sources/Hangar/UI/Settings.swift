import SwiftUI

struct UpdatesPanel: View {
    @Environment(AppState.self) private var app
    var body: some View {
        let u = app.updater
        Panel(padding: 18) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Stencil("Updates", color: HG.text)
                    Spacer()
                    Text("Version \(u.current)").font(HG.mono(11.5, .medium)).foregroundStyle(HG.dim)
                }
                HStack(spacing: 10) {
                    Group {
                        if u.installing {
                            Text("Downloading the update…")
                        } else if u.available, let v = u.latest {
                            Text("Version \(v) is available.").foregroundStyle(HG.amber)
                        } else if let e = u.error {
                            Text(e).foregroundStyle(HG.dim)
                        } else if u.lastCheck != nil {
                            Text("Hangar is up to date.").foregroundStyle(HG.green)
                        } else {
                            Text("Not checked yet.")
                        }
                    }
                    .font(HG.ui(12))
                    .foregroundStyle(HG.dim)
                    Spacer()
                    Button { Task { await u.check() } } label: { HStack { if u.checking { ProgressView().controlSize(.small) }; Text("Check now") } }
                        .buttonStyle(GhostButtonStyle())
                        .disabled(u.checking || u.installing)
                    if u.available {
                        Button("Update") { Task { await u.install() } }
                            .buttonStyle(AmberButtonStyle())
                            .disabled(u.installing)
                    }
                }
                Text("Hangar checks GitHub every \(app.isMonitor ? "15 minutes, also for the runner Macs" : "6 hours"). The bays keep running during an update.").font(HG.ui(11.5)).foregroundStyle(HG.faint)
            }
        }
    }
}

struct KVSmall: View {
    let key: String
    let value: String
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Stencil(key, color: HG.faint, size: 8.5)
            Text(value).font(HG.mono(13, .semibold)).foregroundStyle(HG.text)
        }
    }
}

struct SettingsView: View {
    @Environment(AppState.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var bays = 0
    @State private var cpu = 4
    @State private var mem = 8
    @State private var disk = 100
    @State private var newToken = ""
    @State private var tokenMessage: String?
    @State private var confirmRemove = false
    @State private var loginItem = false
    @State private var keepAwake = true
    @State private var lidAwake = true
    @State private var displayOn = false
    @State private var newName = ""
    @State private var renameMessage: String?
    @State private var confirmRename = false
    @State private var powerMessage: String?
    @State private var applyingPower = false
    let hw = HardwareProbe.info()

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
                            Stencil("Bays", color: HG.text)
                            let rec = HardwareProbe.recommend(hw, docker: app.config.dockerMode != .none).count
                            HStack(spacing: 14) {
                                Text("\(bays)").font(HG.mono(30, .bold)).foregroundStyle(HG.amber).frame(width: 50, alignment: .leading)
                                Stepper2(value: $bays, range: 0...16)
                                Text("Recommended: \(rec)").font(HG.ui(12)).foregroundStyle(HG.dim)
                                Spacer()
                                Button("Apply") { Task { await app.setBayCount(bays, byHand: true) } }
                                    .buttonStyle(AmberButtonStyle())
                                    .disabled(bays == app.slots.count || app.operation != nil)
                            }
                            Text("Hangar adds or removes bays at the end of the list. A bay that runs a job is removed after the job ends.")
                                .font(HG.ui(11.5)).foregroundStyle(HG.faint)
                        }
                    }
                    Panel(padding: 18) {
                        VStack(alignment: .leading, spacing: 12) {
                            Stencil("Mac name", color: HG.text)
                            HStack(alignment: .bottom, spacing: 10) {
                                HGField(title: "Name", text: $newName, placeholder: app.config.machineName)
                                Button("Rename") { confirmRename = true }
                                    .buttonStyle(GhostButtonStyle())
                                    .disabled(HardwareProbe.sanitize(newName).isEmpty || HardwareProbe.sanitize(newName) == app.config.machineName || app.operation != nil || app.slots.isEmpty)
                                    .padding(.bottom, 6)
                            }
                            let safe = HardwareProbe.sanitize(newName)
                            if !safe.isEmpty && safe != app.config.machineName, let first = app.slots.first {
                                Text("\(first.name) → \(safe)-\(first.index)" + (app.slots.count > 1 ? "  (and \(app.slots.count - 1) more)" : ""))
                                    .font(HG.mono(11)).foregroundStyle(HG.amber)
                            }
                            Text("Hangar renames one bay at a time. It waits until the bay is idle, so the other bays keep taking jobs. Work folders stay. Docker volumes named after a bay start empty.")
                                .font(HG.ui(11.5)).foregroundStyle(HG.faint).fixedSize(horizontal: false, vertical: true)
                            if let t = renameMessage { Text(t).font(HG.ui(11.5)).foregroundStyle(t.hasPrefix("Renamed") ? HG.green : HG.red) }
                        }
                    }
                    .confirmationDialog("Rename \(app.slots.count) bays to \(HardwareProbe.sanitize(newName))-…?", isPresented: $confirmRename) {
                        Button("Rename") {
                            Task { renameMessage = await app.renameMac(to: newName) ?? "Renamed. GitHub shows the new names now." }
                        }
                    } message: {
                        Text("Each bay is off for about 10 seconds while it gets its new name.")
                    }
                    if app.config.dockerMode == .colima {
                        Panel(padding: 18) {
                            VStack(alignment: .leading, spacing: 14) {
                                Stencil("Docker VM", color: HG.text)
                                SliderRow(title: "CPU", value: $cpu, range: 2...max(2, hw.totalCores), unit: "cores")
                                SliderRow(title: "Memory", value: $mem, range: 2...max(4, Int(hw.memGB) - 4), unit: "GB")
                                SliderRow(title: "Disk", value: $disk, range: max(40, app.config.dockerDiskGB)...max(app.config.dockerDiskGB + 10, 500), unit: "GB", step: 10)
                                HStack {
                                    Text("Docker restarts. Running jobs that use Docker fail.").font(HG.ui(11.5)).foregroundStyle(HG.faint)
                                    Spacer()
                                    Button("Apply") {
                                        app.config.dockerCPU = cpu
                                        app.config.dockerMemoryGB = mem
                                        app.config.dockerDiskGB = disk
                                        app.config.save()
                                        Task { await app.docker.apply(app.config) }
                                    }
                                    .buttonStyle(GhostButtonStyle())
                                    .disabled(cpu == app.config.dockerCPU && mem == app.config.dockerMemoryGB && disk == app.config.dockerDiskGB)
                                }
                            }
                        }
                    }
                    Panel(padding: 18) {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack {
                                Stencil("Power", color: HG.text)
                                Spacer()
                                if let p = app.power { Chip(text: p.fullyAwake ? "AWAKE" : "CAN SLEEP", color: p.fullyAwake ? HG.green : HG.amber) }
                            }
                            PowerToggle(title: "Never sleep on the power adapter", text: "The bays stay online when nobody uses this Mac.", isOn: $keepAwake)
                            if app.power?.hasLid ?? false {
                                PowerToggle(title: "Stay awake with the lid closed", text: "Keep the Mac on power and give it space for air. On battery it does not sleep until the battery is empty.", isOn: $lidAwake)
                            }
                            PowerToggle(title: "Keep the display on", text: "Only on the power adapter. With the lid closed the display is always off.", isOn: $displayOn)
                            if let b = app.battery {
                                Rectangle().fill(HG.stroke).frame(height: 1)
                                HStack(spacing: 16) {
                                    KVSmall(key: "Battery", value: "\(b.percent)%")
                                    KVSmall(key: "Health", value: b.healthPercent.map { "\($0)%" } ?? "–")
                                    KVSmall(key: "Cycles", value: b.cycles.map(String.init) ?? "–")
                                    KVSmall(key: "Limit", value: b.limit.map { "\($0)%" } ?? (b.limitKnown ? "none" : "?"))
                                }
                                ChargeLimitNote(battery: b)
                                Rectangle().fill(HG.stroke).frame(height: 1)
                            }
                            HStack {
                                if let t = powerMessage { Text(t).font(HG.ui(11.5)).foregroundStyle(t.hasPrefix("Saved") ? HG.green : HG.red) }
                                Spacer()
                                Button {
                                    applyingPower = true
                                    Task {
                                        powerMessage = await app.setPower(keepAwake: keepAwake, lidAwake: lidAwake && (app.power?.hasLid ?? false), displayOn: displayOn) ?? "Saved."
                                        applyingPower = false
                                    }
                                } label: { HStack { if applyingPower { ProgressView().controlSize(.small) }; Text("Apply") } }
                                .buttonStyle(GhostButtonStyle())
                                .disabled(applyingPower || (keepAwake == (app.power?.awakeOnAC ?? !keepAwake) && lidAwake == (app.power?.sleepDisabled ?? !lidAwake) && displayOn == (app.power?.displayAwake ?? !displayOn)))
                            }
                        }
                    }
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
                            if let t = tokenMessage { Text(t).font(HG.ui(11.5)).foregroundStyle(t.hasPrefix("Saved") ? HG.green : HG.red) }
                        }
                    }
                    Panel(padding: 18) {
                        VStack(alignment: .leading, spacing: 12) {
                            Stencil("This Mac", color: HG.text)
                            Toggle("Open Hangar at login", isOn: $loginItem)
                                .toggleStyle(.switch).tint(HG.amber).font(HG.ui(12.5)).foregroundStyle(HG.text)
                                .onChange(of: loginItem) { app.launchAtLogin = loginItem }
                            Text("The bays start at login without the app. This only opens the dashboard.").font(HG.ui(11.5)).foregroundStyle(HG.faint)
                            Toggle("Adjust the number of bays automatically", isOn: Binding(get: { app.config.autoCapacity }, set: { app.config.autoCapacity = $0; app.config.save() }))
                                .toggleStyle(.switch).tint(HG.amber).font(HG.ui(12.5)).foregroundStyle(HG.text)
                            Text("Hangar learns from 5 hours of full load. It adds or removes at most one bay per day, never above the safe maximum or below half of the recommended number, and never stops a bay that runs a job.")
                                .font(HG.ui(11.5)).foregroundStyle(HG.faint).fixedSize(horizontal: false, vertical: true)
                            Toggle("Share stats on the local network", isOn: Binding(get: { app.config.shareStats }, set: { app.config.shareStats = $0; app.config.save() }))
                                .toggleStyle(.switch).tint(HG.amber).font(HG.ui(12.5)).foregroundStyle(HG.text)
                            Text("A Hangar monitor on the same network can then show CPU, memory and disk of this Mac. Hangar shares only these numbers, the bay names and the progress of a change of the bays, without a password. Hangar must be open.")
                                .font(HG.ui(11.5)).foregroundStyle(HG.faint).fixedSize(horizontal: false, vertical: true)
                            Toggle("Let a monitor update Hangar on this Mac", isOn: Binding(get: { app.config.remoteUpdate }, set: { app.config.remoteUpdate = $0; app.config.save() }))
                                .toggleStyle(.switch).tint(HG.amber).font(HG.ui(12.5)).foregroundStyle(HG.text)
                                .disabled(!app.config.shareStats)
                            Text("A monitor on the same network can start the update to the newest Hangar release. The bays keep running.")
                                .font(HG.ui(11.5)).foregroundStyle(HG.faint).fixedSize(horizontal: false, vertical: true)
                            Toggle("Let a monitor change the number of bays", isOn: Binding(get: { app.config.remoteBays }, set: { app.config.remoteBays = $0; app.config.save() }))
                                .toggleStyle(.switch).tint(HG.amber).font(HG.ui(12.5)).foregroundStyle(HG.text)
                                .disabled(!app.config.shareStats)
                            Text("A monitor on the same network can set 1 bay up to the safe maximum of this Mac, without a password. A bay that runs a job is removed after the job ends.")
                                .font(HG.ui(11.5)).foregroundStyle(HG.faint).fixedSize(horizontal: false, vertical: true)
                            Toggle("Share the tool cache between bays", isOn: Binding(get: { app.config.sharedToolCache }, set: { app.config.sharedToolCache = $0; app.config.save(); Task { await app.reapplyEnvironment() } }))
                                .toggleStyle(.switch).tint(HG.amber).font(HG.ui(12.5)).foregroundStyle(HG.text)
                        }
                    }
                    UpdatesPanel()
                    Panel(padding: 18) {
                        VStack(alignment: .leading, spacing: 10) {
                            Stencil("Remove", color: HG.red)
                            Text("Removes all bays from GitHub and from this Mac, stops Docker and deletes the token. Downloaded tools and caches stay in ~/.hangar.")
                                .font(HG.ui(12)).foregroundStyle(HG.dim).fixedSize(horizontal: false, vertical: true)
                            Button("Remove this Mac…") { confirmRemove = true }
                                .buttonStyle(GhostButtonStyle(tint: HG.red))
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }
            .scrollIndicators(.never)
        }
        .frame(width: 600, height: 680)
        .background(HG.bg)
        .onAppear {
            bays = app.slots.count
            newName = app.config.machineName
            cpu = app.config.dockerCPU
            mem = app.config.dockerMemoryGB
            disk = app.config.dockerDiskGB
            loginItem = app.launchAtLogin
            keepAwake = app.power?.awakeOnAC ?? app.config.keepAwake
            lidAwake = app.power?.sleepDisabled ?? app.config.lidAwake
            displayOn = app.power?.displayAwake ?? app.config.displayAwake
        }
        .task {
            app.power = await PowerManager.status()
            keepAwake = app.power?.awakeOnAC ?? keepAwake
            lidAwake = app.power?.sleepDisabled ?? lidAwake
            displayOn = app.power?.displayAwake ?? displayOn
            app.battery = await BatteryReader.read()
        }
        .confirmationDialog("Remove this Mac from Hangar?", isPresented: $confirmRemove) {
            Button("Remove \(app.slots.count) bays", role: .destructive) {
                Task { await app.removeEverything(); dismiss() }
            }
        } message: {
            Text("Running jobs stop. GitHub sends new jobs to other runners.")
        }
    }
}
