import Foundation

/// Counts and times what the phone does each second, so a stall can be traced to the camera, body tracking,
/// drawing, the screen, or the stream. Only numbers; they go to NightCam Viewer over the cable while it's
/// connected, and nowhere else.
final class PerfMeter {
    static let shared = PerfMeter()

    private struct Timing {
        var total = 0.0
        var count = 0
        var longest = 0.0
    }

    private let lock = NSLock()
    private var counts = [String: Int]()
    private var timings = [String: Timing]()
    private var info = [String: Any]()
    private var timer: DispatchSourceTimer?
    private let timerQueue = DispatchQueue(label: "com.nightcam.perf", qos: .utility)

    func count(_ key: String, _ amount: Int = 1) {
        lock.lock()
        counts[key, default: 0] += amount
        lock.unlock()
    }

    /// Records `milliseconds` under `key`: the average and the longest are reported.
    func time(_ key: String, milliseconds: Double) {
        lock.lock()
        var timing = timings[key] ?? Timing()
        timing.total += milliseconds
        timing.count += 1
        timing.longest = max(timing.longest, milliseconds)
        timings[key] = timing
        lock.unlock()
    }

    /// Records the time from `start` (a `systemUptime`) until now.
    func time(_ key: String, since start: Double) {
        time(key, milliseconds: (ProcessInfo.processInfo.systemUptime - start) * 1000)
    }

    /// What the camera is set to, reported with the next second's numbers.
    func setInfo(_ values: [String: Any]) {
        lock.lock()
        for (key, value) in values { info[key] = value }
        lock.unlock()
    }

    /// Calls `report` once a second with the last second's numbers.
    func start(_ report: @escaping ([String: Any]) -> Void) {
        guard timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            report(self.snapshot())
        }
        self.timer = timer
        timer.resume()
    }

    private func snapshot() -> [String: Any] {
        lock.lock()
        let counted = counts
        let timed = timings
        let described = info
        counts = [:]
        timings = [:]
        lock.unlock()
        var ms = [String: Any]()
        for (key, timing) in timed where timing.count > 0 {
            ms[key] = ["avg": Self.rounded(timing.total / Double(timing.count)), "max": Self.rounded(timing.longest),
                       "n": timing.count]
        }
        return [
            "uptime": Self.rounded(ProcessInfo.processInfo.systemUptime),
            "thermal": Self.thermalName,
            "memoryMB": Self.memoryMB(),
            "count": counted,
            "ms": ms,
            "info": described
        ]
    }

    private static func rounded(_ value: Double) -> Double { (value * 10).rounded() / 10 }

    private static var thermalName: String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    private static func memoryMB() -> Int {
        var vmInfo = task_vm_info_data_t()
        var size = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &vmInfo) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &size)
            }
        }
        return result == KERN_SUCCESS ? Int(vmInfo.phys_footprint / 1_048_576) : -1
    }
}
