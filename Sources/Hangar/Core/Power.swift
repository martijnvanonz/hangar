import Foundation

/// Sleep control through pmset. The values stay in macOS, so they work without Hangar and after a restart.
enum PowerManager {
    struct Status: Equatable {
        var hasLid = false
        var acSleepMinutes: Int?        // 0 = never sleeps on the power adapter
        var sleepDisabled = false       // pmset disablesleep: no sleep at all, also with the lid closed
        var onBattery = false
        var acDisplaySleepMinutes: Int?  // 0 = the display never sleeps on the power adapter
        var displayAwake: Bool { acDisplaySleepMinutes == 0 }

        var awakeOnAC: Bool { acSleepMinutes == 0 || sleepDisabled }
        var lidSafe: Bool { !hasLid || sleepDisabled }
        var fullyAwake: Bool { awakeOnAC && lidSafe }
    }

    static func status() async -> Status {
        async let custom = Shell.run("/usr/bin/pmset", ["-g", "custom"])
        async let global = Shell.run("/usr/bin/pmset", ["-g"])
        async let batt = Shell.run("/usr/bin/pmset", ["-g", "batt"])
        async let lid = Shell.run("/usr/sbin/ioreg", ["-r", "-k", "AppleClamshellState", "-d", "1"])
        var s = Status()
        var section = ""
        for line in await custom.out.split(separator: "\n") {
            if line.hasSuffix(":") && !line.hasPrefix(" ") { section = String(line); continue }
            let cols = line.split(separator: " ", omittingEmptySubsequences: true)
            if section.hasPrefix("AC Power"), cols.count >= 2, cols[0] == "sleep" { s.acSleepMinutes = Int(cols[1]) }
            if section.hasPrefix("AC Power"), cols.count >= 2, cols[0] == "displaysleep" { s.acDisplaySleepMinutes = Int(cols[1]) }
        }
        for line in await global.out.split(separator: "\n") {
            let cols = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            if cols.count >= 2, cols[0] == "SleepDisabled" { s.sleepDisabled = cols[1] == "1" }
        }
        s.onBattery = await batt.out.contains("'Battery Power'")
        s.hasLid = await lid.out.contains("AppleClamshellState")
        return s
    }

    /// One admin prompt. Throws when the user cancels.
    /// restoreSleep: the AC sleep minutes to set back when keepAwake is off.
    static func apply(keepAwake: Bool, lidAwake: Bool, displayOn: Bool, restoreSleep: Int, restoreDisplay: Int) async throws {
        let ac = keepAwake ? "/usr/bin/pmset -c sleep 0 disksleep 0 standby 0" : "/usr/bin/pmset -c sleep \(max(1, restoreSleep)) disksleep 10 standby 1"
        let lid = "/usr/bin/pmset -a disablesleep \(lidAwake ? 1 : 0)"
        let display = "/usr/bin/pmset -c displaysleep \(displayOn ? 0 : max(1, restoreDisplay))"
        let script = "do shell script \"\(ac) && \(lid) && \(display)\" with administrator privileges with prompt \"Hangar needs your password to change when this Mac sleeps.\""
        let r = await Shell.run("/usr/bin/osascript", ["-e", script])
        guard r.ok else {
            if r.out.contains("-128") { throw HangarError("You cancelled the password prompt. The sleep settings did not change.") }
            throw HangarError("Could not change the sleep settings: \(r.lastLines)")
        }
    }
}
