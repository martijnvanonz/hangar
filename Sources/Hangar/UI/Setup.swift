import SwiftUI
import AppKit

struct InstallTask: Identifiable {
    enum Status { case waiting, running, done, failed, skipped }
    let id: String
    var title: String
    var detail = ""
    var progress: Double?
    var status: Status = .waiting
}

@MainActor @Observable
final class SetupModel {
    enum Step: Int, CaseIterable {
        case connect, hardware, name, docker, launch
        var title: String { ["Connect GitHub", "Hardware test", "Name this Mac", "Docker", "Launch"][rawValue] }
        var hint: String { ["Organization and token", "How many bays fit", "Runner names and labels", "Containers for your jobs", "Register and start"][rawValue] }
    }

    var step: Step = .connect
    var mode: HangarConfig.Mode = .runner
    var org = ""
    var token = ""
    var connecting = false
    var connectError: String?
    var connectedOrg: String?
    /// The login that the last good connect gave. A change of the organization field to this value is not an edit by the user.
    var verifiedLogin: String?
    /// More than one organization fits the token: the user selects one.
    var orgChoices: [String] = []
    var groups: [GitHubAPI.RunnerGroup] = []
    var groupID = 1
    var existingRunners: [GitHubAPI.Runner] = []

    var hw = HardwareProbe.info()
    var benchRunning = false
    var benchDone = false
    var benchPhase = 0
    var single: Double?
    var multi: Double?
    var diskW: Double?
    var diskR: Double?
    var net: Double?
    var useDocker = true { didSet { applyRecommendation() } }
    /// Xcode Command Line Tools (git, make, clang, python3). nil = not checked yet.
    var cltInstalled: Bool?
    var cltWaiting = false
    var keepAwake = true
    var lidAwake = true
    var displayOn = false
    var power: PowerManager.Status?
    var battery: BatteryStatus?
    var count = 2

    var machineName = HardwareProbe.defaultName()
    var extraLabels = ""
    var dockerMode: HangarConfig.DockerMode = .colima
    var existingDocker = false
    var dockerCPU = 4
    var dockerMem = 8
    var dockerDisk = 100

    var tasks: [InstallTask] = []
    var installing = false
    var installDone = false
    var installError: String?
    var builtConfig: HangarConfig?

    var rec: Recommendation { HardwareProbe.recommend(hw, docker: useDocker) }
    var safeName: String { HardwareProbe.sanitize(machineName) }
    var bayNames: [String] { (1...max(1, count)).map { "\(safeName)-\($0)" } }
    var labelList: [String] {
        extraLabels.split(whereSeparator: { $0 == "," || $0 == " " }).map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
    var collisions: [String] { bayNames.filter { n in existingRunners.contains { $0.name == n } } }
    var groupName: String { groups.first { $0.id == groupID }?.name ?? "Default" }

    func connect() async {
        connecting = true
        connectError = nil
        let api = GitHubAPI(token: token.trimmingCharacters(in: .whitespacesAndNewlines))
        var o = org.trimmingCharacters(in: .whitespacesAndNewlines)
        orgChoices = []
        if o.isEmpty {
            // No name typed: ask GitHub which organizations the token can see.
            let found = ((try? await api.myOrgs()) ?? []).map(\.login)
            if found.count == 1 {
                o = found[0]
            } else {
                orgChoices = found
                connectError = found.isEmpty ? "Type the name of the organization. A fine-grained token does not tell Hangar which organization it is for." : nil
                connectedOrg = nil
                connecting = false
                return
            }
        }
        do {
            let info = try await api.org(o)
            existingRunners = try await api.runners(o)
            groups = (try? await api.runnerGroups(o)) ?? []
            groupID = groups.first(where: { $0.name == "Default" })?.id ?? groups.first?.id ?? 1
            verifiedLogin = info.login
            org = info.login
            connectedOrg = info.name ?? info.login
        } catch {
            connectError = error.localizedDescription
            connectedOrg = nil
        }
        connecting = false
    }

    /// git must really run: /usr/bin/git is only a stub until the tools are installed.
    static func commandLineToolsReady() async -> Bool {
        guard await Shell.run("/usr/bin/xcode-select", ["-p"]).ok else { return false }
        return await Shell.run("/usr/bin/xcrun", ["--find", "git"]).ok
    }

    func checkCommandLineTools() async {
        cltInstalled = await Self.commandLineToolsReady()
    }

    /// Apple's "Install Command Line Developer Tools" app, which xcode-select --install opens.
    static let installerID = "com.apple.dt.CommandLineTools.installondemand"
    static func installerApp() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: installerID).first
    }

    /// Brings Apple's installer window in front of Hangar. macOS opens it behind the active app.
    @discardableResult
    static func showInstaller() -> Bool {
        guard let app = installerApp() else { return false }
        NSApp.yieldActivation(to: app)
        app.activate(options: [.activateAllWindows])
        return true
    }

    /// Opens Apple's installer (it needs one click from the user) and brings it to the front.
    /// Stops waiting when the tools are ready, or when the installer closes without installing.
    func installCommandLineTools() async {
        _ = await Shell.run("/usr/bin/xcode-select", ["--install"])
        cltWaiting = true
        var seen = false, gone = 0, elapsed = 0
        while cltWaiting && elapsed < 3600 {
            if elapsed < 12, Self.showInstaller() { seen = true }
            try? await Task.sleep(for: .seconds(2))
            elapsed += 2
            if await Self.commandLineToolsReady() { break }
            if Self.installerApp() != nil { seen = true; gone = 0 } else { gone += 1 }
            if (seen && gone >= 3) || (!seen && elapsed >= 30) { break }
        }
        cltWaiting = false
        await checkCommandLineTools()
    }

    /// The button "Show Apple's window": the installer can be behind Hangar. Opens it again when it is closed.
    func showOrReopenInstaller() async {
        if !Self.showInstaller() { _ = await Shell.run("/usr/bin/xcode-select", ["--install"]) }
    }

    func checkAgain() async {
        await checkCommandLineTools()
        if cltInstalled == true { cltWaiting = false }
    }

    func applyRecommendation() {
        count = rec.count
        let d = HardwareProbe.dockerDefaults(hw, bays: count)
        dockerCPU = d.cpu
        dockerMem = d.mem
        dockerDisk = d.disk
        if !useDocker { dockerMode = .none } else if dockerMode == .none { dockerMode = existingDocker ? .existing : .colima }
    }

    func runBench() async {
        guard !benchRunning else { return }
        benchRunning = true
        benchDone = false
        single = nil; multi = nil; diskW = nil; diskR = nil; net = nil
        hw = HardwareProbe.info()
        let cores = hw.totalCores
        benchPhase = 1
        single = await Task.detached { HardwareProbe.cpuBench(threads: 1, seconds: 2) }.value
        benchPhase = 2
        multi = await Task.detached { HardwareProbe.cpuBench(threads: cores, seconds: 3) }.value
        benchPhase = 3
        let disk = await Task.detached { HardwareProbe.diskBench() }.value
        diskW = disk.write
        diskR = disk.read
        benchPhase = 4
        var url = "https://github.com/actions/runner/releases/download/v2.338.2/actions-runner-osx-arm64-2.338.2.tar.gz"
        if let p = try? await RunnerInstaller.latestPackage(token: nil) { url = p.asset.browser_download_url }
        net = await HardwareProbe.netBench(url: url)
        existingDocker = await DockerController.detectExisting()
        await checkCommandLineTools()
        benchPhase = 5
        benchRunning = false
        benchDone = true
        applyRecommendation()
    }

    private func set(_ id: String, _ status: InstallTask.Status? = nil, detail: String? = nil, progress: Double?? = nil) {
        guard let i = tasks.firstIndex(where: { $0.id == id }) else { return }
        if let status { tasks[i].status = status }
        if let detail { tasks[i].detail = detail }
        if let progress { tasks[i].progress = progress }
    }

    func install() async {
        installing = true
        installError = nil
        let tok = token.trimmingCharacters(in: .whitespacesAndNewlines)
        var c = HangarConfig()
        c.org = org
        c.machineName = safeName
        c.extraLabels = labelList.filter { $0 != "docker" }
        c.runnerGroupID = groupID
        c.runnerGroupName = groupName
        c.dockerMode = useDocker ? dockerMode : .none
        c.dockerCPU = dockerCPU
        c.dockerMemoryGB = dockerMem
        c.dockerDiskGB = dockerDisk
        let names = (1...count).map { c.slotName($0) }

        let wantLid = lidAwake && (power?.hasLid ?? true)
        var list = [InstallTask(id: "token", title: "Save the token on this Mac")]
        let changePower = keepAwake || wantLid || displayOn
        if changePower { list.append(InstallTask(id: "power", title: "Keep this Mac awake")) }
        list += [
                    InstallTask(id: "runner", title: "Download the GitHub runner")]
        if c.dockerMode == .colima {
            list.append(InstallTask(id: "tools", title: "Install Colima and the Docker CLI"))
            list.append(InstallTask(id: "vm", title: "Start the Docker VM"))
        }
        list += names.enumerated().map { InstallTask(id: "bay-\($0.offset)", title: String(format: "Bay %02d · %@", $0.offset + 1, $0.element)) }
        tasks = list

        do {
            set("token", .running)
            Paths.ensure()
            guard TokenStore.save(tok) else { throw HangarError("Hangar could not save the token in ~/.hangar.") }
            c.save()
            set("token", .done)

            if changePower {
                set("power", .running, detail: "macOS asks for your password")
                let before = await PowerManager.status()
                if let mins = before.acSleepMinutes, mins > 0 { c.previousACSleep = mins }
                if let mins = before.acDisplaySleepMinutes, mins > 0 { c.previousDisplaySleep = mins }
                do {
                    try await PowerManager.apply(keepAwake: keepAwake, lidAwake: wantLid, displayOn: displayOn,
                                                 restoreSleep: c.previousACSleep, restoreDisplay: c.previousDisplaySleep)
                    c.keepAwake = keepAwake
                    c.lidAwake = wantLid
                    c.displayAwake = displayOn
                    set("power", .done, detail: [keepAwake ? "No sleep on the power adapter" : nil, wantLid ? "no sleep with the lid closed" : nil, displayOn ? "display stays on" : nil].compactMap { $0 }.joined(separator: " · "))
                } catch {
                    c.keepAwake = false
                    c.lidAwake = false
                    c.displayAwake = false
                    set("power", .skipped, detail: "Skipped. You can turn it on later in Settings.")
                }
                c.save()
            } else {
                c.keepAwake = false
                c.lidAwake = false
            }

            set("runner", .running)
            let pkg = try await RunnerInstaller.ensurePackage(token: tok) { p in Task { @MainActor in self.set("runner", progress: .some(p)) } }
            set("runner", .done, detail: (pkg as NSString).lastPathComponent, progress: .some(nil))

            if c.dockerMode == .colima {
                set("tools", .running)
                try await DockerController.installTools(token: tok) { text, p in
                    Task { @MainActor in self.set("tools", detail: text, progress: .some(p)) }
                }
                set("tools", .done, detail: "Installed in ~/.hangar/tools", progress: .some(nil))
                set("vm", .running, detail: "The first start downloads a Linux image")
                try await DockerController.startAndWait(c) { text in Task { @MainActor in self.set("vm", detail: text) } }
                set("vm", .done, detail: "\(c.dockerCPU) CPU · \(c.dockerMemoryGB) GB · \(c.dockerDiskGB) GB disk")
            }

            for (i, name) in names.enumerated() {
                let id = "bay-\(i)"
                set(id, .running)
                try await RunnerInstaller.install(name: name, config: c, token: tok, package: pkg) { text in
                    Task { @MainActor in self.set(id, detail: text) }
                }
                set(id, .done, detail: "Started")
                c.slots.append(name)
                c.save()
            }
            builtConfig = c
            installDone = true
        } catch {
            installError = error.localizedDescription
            if let i = tasks.firstIndex(where: { $0.status == .running }) {
                tasks[i].status = .failed
                tasks[i].detail = error.localizedDescription
            }
            c.save()
        }
        installing = false
    }
}

struct SetupView: View {
    @Environment(AppState.self) private var app
    @State private var m = SetupModel()

    var body: some View {
        HStack(spacing: 0) {
            SetupRail(m: m).frame(width: 280)
            Rectangle().fill(HG.stroke).frame(width: 1).ignoresSafeArea()
            VStack(spacing: 0) {
                ScrollView {
                    Group {
                        switch m.step {
                        case .connect: ConnectStep(m: m)
                        case .hardware: HardwareStep(m: m)
                        case .name: NameStep(m: m)
                        case .docker: DockerStep(m: m)
                        case .launch: LaunchStep(m: m)
                        }
                    }
                    .frame(maxWidth: 720, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 52)
                    .padding(.top, 58)
                    .padding(.bottom, 30)
                    .id(m.step)
                    .transition(.asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity), removal: .opacity))
                }
                .scrollIndicators(.never)
                SetupFooter(m: m)
            }
        }
        .animation(.easeInOut(duration: 0.3), value: m.step)
        .onAppear(perform: debugPreset)
    }

    /// HANGAR_SETUP_STEP=hardware|name|docker|launch with fake values, for screenshots.
    private func debugPreset() {
        guard let s = ProcessInfo.processInfo.environment["HANGAR_SETUP_STEP"] else { return }
        m.org = "acme"
        m.connectedOrg = "Acme"
        m.groups = [GitHubAPI.RunnerGroup(id: 1, name: "Default", visibility: "all", allows_public_repositories: false)]
        m.single = 2140; m.multi = 19800; m.diskW = 5200; m.diskR = 6100; m.net = 412
        m.benchDone = true; m.benchPhase = 5
        m.cltInstalled = !s.hasPrefix("hardware-clt")
        m.cltWaiting = s == "hardware-clt-wait"
        m.applyRecommendation()
        switch s {
        case "hardware", "hardware-clt", "hardware-clt-wait": m.step = .hardware
        case "name": m.step = .name
        case "docker": m.step = .docker
        case "launch": m.step = .launch
        case "monitor": m.mode = .monitor
        case "monitor-token": m.mode = .monitor; m.connectedOrg = nil
        case "installing":
            m.step = .launch
            m.installing = true
            m.tasks = [InstallTask(id: "a", title: "Save the token on this Mac", status: .done),
                       InstallTask(id: "b", title: "Download the GitHub runner", detail: "actions-runner-osx-arm64-2.338.2.tar.gz", status: .done),
                       InstallTask(id: "c", title: "Install Colima and the Docker CLI", detail: "Downloading Docker CLI", progress: 0.62, status: .running),
                       InstallTask(id: "d", title: "Start the Docker VM"),
                       InstallTask(id: "e", title: "Bay 01 · \(m.safeName)-1"),
                       InstallTask(id: "f", title: "Bay 02 · \(m.safeName)-2")]
        default: break
        }
    }
}

struct SetupRail: View {
    let m: SetupModel
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                HangarMark().frame(width: 30, height: 27)
                VStack(alignment: .leading, spacing: 2) {
                    Text("HANGAR").font(HG.mono(17, .bold)).tracking(5).foregroundStyle(HG.text)
                    Text("Runners for GitHub Actions").font(HG.ui(11)).foregroundStyle(HG.dim)
                }
            }
            .padding(.top, 56)
            .padding(.bottom, 44)

            VStack(alignment: .leading, spacing: 4) {
                ForEach(m.mode == .monitor ? [SetupModel.Step.connect] : SetupModel.Step.allCases, id: \.self) { s in
                    let done = s.rawValue < m.step.rawValue || (s == .launch && m.installDone)
                    let current = s == m.step
                    HStack(spacing: 14) {
                        ZStack {
                            Circle().strokeBorder(current ? HG.amber : (done ? HG.green.opacity(0.6) : HG.strokeHi), lineWidth: 1.5)
                            if done {
                                Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(HG.green)
                            } else {
                                Text("\(s.rawValue + 1)").font(HG.mono(11, .bold)).foregroundStyle(current ? HG.amber : HG.faint)
                            }
                        }
                        .frame(width: 26, height: 26)
                        .shadow(color: current ? HG.amber.opacity(0.5) : .clear, radius: 6)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(s.title).font(HG.ui(13, current ? .semibold : .regular)).foregroundStyle(current ? HG.text : (done ? HG.dim : HG.faint))
                            Text(s.hint).font(HG.ui(10.5)).foregroundStyle(HG.faint)
                        }
                    }
                    .padding(.vertical, 9)
                    if s != .launch && m.mode != .monitor {
                        Rectangle().fill(done ? HG.green.opacity(0.35) : HG.stroke).frame(width: 1.5, height: 10).padding(.leading, 12)
                    }
                }
            }
            Spacer()
            VStack(alignment: .leading, spacing: 4) {
                Stencil("This Mac", color: HG.faint, size: 9)
                Text(m.hw.chip).font(HG.mono(12, .semibold)).foregroundStyle(HG.text)
                Text("\(m.hw.totalCores) cores · \(Int(m.hw.memGB.rounded())) GB · \(m.hw.osVersion)").font(HG.mono(10.5)).foregroundStyle(HG.dim)
            }
            .padding(.bottom, 26)
        }
        .padding(.horizontal, 28)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color.black.opacity(0.22))
    }
}

struct SetupFooter: View {
    @Environment(AppState.self) private var app
    let m: SetupModel

    var body: some View {
        HStack(spacing: 12) {
            if m.step != .connect && !m.installing && !m.installDone {
                Button { m.step = SetupModel.Step(rawValue: m.step.rawValue - 1)! } label: { Label("Back", systemImage: "chevron.left") }
                    .buttonStyle(GhostButtonStyle())
            }
            Spacer()
            primary
        }
        .padding(.horizontal, 52)
        .padding(.vertical, 18)
        .background(Color.black.opacity(0.18))
        .overlay(alignment: .top) { Rectangle().fill(HG.stroke).frame(height: 1) }
    }

    @ViewBuilder private var primary: some View {
        switch m.step {
        case .connect:
            if m.connectedOrg == nil {
                Button { Task { await m.connect() } } label: {
                    HStack { if m.connecting { ProgressView().controlSize(.small) }; Text("Connect") }
                }
                .buttonStyle(AmberButtonStyle())
                .disabled(m.token.count < 20 || m.connecting)
                .keyboardShortcut(.defaultAction)
            } else if m.mode == .monitor {
                Button("Open the monitor") { app.finishMonitorSetup(org: m.org, token: m.token.trimmingCharacters(in: .whitespacesAndNewlines)) }
                    .buttonStyle(AmberButtonStyle())
                    .keyboardShortcut(.defaultAction)
            } else {
                next("Continue")
            }
        case .hardware:
            next("Continue").disabled(!m.benchDone || m.cltInstalled != true)
        case .name:
            next("Continue").disabled(m.safeName.isEmpty)
        case .docker:
            next("Continue")
        case .launch:
            if m.installDone {
                Button("Open dashboard") { if let c = m.builtConfig { app.finishSetup(c, token: m.token.trimmingCharacters(in: .whitespacesAndNewlines)) } }
                    .buttonStyle(AmberButtonStyle())
                    .keyboardShortcut(.defaultAction)
            } else {
                Button { Task { await m.install() } } label: {
                    HStack {
                        if m.installing { ProgressView().controlSize(.small) }
                        Text(m.installError != nil ? "Try again" : (m.installing ? "Launching…" : "Launch \(m.count) \(m.count == 1 ? "bay" : "bays")"))
                    }
                }
                .buttonStyle(AmberButtonStyle())
                .disabled(m.installing)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    private func next(_ title: String) -> some View {
        Button { m.step = SetupModel.Step(rawValue: m.step.rawValue + 1)! } label: { Label(title, systemImage: "chevron.right").labelStyle(TrailingIcon()) }
            .buttonStyle(AmberButtonStyle())
            .keyboardShortcut(.defaultAction)
    }
}

struct TrailingIcon: LabelStyle {
    func makeBody(configuration: Configuration) -> some View { HStack(spacing: 6) { configuration.title; configuration.icon.font(.system(size: 10, weight: .bold)) } }
}

struct StepTitle: View {
    let kicker: String
    let title: String
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Stencil(kicker, color: HG.amber)
            Text(title).font(HG.ui(30, .semibold)).foregroundStyle(HG.text)
            Text(text).font(HG.ui(14)).foregroundStyle(HG.dim).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.bottom, 28)
    }
}

// MARK: - Step 1

struct ConnectStep: View {
    @Bindable var m: SetupModel
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            StepTitle(kicker: "Step 1", title: "Connect to GitHub",
                      text: m.mode == .monitor
                        ? "Hangar shows all runners of your organization, their jobs and the queue. This Mac runs no jobs. It needs a token that can read. The token stays on this Mac, in a file that only your user can read."
                        : "Hangar registers this Mac's runners in your organization. It needs a token that can manage self-hosted runners. The token stays on this Mac, in a file that only your user can read.")
            VStack(alignment: .leading, spacing: 7) {
                Stencil("Use this Mac as")
                HStack(spacing: 12) {
                    RoleCard(icon: "airplane", title: "Runner", text: "This Mac runs jobs in bays.", selected: m.mode == .runner) { m.mode = .runner }
                    RoleCard(icon: "binoculars.fill", title: "Monitor", text: "This Mac only shows the runners and the queue.", selected: m.mode == .monitor) { m.mode = .monitor }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            HGField(title: "Access token", text: $m.token, placeholder: "github_pat_…", secure: true)
                .onChange(of: m.token) { m.connectedOrg = nil; m.orgChoices = [] }
            HGField(title: "Organization", text: $m.org, placeholder: "my-org")
                .onChange(of: m.org) { if m.org != m.verifiedLogin { m.connectedOrg = nil } }
            if !m.orgChoices.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("This token can see more than one organization. Select one.").font(HG.ui(12.5)).foregroundStyle(HG.dim)
                    FlowRow(spacing: 8) {
                        ForEach(m.orgChoices, id: \.self) { name in
                            Button(name) { m.org = name; Task { await m.connect() } }.buttonStyle(GhostButtonStyle(tint: HG.amber))
                        }
                    }
                }
            }

            if let e = m.connectError {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "xmark.octagon.fill").foregroundStyle(HG.red)
                    Text(e).font(HG.ui(12.5)).foregroundStyle(HG.text)
                }
            }

            if let name = m.connectedOrg {
                Panel {
                    HStack(spacing: 14) {
                        Image(systemName: "checkmark.seal.fill").font(.system(size: 24)).foregroundStyle(HG.green)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Connected to \(name)").font(HG.ui(15, .semibold)).foregroundStyle(HG.text)
                            Text("\(m.existingRunners.count) runners are registered now · \(m.existingRunners.filter { $0.status == "online" }.count) online")
                                .font(HG.mono(11.5)).foregroundStyle(HG.dim)
                        }
                    }
                }
            } else {
                Panel {
                    VStack(alignment: .leading, spacing: 10) {
                        Stencil("Make a token", color: HG.text)
                        TokenLine(n: "1", text: "Open the fine-grained token page on GitHub.")
                        if m.mode == .monitor {
                            TokenLine(n: "2", text: "Resource owner: your organization.")
                            TokenLine(n: "3", text: "Repository access: All repositories. The default, Public repositories, hides your jobs.")
                            TokenLine(n: "4", text: "Repository permissions → Actions: Read-only.")
                            TokenLine(n: "5", text: "Organization permissions → Self-hosted runners: Read-only.")
                            TokenLine(n: "6", text: "A classic token with the repo and admin:org scopes also works.")
                        } else {
                            TokenLine(n: "2", text: "Resource owner: your organization.")
                            TokenLine(n: "3", text: "Organization permissions → Self-hosted runners: Read and write.")
                            TokenLine(n: "4", text: "A classic token with the admin:org scope also works.")
                        }
                        Button {
                            NSWorkspace.shared.open(URL(string: "https://github.com/settings/personal-access-tokens/new")!)
                        } label: { Label("Open GitHub token page", systemImage: "arrow.up.right") }
                            .buttonStyle(GhostButtonStyle())
                            .padding(.top, 4)
                    }
                }
            }
        }
    }
}

struct RoleCard: View {
    let icon: String
    let title: String
    let text: String
    let selected: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: icon).font(.system(size: 16)).foregroundStyle(selected ? HG.amber : HG.dim).frame(width: 22)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).font(HG.ui(14, .semibold)).foregroundStyle(HG.text)
                    Text(text).font(HG.ui(11.5)).foregroundStyle(HG.dim).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: selected ? "largecircle.fill.circle" : "circle").foregroundStyle(selected ? HG.amber : HG.faint)
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(selected ? HG.panelHi : HG.panel))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(selected ? HG.amber.opacity(0.5) : HG.stroke))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct TokenLine: View {
    let n: String
    let text: String
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(n).font(HG.mono(11, .bold)).foregroundStyle(HG.amber).frame(width: 14)
            Text(text).font(HG.ui(12.5)).foregroundStyle(HG.dim)
        }
    }
}

// MARK: - Step 2

struct HardwareStep: View {
    @Bindable var m: SetupModel
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            StepTitle(kicker: "Step 2", title: "Hardware test",
                      text: "Hangar measures this Mac to find how many runners it can carry at the same time. The test takes about 20 seconds.")
            HStack(spacing: 12) {
                SpecTile(title: "Chip", value: m.hw.chip.replacingOccurrences(of: "Apple ", with: ""), sub: m.hw.model)
                SpecTile(title: "Cores", value: "\(m.hw.pCores)P + \(m.hw.eCores)E", sub: "\(m.hw.totalCores) total")
                SpecTile(title: "Memory", value: "\(Int(m.hw.memGB.rounded())) GB", sub: "unified")
                SpecTile(title: "Free disk", value: Fmt.gb(m.hw.diskFreeGB), sub: "of \(Fmt.gb(m.hw.diskTotalGB))")
            }
            ToolsRow(m: m)
            Panel {
                VStack(spacing: 14) {
                    BenchRow(title: "CPU · one core", value: m.single.map { String(format: "%.0f MB/s", $0) }, active: m.benchPhase == 1, fill: m.single.map { min(1, $0 / 3000) })
                    BenchRow(title: "CPU · all cores", value: m.multi.map { String(format: "%.1f GB/s", $0 / 1000) }, active: m.benchPhase == 2, fill: m.multi.map { min(1, $0 / 40000) })
                    BenchRow(title: "Disk · write / read", value: m.diskW.map { String(format: "%.1f / %.1f GB/s", $0 / 1000, (m.diskR ?? 0) / 1000) }, active: m.benchPhase == 3, fill: m.diskW.map { min(1, $0 / 7000) })
                    BenchRow(title: "Network · GitHub", value: m.net.map { String(format: "%.0f Mbit/s", $0) }, active: m.benchPhase == 4, fill: m.net.map { min(1, $0 / 1000) })
                }
            }
            if m.benchDone { RecommendationPanel(m: m) }
        }
        .task { if !m.benchDone { await m.runBench() } }
    }
}

struct ToolsRow: View {
    let m: SetupModel
    var body: some View {
        let ok = m.cltInstalled == true
        HStack(spacing: 14) {
            Image(systemName: ok ? "hammer.fill" : "hammer")
                .font(.system(size: 16))
                .foregroundStyle(ok ? HG.green : (m.cltInstalled == nil ? HG.faint : HG.amber))
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 3) {
                Text("Xcode Command Line Tools").font(HG.ui(13.5, .semibold)).foregroundStyle(HG.text)
                Text(ok ? "git, make, clang and python3 are ready for jobs."
                        : (m.cltWaiting ? "Click Install in Apple's window. It can be behind Hangar. The download takes a few minutes."
                                        : "Jobs need git and make. A new Mac does not have them."))
                    .font(HG.ui(11.5)).foregroundStyle(HG.dim).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            switch m.cltInstalled {
            case .none:
                HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Checking").font(HG.mono(11)).foregroundStyle(HG.dim) }
            case .some(true):
                Chip(text: "INSTALLED", color: HG.green)
            case .some(false):
                if m.cltWaiting {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Button("Show Apple's window") { Task { await m.showOrReopenInstaller() } }.buttonStyle(GhostButtonStyle(tint: HG.amber))
                        Button("Check again") { Task { await m.checkAgain() } }.buttonStyle(GhostButtonStyle())
                    }
                } else {
                    Button("Install") { Task { await m.installCommandLineTools() } }.buttonStyle(AmberButtonStyle())
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(m.cltInstalled == false ? HG.amber.opacity(0.06) : HG.panel))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(m.cltInstalled == false ? HG.amber.opacity(0.35) : HG.stroke))
        .task { if m.cltInstalled == nil { await m.checkCommandLineTools() } }
    }
}

struct SpecTile: View {
    let title: String
    let value: String
    let sub: String
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Stencil(title, color: HG.faint, size: 9)
            Text(value).font(HG.mono(15, .semibold)).foregroundStyle(HG.text).lineLimit(1).minimumScaleFactor(0.7)
            Text(sub).font(HG.mono(10)).foregroundStyle(HG.faint).lineLimit(1)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(HG.panel))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(HG.stroke))
    }
}

struct BenchRow: View {
    let title: String
    let value: String?
    let active: Bool
    let fill: Double?
    var body: some View {
        HStack(spacing: 14) {
            Text(title).font(HG.ui(12.5)).foregroundStyle(HG.dim).frame(width: 150, alignment: .leading)
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.06))
                    if let fill {
                        Capsule().fill(LinearGradient(colors: [HG.amber.opacity(0.6), HG.amber], startPoint: .leading, endPoint: .trailing))
                            .frame(width: max(6, g.size.width * fill))
                            .shadow(color: HG.amber.opacity(0.5), radius: 4)
                    } else if active {
                        TimelineView(.animation) { ctx in
                            let t = ctx.date.timeIntervalSinceReferenceDate
                            let x = (t * 0.8).truncatingRemainder(dividingBy: 1)
                            Capsule().fill(HG.amber.opacity(0.7)).frame(width: g.size.width * 0.25)
                                .offset(x: g.size.width * (x * 1.25 - 0.25))
                        }
                        .clipShape(Capsule())
                    }
                }
            }
            .frame(height: 6)
            Text(value ?? (active ? "measuring" : "–")).font(HG.mono(12, .semibold)).foregroundStyle(value == nil ? HG.faint : HG.text)
                .frame(width: 130, alignment: .trailing)
        }
        .animation(.easeOut(duration: 0.5), value: fill)
    }
}

struct RecommendationPanel: View {
    @Bindable var m: SetupModel
    var body: some View {
        let r = m.rec
        HStack(alignment: .center, spacing: 28) {
            VStack(alignment: .leading, spacing: 0) {
                Text("\(m.count)").font(.system(size: 76, weight: .bold, design: .monospaced)).foregroundStyle(HG.amber)
                    .shadow(color: HG.amber.opacity(0.4), radius: 16)
                    .contentTransition(.numericText())
                Stencil(m.count == 1 ? "Bay" : "Bays", color: HG.amber, size: 11)
            }
            .frame(width: 120)
            VStack(alignment: .leading, spacing: 9) {
                Text(m.count == r.count ? "Recommended for this Mac" : (m.count > r.count ? "More than recommended" : "Less than recommended"))
                    .font(HG.ui(15, .semibold)).foregroundStyle(m.count > r.count ? HG.red : HG.text)
                LimitLine(name: "CPU", value: r.byCPU, rule: "1 bay per 2 performance cores", isLimit: r.limiter == "CPU")
                LimitLine(name: "Memory", value: r.byRAM, rule: m.useDocker ? "5 GB per bay, 6 GB for macOS" : "3.5 GB per bay, 6 GB for macOS", isLimit: r.limiter == "Memory")
                LimitLine(name: "Disk", value: r.byDisk, rule: m.useDocker ? "25 GB per bay, 80 GB for Docker" : "25 GB per bay, 30 GB reserve", isLimit: r.limiter == "Disk")
                if r.diskShort {
                    Text("This Mac has only \(Fmt.gb(m.hw.diskFreeGB)) free. Make space before you add bays, or jobs can fail when the disk is full.")
                        .font(HG.ui(11.5)).foregroundStyle(HG.red).fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 14) {
                    Stepper2(value: $m.count, range: 1...16)
                    Toggle("Jobs use Docker", isOn: $m.useDocker).toggleStyle(.switch).controlSize(.small).tint(HG.amber)
                        .font(HG.ui(12.5)).foregroundStyle(HG.text)
                }
                .padding(.top, 4)
            }
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(HG.panelHi))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(HG.amber.opacity(0.3)))
        .animation(.snappy, value: m.count)
    }
}

struct LimitLine: View {
    let name: String
    let value: Int
    let rule: String
    let isLimit: Bool
    var body: some View {
        HStack(spacing: 10) {
            Text(name).font(HG.mono(11, .semibold)).foregroundStyle(isLimit ? HG.amber : HG.dim).frame(width: 60, alignment: .leading)
            Text("\(value)").font(HG.mono(11, .bold)).foregroundStyle(isLimit ? HG.amber : HG.text).frame(width: 22, alignment: .trailing)
            Text(rule).font(HG.ui(11.5)).foregroundStyle(HG.faint)
            if isLimit { Chip(text: "LIMIT", color: HG.amber) }
        }
    }
}

// MARK: - Step 3

struct NameStep: View {
    @Bindable var m: SetupModel
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            StepTitle(kicker: "Step 3", title: "Name this Mac",
                      text: "Every bay gets this name and a number. The names stay the same, so Docker volumes and caches stay warm between jobs.")
            HGField(title: "Mac name", text: $m.machineName, placeholder: "mac-mini-office")
            VStack(alignment: .leading, spacing: 8) {
                Stencil("Bays on GitHub")
                FlowRow { ForEach(m.bayNames, id: \.self) { Chip(text: $0, color: HG.amber) } }
            }
            if !m.collisions.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(HG.amber)
                    Text("\(m.collisions.joined(separator: ", ")) already exist on GitHub. Hangar replaces them.").font(HG.ui(12.5)).foregroundStyle(HG.text)
                }
            }
            HGField(title: "Extra labels (optional)", text: $m.extraLabels, placeholder: "fast, office")
            VStack(alignment: .leading, spacing: 8) {
                Stencil("All labels")
                FlowRow {
                    ForEach(["self-hosted", "macOS", "ARM64"] + (m.useDocker ? ["docker"] : []) + m.labelList.filter { $0 != "docker" }, id: \.self) { Chip(text: $0) }
                }
            }
            if m.groups.count > 1 {
                VStack(alignment: .leading, spacing: 8) {
                    Stencil("Runner group")
                    Picker("", selection: $m.groupID) {
                        ForEach(m.groups) { g in Text(g.name).tag(g.id) }
                    }
                    .labelsHidden()
                    .frame(width: 260)
                }
            }
        }
    }
}

// MARK: - Step 4

struct DockerStep: View {
    @Bindable var m: SetupModel
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            StepTitle(kicker: "Step 4", title: "Docker",
                      text: "All bays share one Docker engine. Bays with Docker get the docker label.")
            HStack(spacing: 12) {
                ModeCard(title: "Colima", text: "Free and open source. Hangar installs it and keeps it running.", icon: "shippingbox", badge: "Recommended",
                         selected: m.useDocker && m.dockerMode == .colima, enabled: true) { m.useDocker = true; m.dockerMode = .colima }
                ModeCard(title: "Existing Docker", text: m.existingDocker ? "Use the Docker that already runs on this Mac." : "No running Docker found on this Mac.", icon: "cube.transparent", badge: nil,
                         selected: m.useDocker && m.dockerMode == .existing, enabled: m.existingDocker) { m.useDocker = true; m.dockerMode = .existing }
                ModeCard(title: "No Docker", text: "Jobs run directly on macOS only.", icon: "nosign", badge: nil,
                         selected: !m.useDocker, enabled: true) { m.useDocker = false }
            }
            if m.useDocker && m.dockerMode == .colima {
                Panel(padding: 20) {
                    VStack(alignment: .leading, spacing: 18) {
                        Stencil("Docker VM", color: HG.text)
                        SliderRow(title: "CPU", value: $m.dockerCPU, range: 2...max(2, m.hw.totalCores), unit: "cores")
                        SliderRow(title: "Memory", value: $m.dockerMem, range: 2...max(4, Int(m.hw.memGB) - 4), unit: "GB")
                        SliderRow(title: "Disk", value: $m.dockerDisk, range: 40...max(60, min(500, Int(m.hw.diskFreeGB) - 20)), unit: "GB", step: 10)
                        Text("Memory and disk are used only when containers need them. You can change these values later.").font(HG.ui(11.5)).foregroundStyle(HG.faint)
                    }
                }
            }
        }
    }
}

struct ModeCard: View {
    let title: String
    let text: String
    let icon: String
    let badge: String?
    let selected: Bool
    let enabled: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: icon).font(.system(size: 18)).foregroundStyle(selected ? HG.amber : HG.dim)
                    Spacer()
                    if let badge { Chip(text: badge, color: HG.amber) }
                }
                Text(title).font(HG.ui(14, .semibold)).foregroundStyle(HG.text)
                Text(text).font(HG.ui(11.5)).foregroundStyle(HG.dim).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(16)
            .frame(maxWidth: .infinity, minHeight: 140, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(selected ? HG.panelHi : HG.panel))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(selected ? HG.amber.opacity(0.6) : HG.stroke, lineWidth: selected ? 1.5 : 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
    }
}

struct SliderRow: View {
    let title: String
    @Binding var value: Int
    let range: ClosedRange<Int>
    let unit: String
    var step = 1
    var body: some View {
        HStack(spacing: 16) {
            Text(title).font(HG.ui(12.5)).foregroundStyle(HG.dim).frame(width: 70, alignment: .leading)
            Slider(value: Binding(get: { Double(value) }, set: { value = Int(($0 / Double(step)).rounded()) * step }), in: Double(range.lowerBound)...Double(max(range.lowerBound + 1, range.upperBound)))
                .tint(HG.amber)
            Text("\(value) \(unit)").font(HG.mono(12.5, .semibold)).foregroundStyle(HG.text).frame(width: 90, alignment: .trailing)
        }
    }
}

// MARK: - Step 5

struct LaunchStep: View {
    let m: SetupModel
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if m.installDone {
                StepTitle(kicker: "Done", title: "All bays are up",
                          text: "\(m.count == 1 ? "1 runner is" : "\(m.count) runners are") registered in \(m.org) and wait for jobs. They keep running when you close Hangar, and they start again after a restart.")
            } else {
                StepTitle(kicker: "Step 5", title: "Ready for take-off",
                          text: "Hangar registers \(m.count == 1 ? "1 runner" : "\(m.count) runners") in \(m.org). They take jobs as soon as they start.")
            }
            if m.tasks.isEmpty {
                Panel(padding: 20) {
                    VStack(spacing: 10) {
                        KV(key: "Organization", value: m.org)
                        KV(key: "Runner group", value: m.groupName)
                        KV(key: "Bays", value: m.bayNames.count > 3 ? "\(m.bayNames.first!) … \(m.bayNames.last!)" : m.bayNames.joined(separator: ", "))
                        KV(key: "Docker", value: !m.useDocker ? "Off" : (m.dockerMode == .colima ? "Colima · \(m.dockerCPU) CPU · \(m.dockerMem) GB · \(m.dockerDisk) GB" : "Existing Docker"))
                        KV(key: "Labels", value: (["self-hosted", "macOS", "ARM64"] + (m.useDocker ? ["docker"] : []) + m.labelList).joined(separator: ", "))
                        KV(key: "Files", value: "~/.hangar")
                    }
                }
                PowerChoice(m: m)
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle").foregroundStyle(HG.blue)
                    Text("Jobs run as your user on this Mac. Use Hangar only for private repositories that you trust. Turn on automatic login if this Mac must take jobs after a restart without a person.")
                        .font(HG.ui(12)).foregroundStyle(HG.dim).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                Panel(padding: 6) {
                    VStack(spacing: 0) {
                        ForEach(m.tasks) { t in
                            TaskRow(task: t)
                            if t.id != m.tasks.last?.id { Rectangle().fill(HG.stroke).frame(height: 1).padding(.leading, 50) }
                        }
                    }
                }
                if let e = m.installError {
                    Text(e).font(HG.ui(12.5)).foregroundStyle(HG.red).textSelection(.enabled)
                }
            }
        }
    }
}

struct PowerChoice: View {
    @Bindable var m: SetupModel
    var body: some View {
        Panel(padding: 20) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Image(systemName: "bolt.fill").foregroundStyle(HG.amber)
                    Stencil("Power", color: HG.text)
                }
                PowerToggle(title: "Never sleep on the power adapter", text: "The bays stay online when nobody uses this Mac.", isOn: $m.keepAwake)
                if m.power?.hasLid ?? true {
                    PowerToggle(title: "Stay awake with the lid closed", text: "Keep the Mac on power and give it space for air. On battery it does not sleep until the battery is empty.", isOn: $m.lidAwake)
                }
                PowerToggle(title: "Keep the display on", text: "Only on the power adapter. With the lid closed the display is always off.", isOn: $m.displayOn)
                Text("macOS asks for your password one time. You can change this later in Settings.").font(HG.ui(11)).foregroundStyle(HG.faint)
                if let b = m.battery { ChargeLimitNote(battery: b) }
            }
        }
        .task { m.power = await PowerManager.status(); m.battery = await BatteryReader.read() }
    }
}

/// Reminder to set the macOS Charge Limit (System Settings › Battery › Charging ⓘ). Hangar cannot set it itself.
struct ChargeLimitNote: View {
    let battery: BatteryStatus
    var body: some View {
        if battery.limitOK {
            HStack(spacing: 8) {
                Image(systemName: "battery.75percent").foregroundStyle(HG.green)
                Text("Charge limit is on: the battery stops at \(battery.limit ?? 0)%.").font(HG.ui(11.5)).foregroundStyle(HG.dim)
            }
        } else {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "battery.100percent.bolt").foregroundStyle(HG.amber)
                VStack(alignment: .leading, spacing: 6) {
                    Text(battery.limitKnown ? "No charge limit found. A Mac on the power adapter all day keeps its battery at 100%, and that wears the battery out."
                                            : "Hangar cannot see if a charge limit is on.")
                        .font(HG.ui(11.5)).foregroundStyle(HG.text).fixedSize(horizontal: false, vertical: true)
                    Text("Set it to 80% in System Settings › Battery › ⓘ next to Charging.").font(HG.ui(11.5)).foregroundStyle(HG.dim)
                    Button { NSWorkspace.shared.open(BatteryReader.settingsURL) } label: { Label("Open Battery settings", systemImage: "arrow.up.right") }
                        .buttonStyle(GhostButtonStyle(tint: HG.amber))
                }
            }
        }
    }
}

struct PowerToggle: View {
    let title: String
    let text: String
    @Binding var isOn: Bool
    var body: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(HG.ui(13, .medium)).foregroundStyle(HG.text)
                Text(text).font(HG.ui(11.5)).foregroundStyle(HG.dim).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Toggle("", isOn: $isOn).labelsHidden().toggleStyle(.switch).tint(HG.amber)
        }
    }
}

struct TaskRow: View {
    let task: InstallTask
    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            ZStack {
                switch task.status {
                case .waiting: Circle().strokeBorder(HG.strokeHi, lineWidth: 1.5)
                case .running: ProgressView().controlSize(.small)
                case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(HG.green)
                case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(HG.red)
                case .skipped: Image(systemName: "minus.circle.fill").foregroundStyle(HG.amber)
                }
            }
            .font(.system(size: 18))
            .frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 4) {
                Text(task.title).font(HG.ui(13, task.status == .running ? .semibold : .regular)).foregroundStyle(task.status == .waiting ? HG.faint : HG.text)
                if !task.detail.isEmpty {
                    Text(task.detail).font(HG.mono(10.5)).foregroundStyle(task.status == .failed ? HG.red : (task.status == .skipped ? HG.amber : HG.dim)).lineLimit(2)
                }
                if let p = task.progress, task.status == .running {
                    GeometryReader { g in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.white.opacity(0.07))
                            Capsule().fill(HG.amber).frame(width: max(4, g.size.width * p)).shadow(color: HG.amber.opacity(0.5), radius: 3)
                        }
                    }
                    .frame(maxWidth: 320)
                    .frame(height: 4)
                    .animation(.easeOut(duration: 0.2), value: p)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}
