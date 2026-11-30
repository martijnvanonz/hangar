import Foundation

/// Battery state from IOKit (ioreg) and the charge limit from powerd's policy file.
struct BatteryStatus: Equatable {
    var percent: Int
    var charging: Bool
    var onAC: Bool
    var healthPercent: Int?
    var cycles: Int?
    /// The active charge limit in percent. nil = no limit found. limitKnown = false: the file could not be read.
    var limit: Int?
    var limitKnown: Bool

    var limitOK: Bool { limit.map { $0 <= 90 } ?? false }
}

enum BatteryReader {
    static let settingsURL = URL(string: "x-apple.systempreferences:com.apple.Battery-Settings.extension")!

    /// nil when the Mac has no battery.
    static func read() async -> BatteryStatus? {
        let r = await Shell.run("/usr/sbin/ioreg", ["-rn", "AppleSmartBattery", "-a"])
        guard r.ok, let data = r.out.data(using: .utf8),
              let arr = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [[String: Any]],
              let b = arr.first else { return nil }
        let bd = b["BatteryData"] as? [String: Any] ?? [:]
        let percent = (b["CurrentCapacity"] as? Int) ?? (bd["CurrentCapacity"] as? Int) ?? 0
        var health: Int?
        if let raw = (b["AppleRawMaxCapacity"] as? Int) ?? (bd["AppleRawMaxCapacity"] as? Int),
           let design = (b["DesignCapacity"] as? Int) ?? (bd["DesignCapacity"] as? Int), design > 0 {
            health = min(100, Int((Double(raw) / Double(design) * 100).rounded()))
        }
        let (limit, known) = chargeLimit()
        return BatteryStatus(percent: percent,
                             charging: (b["IsCharging"] as? Bool) ?? false,
                             onAC: (b["ExternalConnected"] as? Bool) ?? false,
                             healthPercent: health,
                             cycles: b["CycleCount"] as? Int,
                             limit: limit,
                             limitKnown: known)
    }

    /// /Library/Preferences/com.apple.powerd.charging.plist holds the active charge policies (macOS Charge Limit,
    /// and tools such as AlDente) as a keyed archive. Not an official API: read it carefully.
    static func chargeLimit() -> (Int?, Bool) {
        let path = "/Library/Preferences/com.apple.powerd.charging.plist"
        guard let d = FileManager.default.contents(atPath: path),
              let top = (try? PropertyListSerialization.propertyList(from: d, format: nil)) as? [String: Any] else { return (nil, false) }
        guard let blob = top["policies"] as? Data else { return (nil, true) }
        guard let archive = (try? PropertyListSerialization.propertyList(from: blob, format: nil)) as? [String: Any],
              let objects = archive["$objects"] as? [Any] else { return (nil, false) }
        let limits = objects.compactMap { $0 as? [String: Any] }
            .filter { ($0["terminated"] as? Bool) != true }
            .compactMap { $0["soclimit"] as? Int }
            .filter { $0 > 0 && $0 < 100 }
        return (limits.min(), true)
    }
}
