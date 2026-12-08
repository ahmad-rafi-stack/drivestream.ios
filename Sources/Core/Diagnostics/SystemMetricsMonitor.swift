import Combine
import Darwin
import Foundation
import os

final class SystemMetricsMonitor: ObservableObject {
    static let shared = SystemMetricsMonitor()

    @Published private(set) var physFootprintBytes: UInt64 = 0
    @Published private(set) var peakFootprintBytes: UInt64 = 0
    @Published private(set) var availableMemoryBytes: UInt64 = 0
    @Published private(set) var physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    @Published private(set) var thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    @Published private(set) var lastUpdatedAt: Date = Date()

    private var timer: Timer?
    private var thermalObserver: NSObjectProtocol?

    private init() {
        refreshNow()
    }

    func start() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.start() }
            return
        }

        if thermalObserver == nil {
            thermalObserver = NotificationCenter.default.addObserver(
                forName: ProcessInfo.thermalStateDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self = self else { return }
                let newState = ProcessInfo.processInfo.thermalState
                self.thermalState = newState
                DiagnosticLogger.shared.log(
                    newState == .serious || newState == .critical ? .warning : .info,
                    category: "Thermal",
                    "Thermal state changed to \(Self.thermalStateLabel(for: newState))"
                )
            }
        }

        if timer == nil {
            let newTimer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                self?.refreshNow()
            }
            RunLoop.main.add(newTimer, forMode: .common)
            timer = newTimer
        }
        refreshNow()
    }

    func stop() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.stop() }
            return
        }
        timer?.invalidate()
        timer = nil
    }

    func refreshNow() {
        let footprint = Self.currentPhysFootprintBytes()
        let available = Self.currentAvailableMemoryBytes()
        let thermal = ProcessInfo.processInfo.thermalState

        let apply = {
            self.physFootprintBytes = footprint
            if footprint > self.peakFootprintBytes {
                self.peakFootprintBytes = footprint
            }
            self.availableMemoryBytes = available
            self.thermalState = thermal
            self.lastUpdatedAt = Date()
        }

        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    static func currentPhysFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(
            MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<natural_t>.stride
        )
        let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) { infoPtr in
            infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kerr == KERN_SUCCESS else { return 0 }
        return info.phys_footprint
    }

    static func currentAvailableMemoryBytes() -> UInt64 {
        let raw = os_proc_available_memory()
        return UInt64(clamping: raw)
    }

    static func formatMB(_ bytes: UInt64) -> String {
        let mb = Double(bytes) / (1024.0 * 1024.0)
        return String(format: "%.1f MB", mb)
    }

    static func thermalStateLabel(for state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal:
            return "Nominal"
        case .fair:
            return "Fair (Hangat)"
        case .serious:
            return "Serious (Panas)"
        case .critical:
            return "Critical (Kritis)"
        @unknown default:
            return "Unknown"
        }
    }
}
