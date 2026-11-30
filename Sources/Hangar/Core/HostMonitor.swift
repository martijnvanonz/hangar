import Foundation
import Observation
import Darwin

@MainActor @Observable
final class HostMonitor {
    var cpu: Double = 0
    var cpuHistory: [Double] = Array(repeating: 0, count: 48)
    var memUsedGB: Double = 0
    var memTotalGB: Double = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
    var pressure: Int = 1
    var diskFreeGB: Double = 0
    var diskTotalGB: Double = 0

    @ObservationIgnored private var prevTicks: [UInt32]?
    @ObservationIgnored private var running = false

    func start() {
        guard !running else { return }
        running = true
        Task { @MainActor in
            while true {
                sample()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func sample() {
        var size = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        var info = host_cpu_load_info()
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &size) }
        }
        if kr == KERN_SUCCESS {
            let t = [info.cpu_ticks.0, info.cpu_ticks.1, info.cpu_ticks.2, info.cpu_ticks.3]
            if let p = prevTicks {
                let d = zip(t, p).map { Double($0 &- $1) }
                let total = d.reduce(0, +)
                if total > 0 { cpu = (d[0] + d[1] + d[3]) / total }
            }
            prevTicks = t
            cpuHistory.append(cpu)
            if cpuHistory.count > 48 { cpuHistory.removeFirst(cpuHistory.count - 48) }
        }

        var vm = vm_statistics64()
        var c = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr2 = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(c)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &c) }
        }
        if kr2 == KERN_SUCCESS {
            let page = Double(vm_kernel_page_size)
            let used = (Double(vm.internal_page_count) - Double(vm.purgeable_count) + Double(vm.wire_count) + Double(vm.compressor_page_count)) * page
            memUsedGB = used / 1_073_741_824
        }
        pressure = HardwareProbe.sysInt("kern.memorystatus_vm_pressure_level")

        if let v = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]) {
            diskFreeGB = Double(v.volumeAvailableCapacityForImportantUsage ?? 0) / 1e9
            diskTotalGB = Double(v.volumeTotalCapacity ?? 0) / 1e9
        }
    }
}
