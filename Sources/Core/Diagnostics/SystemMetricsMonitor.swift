import Combine
import Darwin
import Foundation
import os

struct SystemMetricsSnapshot: Equatable {
    var physFootprintBytes: UInt64 = 0
    var peakFootprintBytes: UInt64 = 0
    var availableMemoryBytes: UInt64 = 0
    var physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
    var thermalState: ProcessInfo.ThermalState = ProcessInfo.processInfo.thermalState
    var lastUpdatedAt: Date = Date()
}

final class SystemMetricsMonitor: ObservableObject {
    static let shared = SystemMetricsMonitor()

    /// Single @Published snapshot so updates emit at most 1 objectWillChange per tick (down from 5/sec),
    /// and 0/sec when no diagnostics HUD screen is currently visible.
    @Published private(set) var snapshot = SystemMetricsSnapshot()

    var physFootprintBytes: UInt64 { snapshot.physFootprintBytes }
    var peakFootprintBytes: UInt64 { snapshot.peakFootprintBytes }
    var availableMemoryBytes: UInt64 { snapshot.availableMemoryBytes }
    var physicalMemoryBytes: UInt64 { snapshot.physicalMemoryBytes }
    var thermalState: ProcessInfo.ThermalState { snapshot.thermalState }
    var lastUpdatedAt: Date { snapshot.lastUpdatedAt }

    private var timer: Timer?
    private var thermalObserver: NSObjectProtocol?
    private var activeObserverCount: Int = 0
    private var isInBackground: Bool = false

    private init() {
        registerThermalObserverIfNeeded()
        refreshNow()
    }

    func beginObserving() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.beginObserving() }
            return
        }
        activeObserverCount += 1
        refreshNow()
        if !isInBackground {
            startTimerIfNeeded()
        }
    }

    func endObserving() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.endObserving() }
            return
        }
        activeObserverCount = max(0, activeObserverCount - 1)
        if activeObserverCount == 0 {
            stopTimer()
        }
    }

    func handleDidBecomeActive() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.handleDidBecomeActive() }
            return
        }
        isInBackground = false
        if activeObserverCount > 0 {
            refreshNow()
            startTimerIfNeeded()
        }
    }

    func handleDidEnterBackground() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in self?.handleDidEnterBackground() }
            return
        }
        isInBackground = true
        stopTimer()
    }

    func refreshNow() {
        let footprint = Self.currentPhysFootprintBytes()
        let available = Self.currentAvailableMemoryBytes()
        let thermal = ProcessInfo.processInfo.thermalState

        let apply = {
            var next = self.snapshot
            next.physFootprintBytes = footprint
            if footprint > next.peakFootprintBytes {
                next.peakFootprintBytes = footprint
            }
            next.availableMemoryBytes = available
            next.thermalState = thermal
            next.lastUpdatedAt = Date()
            self.snapshot = next
        }

        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    private func registerThermalObserverIfNeeded() {
        guard thermalObserver == nil else { return }
        thermalObserver = NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            let newState = ProcessInfo.processInfo.thermalState
            var next = self.snapshot
            next.thermalState = newState
            next.lastUpdatedAt = Date()
            self.snapshot = next
            DiagnosticLogger.shared.log(
                newState == .serious || newState == .critical ? .warning : .info,
                category: "Thermal",
                "Thermal state changed to \(Self.thermalStateLabel(for: newState))"
            )
        }
    }

    private func startTimerIfNeeded() {
        guard timer == nil else { return }
        let newTimer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refreshNow()
        }
        RunLoop.main.add(newTimer, forMode: .common)
        timer = newTimer
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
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
