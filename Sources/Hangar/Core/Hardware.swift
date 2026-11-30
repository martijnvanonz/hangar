import Foundation
import CryptoKit

struct HardwareInfo {
    var chip: String
    var model: String
    var pCores: Int
    var eCores: Int
    var totalCores: Int
    var memGB: Double
    var diskFreeGB: Double
    var diskTotalGB: Double
    var osVersion: String
}

struct Recommendation {
    let count: Int
    let byCPU: Int
    let byRAM: Int
    let byDisk: Int
    var limiter: String {
        let low = min(byCPU, byRAM, byDisk)
        if byDisk == low && byDisk < min(byCPU, byRAM) { return "Disk" }
        if byRAM == low && byRAM < byCPU { return "Memory" }
        return "CPU"
    }
    /// The disk does not have space for even one bay.
    var diskShort: Bool { byDisk < 1 }
}

enum HardwareProbe {
    static func sysInt(_ name: String) -> Int {
        var v: Int64 = 0
        var size = MemoryLayout<Int64>.size
        guard sysctlbyname(name, &v, &size, nil, 0) == 0 else { return 0 }
        return Int(v)
    }

    static func sysString(_ name: String) -> String {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var buf = [CChar](repeating: 0, count: size)
        sysctlbyname(name, &buf, &size, nil, 0)
        return String(cString: buf)
    }

    static func info() -> HardwareInfo {
        let total = max(1, sysInt("hw.physicalcpu"))
        var p = sysInt("hw.perflevel0.physicalcpu")
        var e = sysInt("hw.perflevel1.physicalcpu")
        if p == 0 { p = total; e = 0 }
        let vals = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
        let free = Double(vals?.volumeAvailableCapacityForImportantUsage ?? 0) / 1e9
        let tot = Double(vals?.volumeTotalCapacity ?? 0) / 1e9
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return HardwareInfo(
            chip: sysString("machdep.cpu.brand_string").isEmpty ? "Apple Silicon" : sysString("machdep.cpu.brand_string"),
            model: sysString("hw.model"),
            pCores: p, eCores: e, totalCores: total,
            memGB: Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824,
            diskFreeGB: free, diskTotalGB: tot,
            osVersion: "macOS \(v.majorVersion).\(v.minorVersion)"
        )
    }

    /// The default Mac name: the computer name, made safe for a runner name.
    static func defaultName() -> String {
        sanitize(Host.current().localizedName ?? "mac")
    }

    static func sanitize(_ s: String) -> String {
        let lowered = s.lowercased().replacingOccurrences(of: "’", with: "").replacingOccurrences(of: "'", with: "")
        var out = ""
        for ch in lowered {
            if ch.isLetter && ch.isASCII || ch.isNumber && ch.isASCII { out.append(ch) }
            else if !out.hasSuffix("-") { out.append("-") }
        }
        return String(out.trimmingCharacters(in: CharacterSet(charactersIn: "-")).prefix(40))
    }

    /// Bays from the hardware. Rules of thumb, tuned from your own CI timings:
    /// one bay per 2 performance cores, 6 GB kept for macOS, 5 GB per bay with Docker (3.5 without),
    /// and 25 GB of disk per bay after a reserve for Docker.
    static func recommend(_ hw: HardwareInfo, docker: Bool) -> Recommendation {
        let byCPU = max(1, hw.pCores / 2)
        let perBay = docker ? 5.0 : 3.5
        let byRAM = max(1, Int(((hw.memGB - 6) / perBay).rounded(.down)))
        let byDisk = max(0, Int(((hw.diskFreeGB - (docker ? 80 : 30)) / 25).rounded(.down)))
        let count = max(1, min(byCPU, byRAM, byDisk, 12))
        return Recommendation(count: count, byCPU: byCPU, byRAM: byRAM, byDisk: byDisk)
    }

    static func dockerDefaults(_ hw: HardwareInfo, bays: Int) -> (cpu: Int, mem: Int, disk: Int) {
        let cpu = max(2, hw.totalCores - 2)
        let mem = max(4, min(Int(hw.memGB) - 8, bays * 4))
        let disk = max(60, min(200, Int(hw.diskFreeGB * 0.35)))
        return (cpu, mem, disk)
    }

    // MARK: - Benchmarks (run off the main thread)

    /// SHA-256 throughput in MB/s over the given number of threads.
    static func cpuBench(threads: Int, seconds: Double) -> Double {
        let buf = Data(repeating: 0x5A, count: 1 << 20)
        let counts = UnsafeMutableBufferPointer<Int>.allocate(capacity: threads)
        counts.initialize(repeating: 0)
        defer { counts.deallocate() }
        let deadline = Date().addingTimeInterval(seconds)
        DispatchQueue.concurrentPerform(iterations: threads) { i in
            var n = 0
            while Date() < deadline {
                _ = SHA256.hash(data: buf)
                n += 1
            }
            counts[i] = n
        }
        return Double(counts.reduce(0, +)) / seconds
    }

    /// Sequential write and read of 1 GB without the file cache, in MB/s.
    static func diskBench() -> (write: Double, read: Double) {
        Paths.ensure()
        let path = Paths.downloads + "/.hangar-bench"
        let chunkSize = 8 << 20
        let total = 1 << 30
        var chunk = [UInt8](repeating: 0, count: chunkSize)
        for i in stride(from: 0, to: chunkSize, by: 4096) { chunk[i] = UInt8(truncatingIfNeeded: i &* 31) }
        defer { unlink(path) }

        let wfd = open(path, O_CREAT | O_WRONLY | O_TRUNC, 0o644)
        guard wfd >= 0 else { return (0, 0) }
        _ = fcntl(wfd, F_NOCACHE, 1)
        let t0 = Date()
        var written = 0
        while written < total {
            let w = chunk.withUnsafeBytes { Darwin.write(wfd, $0.baseAddress, chunkSize) }
            if w <= 0 { break }
            written += w
        }
        fsync(wfd)
        close(wfd)
        let wt = max(0.001, Date().timeIntervalSince(t0))

        let rfd = open(path, O_RDONLY)
        guard rfd >= 0 else { return (Double(written) / wt / 1e6, 0) }
        _ = fcntl(rfd, F_NOCACHE, 1)
        let t1 = Date()
        var readBytes = 0
        while true {
            let r = chunk.withUnsafeMutableBytes { Darwin.read(rfd, $0.baseAddress, chunkSize) }
            if r <= 0 { break }
            readBytes += r
        }
        close(rfd)
        let rt = max(0.001, Date().timeIntervalSince(t1))
        return (Double(written) / wt / 1e6, Double(readBytes) / rt / 1e6)
    }

    /// Download speed from GitHub in Mbit/s (6 seconds of the runner package).
    static func netBench(url: String) async -> Double {
        let r = await Shell.run("/usr/bin/curl", ["-sL", "-o", "/dev/null", "--max-time", "6", "-w", "%{speed_download}", url])
        return (Double(r.out.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0) * 8 / 1e6
    }
}
