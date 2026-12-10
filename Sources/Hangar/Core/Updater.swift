import Foundation
import AppKit
import Observation

/// Updates Hangar from the GitHub Releases of its public repository.
/// The bays keep running during an update: launchd runs them, not the app.
@MainActor @Observable
final class Updater {
    static let repo = "martijnvanonz/hangar"
    static let assetName = "Hangar.zip"

    var latest: String?
    var releaseURL: String?
    var checking = false
    var installing = false
    var progress: Double?
    var error: String?
    var lastCheck: Date?
    @ObservationIgnored private var asset: GitHubAPI.Release.Asset?
    @ObservationIgnored private var looping = false

    var current: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0" }
    var available: Bool { latest.map { Self.isNewer($0, than: current) } ?? false }

    static func parts(_ v: String) -> [Int] {
        let p = v.trimmingCharacters(in: CharacterSet(charactersIn: "vV")).split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        return p + Array(repeating: 0, count: max(0, 3 - p.count))
    }

    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = parts(a), y = parts(b)
        return x != y && !x.lexicographicallyPrecedes(y)
    }

    /// The newest version that a Mac with version `installed` can get. `reported` is what that Mac found itself:
    /// it looks only every 6 hours, so this monitor also uses the release that it knows.
    func newer(than installed: String, reported: String?) -> String? {
        [latest, reported].compactMap { $0 }.filter { Self.isNewer($0, than: installed) }
            .max { Self.isNewer($1, than: $0) }
    }

    /// `interval` gives the seconds until the next check.
    func startLoop(interval: @escaping @MainActor () -> Double) {
        guard !looping else { return }
        looping = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(5))
            while true {
                await check()
                try? await Task.sleep(for: .seconds(interval()))
            }
        }
    }

    func check() async {
        checking = true
        defer { checking = false; lastCheck = Date() }
        do {
            let r = try await GitHubAPI.latestRelease(Self.repo, token: nil)
            latest = r.tag_name
            releaseURL = "https://github.com/\(Self.repo)/releases/tag/\(r.tag_name)"
            asset = r.assets.first { $0.name == Self.assetName }
            error = asset == nil ? "The newest release has no \(Self.assetName)." : nil
        } catch {
            self.error = "Hangar could not find a release on GitHub."
        }
    }

    /// macOS refuses to quit while a sheet (such as Settings) is open, and the swap script then waits forever.
    /// Close the sheets, ask to quit, and end the process after 3 seconds if the quit did not happen.
    /// That is safe: the bays and Docker are separate launchd processes.
    static func quitForUpdate() {
        for w in NSApp.windows {
            for sheet in w.sheets { w.endSheet(sheet) }
            w.attachedSheet.map { w.endSheet($0) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { exit(0) }
        NSApp.terminate(nil)
    }

    func install() async {
        guard let asset, available else { return }
        installing = true
        error = nil
        progress = 0
        do {
            let fm = FileManager.default
            let dir = Paths.downloads + "/update"
            try? fm.removeItem(atPath: dir)
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let zip = dir + "/" + Self.assetName
            try await Downloader.fetch(URL(string: asset.browser_download_url)!, to: URL(fileURLWithPath: zip)) { p in
                Task { @MainActor in self.progress = p }
            }
            guard asset.digest != nil else { throw HangarError("The release has no checksum, so Hangar does not install it.") }
            try Downloader.verify(zip, digest: asset.digest)
            guard await Shell.run("/usr/bin/ditto", ["-x", "-k", zip, dir]).ok else { throw HangarError("Could not unpack the update.") }

            let newApp = dir + "/Hangar.app"
            guard Bundle(path: newApp)?.bundleIdentifier == Bundle.main.bundleIdentifier else { throw HangarError("The download is not a Hangar app.") }
            guard await Shell.run("/usr/bin/codesign", ["--verify", "--strict", newApp]).ok else { throw HangarError("The signature of the update is not valid.") }

            let target = Bundle.main.bundlePath
            let parent = (target as NSString).deletingLastPathComponent
            guard fm.isWritableFile(atPath: parent) else {
                throw HangarError("Hangar cannot write to \(parent). Move Hangar to a folder that your user can change, for example Applications.")
            }

            // Swap the bundles after this process quits, put the old one back if the move fails, then open the new version.
            func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
            let t = q(target), n = q(newApp), old = q(target + ".old")
            let script = "while kill -0 \(getpid()) 2>/dev/null; do sleep 0.3; done; rm -rf \(old); mv \(t) \(old) && { mv \(n) \(t) || mv \(old) \(t); }; rm -rf \(old); open \(t)"
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", script]
            try p.run()
            Self.quitForUpdate()
        } catch {
            self.error = error.localizedDescription
            installing = false
            progress = nil
        }
    }
}
