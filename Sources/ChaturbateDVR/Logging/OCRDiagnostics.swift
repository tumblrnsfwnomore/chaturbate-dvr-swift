import Foundation
import Darwin

enum OCRDiagnostics {
    struct CPUSnapshot {
        let uptime: TimeInterval
        let cpuSeconds: TimeInterval?
    }

    static func start<Value: Sendable>(
        key: UUID,
        requestID: UUID,
        channel: String,
        source: String,
        onFinish: @escaping @Sendable (String, String) -> Void = { message, channel in
            OCRDiagnostics.logFinished(message, channel)
        },
        operation: @escaping @Sendable () -> (succeeded: Bool, value: Value)
    ) -> Task<Value, Never>? {
        let submitted = ProcessInfo.processInfo.systemUptime
        return VisionWorkLimiter.ocrShared.start(key: key) {
            let started = ProcessInfo.processInfo.systemUptime
            let result = operation()
            let finished = ProcessInfo.processInfo.systemUptime
            let message = "vision-finished request=\(requestID.uuidString) source=\(source) "
                + "dispatch_ms=\(milliseconds(started - submitted)) execution_ms=\(milliseconds(finished - started)) "
                + "succeeded=\(result.succeeded)"
            onFinish(message, channel)
            return result.value
        }
    }

    static func enqueue<Value: Sendable>(
        key: UUID,
        requestID: UUID,
        channel: String,
        source: String,
        onFinish: @escaping @Sendable (String, String) -> Void = { message, channel in
            OCRDiagnostics.logFinished(message, channel)
        },
        operation: @escaping @Sendable () -> (succeeded: Bool, value: Value)
    ) async -> Task<Value, Never>? {
        let submitted = ProcessInfo.processInfo.systemUptime
        return await VisionWorkLimiter.ocrShared.enqueue(key: key) {
            let started = ProcessInfo.processInfo.systemUptime
            let result = operation()
            let finished = ProcessInfo.processInfo.systemUptime
            let message = "vision-finished request=\(requestID.uuidString) source=\(source) "
                + "dispatch_ms=\(milliseconds(started - submitted)) execution_ms=\(milliseconds(finished - started)) "
                + "succeeded=\(result.succeeded)"
            onFinish(message, channel)
            return result.value
        }
    }

    private static func logFinished(_ message: String, _ channel: String) {
        Task.detached { await FileLogger.shared.logOCRDiagnostic(message, channel: channel) }
    }

    static func milliseconds(_ seconds: TimeInterval) -> Int {
        Int(max(0, seconds) * 1_000)
    }

    static func cpuSnapshot() -> CPUSnapshot {
        var usage = rusage()
        let cpu: TimeInterval?
        if getrusage(RUSAGE_SELF, &usage) == 0 {
            let user = Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1_000_000
            let system = Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1_000_000
            cpu = user + system
        } else {
            cpu = nil
        }
        return CPUSnapshot(uptime: ProcessInfo.processInfo.systemUptime, cpuSeconds: cpu)
    }

    static func processLoad(since start: CPUSnapshot, end: CPUSnapshot) -> String {
        let cpu: String
        if let before = start.cpuSeconds, let after = end.cpuSeconds, end.uptime > start.uptime {
            cpu = String(format: "%.1f", 100 * max(0, after - before) / (end.uptime - start.uptime))
        } else {
            cpu = "unavailable"
        }
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        let memory = status == KERN_SUCCESS ? String(info.resident_size) : "unavailable"
        return "process_cpu_pct=\(cpu) resident_bytes=\(memory)"
    }
}
