import SwiftUI

struct DiagnosticsDashboardView: View {
    @StateObject private var viewModel = DiagnosticsViewModel()
    @ObservedObject private var metrics = SystemMetricsMonitor.shared
    @ObservedObject private var sessionMarker = SessionMarker.shared
    @State private var imageCacheBytes: Int64 = 0

    var body: some View {
        NavigationView {
            List {
                mpvSection
                hudSection
                toolsAndCacheSection
                keychainSection
                logSection
            }
            .listStyle(InsetGroupedListStyle())
            .navigationTitle("DriveStream M0")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(action: {
                        viewModel.exportLogsViaShareSheet()
                    }) {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .accessibilityLabel("Ekspor Log")
                }
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear {
            SystemMetricsMonitor.shared.beginObserving()
            viewModel.onAppear()
            Task {
                imageCacheBytes = await DriveImagePipeline.shared.diskCacheSizeBytesAsync()
            }
        }
        .onDisappear {
            SystemMetricsMonitor.shared.endObserving()
        }
        .alert(
            "Ekspor Log",
            isPresented: Binding(
                get: { viewModel.exportErrorMessage != nil },
                set: { if !$0 { viewModel.exportErrorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                viewModel.exportErrorMessage = nil
            }
        } message: {
            Text(viewModel.exportErrorMessage ?? "")
        }
    }

    // MARK: - 1. MPVKit / libmpv Probe Section

    private var mpvSection: some View {
        Section(header: Text("Engine Probe (MPVKit / libmpv)")) {
            if viewModel.isProbingMPV {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Menjalankan mpv_create() di background queue...")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            } else if let report = viewModel.mpvReport {
                statusRow(
                    title: "Status Linking",
                    value: report.succeeded ? "OK (\(report.durationMs) ms)" : "Gagal",
                    color: report.succeeded ? .green : .red
                )
                if let errorSummary = report.errorSummary {
                    Text(errorSummary)
                        .font(.caption)
                        .foregroundColor(.red)
                }
                kvRow(title: "libmpv", value: report.mpvVersion)
                kvRow(title: "FFmpeg", value: report.ffmpegVersion)
                if let libass = report.libassVersion {
                    kvRow(title: "libass", value: libass)
                }
                kvRow(title: "Client API", value: report.clientAPIVersion)
                kvRow(title: "Log mpv tercatat", value: "\(report.forwardedLogCount) baris")

                VStack(alignment: .leading, spacing: 6) {
                    Text("Opsi VO (Persiapan M0.5)")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                    ForEach(report.voResults) { item in
                        optionBadgeRow(item)
                    }
                }
                .padding(.vertical, 2)

                VStack(alignment: .leading, spacing: 6) {
                    Text("Opsi GPU & HWDec (Persiapan M0.5)")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                    ForEach(report.extraOptionResults) { item in
                        optionBadgeRow(item)
                    }
                }
                .padding(.vertical, 2)

                if !report.discoveredVOsFromHelp.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("VO dari vo=help")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.secondary)
                        Text(report.discoveredVOsFromHelp.joined(separator: ", "))
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.primary)
                    }
                    .padding(.vertical, 2)
                }
            } else {
                Text("Belum ada hasil probe.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }

            Button(action: {
                viewModel.runMPVProbe()
            }) {
                HStack {
                    Image(systemName: "arrow.clockwise")
                    Text("Uji Ulang Probe libmpv")
                }
            }
            .disabled(viewModel.isProbingMPV)
        }
    }

    // MARK: - 2. Live Memory, Thermal & Session HUD

    private var hudSection: some View {
        Section(header: Text("HUD Memori, Thermal & Sesi")) {
            kvRow(
                title: "phys_footprint",
                value: SystemMetricsMonitor.formatMB(metrics.physFootprintBytes)
            )
            kvRow(
                title: "Puncak Sesi",
                value: SystemMetricsMonitor.formatMB(metrics.peakFootprintBytes)
            )
            kvRow(
                title: "os_proc_available_memory",
                value: SystemMetricsMonitor.formatMB(metrics.availableMemoryBytes)
            )
            kvRow(
                title: "Total RAM Perangkat",
                value: SystemMetricsMonitor.formatMB(metrics.physicalMemoryBytes)
            )
            statusRow(
                title: "Thermal State",
                value: SystemMetricsMonitor.thermalStateLabel(for: metrics.thermalState),
                color: thermalColor(metrics.thermalState)
            )
            statusRow(
                title: "Sesi Sebelumnya",
                value: sessionMarker.previousOutcome.title,
                color: sessionMarker.previousOutcome.isAbnormal ? .orange : .green
            )
            if let prev = sessionMarker.previousSession {
                kvRow(
                    title: "Update Sesi Lalu",
                    value: String(
                        format: "%@ (%.1f MB)",
                        viewModel.formatTimestamp(prev.updatedAt),
                        prev.lastFootprintMB
                    )
                )
            }
        }
    }

    // MARK: - 2.5 Tools & Image Cache

    private var toolsAndCacheSection: some View {
        Section(header: Text("Alat Uji & Cache Gambar")) {
            NavigationLink(destination: SpikeLabView(embedInNavigationView: false)) {
                HStack {
                    Image(systemName: "play.rectangle.fill")
                        .foregroundColor(.blue)
                    Text("Buka M0.5 Spike Lab (Lokal & Manual)")
                }
            }

            kvRow(title: "Cache Disk Gambar", value: formatByteCount(imageCacheBytes))

            Button(role: .destructive, action: {
                DriveImagePipeline.shared.clearAllCaches()
                imageCacheBytes = DriveImagePipeline.shared.diskCacheSizeBytes()
            }) {
                HStack {
                    Image(systemName: "trash")
                    Text("Bersihkan Cache Gambar")
                }
            }
        }
    }

    // MARK: - 3. Keychain Persistence Test

    private var keychainSection: some View {
        Section(
            header: Text("Tes Persistensi Keychain"),
            footer: Text("Gunakan Tulis lalu force quit / restart perangkat, kemudian buka lagi atau tekan Baca untuk memastikan item bertahan.")
        ) {
            HStack(spacing: 10) {
                Button(action: { viewModel.writeKeychainTestItem() }) {
                    Text("Tulis")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)

                Button(action: { viewModel.readKeychainTestItem() }) {
                    Text("Baca")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.bordered)

                Button(role: .destructive, action: { viewModel.deleteKeychainTestItem() }) {
                    Text("Hapus")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.bordered)
            }
            .padding(.vertical, 4)

            kvRow(title: "Aksi Terakhir", value: viewModel.keychainLastAction)
            kvRow(title: "Nilai Tersimpan", value: viewModel.keychainStoredValue ?? "(kosong)")
            statusRow(
                title: "OSStatus",
                value: keychainStatusDisplay,
                color: keychainStatusColor
            )
            kvRow(title: "Timestamp", value: viewModel.formatTimestamp(viewModel.keychainLastTimestamp))
        }
    }

    // MARK: - 4. Logs & Share Sheet Export

    private var logSection: some View {
        Section(header: Text("Log Diagnostik (Disensor)")) {
            kvRow(
                title: "File Log Berotasi",
                value: "\(viewModel.logSummary.fileCount) file (\(formatByteCount(viewModel.logSummary.totalBytes)))"
            )

            Button(action: {
                viewModel.exportLogsViaShareSheet()
            }) {
                HStack {
                    Image(systemName: "square.and.arrow.up")
                    Text("Ekspor Log (Share Sheet)")
                }
            }

            if !viewModel.recentLogs.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Log Terbaru")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                    ForEach(Array(viewModel.recentLogs.suffix(8).enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(.caption2, design: .monospaced))
                            .foregroundColor(.secondary)
                            .lineLimit(3)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    // MARK: - Helper Views

    private func kvRow(title: String, value: String) -> some View {
        HStack(alignment: .top) {
            Text(title)
                .font(.subheadline)
                .foregroundColor(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(.subheadline, design: .monospaced))
                .multilineTextAlignment(.trailing)
        }
    }

    private func statusRow(title: String, value: String, color: Color) -> some View {
        HStack(alignment: .top) {
            Text(title)
                .font(.subheadline)
                .foregroundColor(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(color)
                .multilineTextAlignment(.trailing)
        }
    }

    private func optionBadgeRow(_ item: MPVOptionProbeResult) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Image(systemName: item.isAccepted ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundColor(item.isAccepted ? .green : .orange)
            Text("\(item.optionName)=\(item.optionValue)")
                .font(.system(.caption, design: .monospaced))
            Spacer(minLength: 6)
            Text(item.isAccepted ? "Diterima" : "\(item.errorMessage) (\(item.statusCode))")
                .font(.caption2)
                .foregroundColor(item.isAccepted ? .green : .orange)
                .multilineTextAlignment(.trailing)
        }
    }

    private var keychainStatusDisplay: String {
        guard let status = viewModel.keychainLastStatus else { return "-" }
        return "\(status) (\(viewModel.keychainLastStatusMessage))"
    }

    private var keychainStatusColor: Color {
        switch viewModel.keychainStatusKind {
        case .idle:
            return .secondary
        case .success:
            return .green
        case .notFound:
            return .orange
        case .error:
            return .red
        }
    }

    private func thermalColor(_ state: ProcessInfo.ThermalState) -> Color {
        switch state {
        case .nominal:
            return .green
        case .fair:
            return .yellow
        case .serious:
            return .orange
        case .critical:
            return .red
        @unknown default:
            return .secondary
        }
    }

    private func formatByteCount(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }
}
