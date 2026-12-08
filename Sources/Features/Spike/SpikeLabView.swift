import SwiftUI

struct SpikeLabView: View {
    var embedInNavigationView: Bool = true

    @StateObject private var viewModel = SpikeLabViewModel()
    @ObservedObject private var activeSessionStore = ActiveSessionStore.shared
    @ObservedObject private var accountStore = AccountStore.shared
    @ObservedObject private var metrics = SystemMetricsMonitor.shared
    @State private var showTokenPlaintext = false

    var body: some View {
        Group {
            if embedInNavigationView {
                NavigationView {
                    spikeListContent
                }
                .navigationViewStyle(StackNavigationViewStyle())
            } else {
                spikeListContent
            }
        }
        .onAppear {
            SystemMetricsMonitor.shared.beginObserving()
            viewModel.refreshInstanceCounters()
            activeSessionStore.reloadActiveSession()
        }
        .onDisappear {
            SystemMetricsMonitor.shared.endObserving()
        }
        .alert(
            "M0.5 Spike",
            isPresented: Binding(
                get: { viewModel.alertMessage != nil },
                set: { if !$0 { viewModel.alertMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                viewModel.alertMessage = nil
            }
        } message: {
            Text(viewModel.alertMessage ?? "")
        }
    }

    private var spikeListContent: some View {
        List {
            if let session = activeSessionStore.activeSession {
                recoveryBannerSection(session)
            }

            rendererSection
            localSpikeSection
            driveSpikeSection
            baselineMetricsSection
        }
        .listStyle(InsetGroupedListStyle())
        .navigationTitle("M0.5 Spike Lab")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Cold-Start / Jetsam Recovery Banner (§6)

    private func recoveryBannerSection(_ session: ActivePlayerSession) -> some View {
        Section(header: Text("Pemulihan Sesi (Cold Start / Jetsam)")) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.counterclockwise.circle.fill")
                        .foregroundColor(.orange)
                        .font(.title3)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Lanjutkan \(SpikePlayerViewController.decodeDisplayName(session.fileName))")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(2)
                        Text("Posisi \(SpikePlayerViewController.formatClock(session.position)) • \(session.renderer)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }

                HStack(spacing: 10) {
                    Button(action: {
                        viewModel.resumeActiveSession(session)
                    }) {
                        Text("Lanjutkan")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)

                    Button(role: .destructive, action: {
                        viewModel.dismissActiveSessionBanner()
                    }) {
                        Text("Abaikan")
                            .font(.subheadline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - Renderer Picker

    private var rendererSection: some View {
        Section(
            header: Text("Renderer (Plan A — MoltenVK)"),
            footer: Text("Default menggunakan vo=gpu-next dengan hwdec=videotoolbox,videotoolbox-copy. Pilih vo=gpu hanya jika gpu-next bermasalah di A10.")
        ) {
            Picker("Renderer", selection: $viewModel.selectedRenderer) {
                ForEach(RendererOption.allCases) { option in
                    Text(option.rawValue).tag(option)
                }
            }
            .pickerStyle(SegmentedPickerStyle())
        }
    }

    // MARK: - 0.5A Local File Spike

    private var localSpikeSection: some View {
        Section(
            header: Text("0.5A — File Lokal (Files)"),
            footer: Text("Membuka langsung lewat security-scoped URL tanpa menyalin file video ke storage aplikasi.")
        ) {
            Button(action: {
                viewModel.openLocalFilePicker()
            }) {
                HStack {
                    Image(systemName: "folder.badge.plus")
                    Text("Pilih Video dari Files (.mkv, .mp4, .mov)")
                }
            }

            if let lastName = viewModel.lastLocalFileName, !lastName.isEmpty {
                Button(action: {
                    viewModel.replayLastLocalFile()
                }) {
                    HStack {
                        Image(systemName: "play.circle")
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Buka Ulang File Terakhir")
                                .font(.subheadline)
                            Text(lastName)
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 0.5B Google Drive Spike

    private var driveSpikeSection: some View {
        Section(
            header: Text("0.5B — Google Drive (OAuth / Manual)"),
            footer: Text("Streaming lewat mpv_stream_cb drive://<accountId>/<fileId> dengan HTTP Range 4 MiB. Mode Akun OAuth memakai TokenManager (auto-refresh single-flight).")
        ) {
            Picker("Sumber Token", selection: $viewModel.driveAuthMode) {
                ForEach(SpikeDriveAuthMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            .pickerStyle(SegmentedPickerStyle())

            if viewModel.driveAuthMode == .oauthAccount {
                if let active = accountStore.activeAccount {
                    HStack(spacing: 8) {
                        Image(systemName: active.needsReauth ? "exclamationmark.triangle.fill" : "person.crop.circle.fill.badge.checkmark")
                            .foregroundColor(active.needsReauth ? .red : .green)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(active.displayName)
                                .font(.subheadline.weight(.semibold))
                            Text(active.needsReauth ? "Perlu login ulang di tab Akun" : active.email)
                                .font(.caption)
                                .foregroundColor(active.needsReauth ? .red : .secondary)
                        }
                    }
                } else {
                    Text("Belum ada akun OAuth aktif. Login dulu di tab Akun.")
                        .font(.caption)
                        .foregroundColor(.orange)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Google Drive File ID")
                    .font(.caption)
                    .foregroundColor(.secondary)
                TextField("Contoh: 1AbCdEfGhIjKlMnOpQrStUvWxYz", text: $viewModel.driveFileId)
                    .font(.system(.subheadline, design: .monospaced))
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Label File (Opsional)")
                    .font(.caption)
                    .foregroundColor(.secondary)
                TextField("Contoh: Ep01_1080p.mkv", text: $viewModel.driveFileName)
                    .font(.subheadline)
                    .autocapitalization(.none)
                    .disableAutocorrection(true)
            }

            if viewModel.driveAuthMode == .manualToken {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Access Token (ya29...)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Spacer()
                        Button(showTokenPlaintext ? "Sembunyikan" : "Tampilkan") {
                            showTokenPlaintext.toggle()
                        }
                        .font(.caption)
                    }

                    if showTokenPlaintext {
                        TextField("Tempel access token manual", text: $viewModel.accessToken)
                            .font(.system(.caption, design: .monospaced))
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                    } else {
                        SecureField("Tempel access token manual", text: $viewModel.accessToken)
                            .font(.system(.caption, design: .monospaced))
                            .autocapitalization(.none)
                            .disableAutocorrection(true)
                    }
                }

                Toggle("Mulai dengan Simulasi Token Rusak (401)", isOn: $viewModel.simulateCorruptOnStart)
                    .font(.subheadline)
            }

            Button(action: {
                viewModel.playGoogleDriveSpike()
            }) {
                HStack {
                    Image(systemName: "play.fill")
                    Text("Putar dari Google Drive")
                        .font(.subheadline.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
        }
    }

    // MARK: - Baseline Memory & Instance Counters

    private var baselineMetricsSection: some View {
        Section(
            header: Text("Baseline Memori & Counter Deinit"),
            footer: Text("Setelah tutup player, counter VC / Engine / Metal harus kembali ke 0 dan phys_footprint mendekati baseline.")
        ) {
            metricRow("phys_footprint", SystemMetricsMonitor.formatMB(metrics.physFootprintBytes))
            metricRow("os_proc_available_memory", SystemMetricsMonitor.formatMB(metrics.availableMemoryBytes))
            metricRow("Thermal State", SystemMetricsMonitor.thermalStateLabel(for: metrics.thermalState))
            metricRow(
                "Live Instance (VC / Eng / Mtl)",
                "\(viewModel.liveVCCount) / \(viewModel.liveEngineCount) / \(viewModel.liveMetalCount)"
            )
        }
    }

    private func metricRow(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title)
                .font(.subheadline)
                .foregroundColor(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(.subheadline, design: .monospaced))
        }
    }
}
