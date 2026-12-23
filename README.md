<p align="center">
  <img src="AppIcon_1024.png" width="120" alt="DriveStream Icon" />
</p>

<h1 align="center">DriveStream</h1>

<p align="center">
  Pemutar video dan penjelajah media Google Drive native untuk iOS, dirancang khusus agar ringan, stabil, dan bebas putus saat memutar file MKV/MP4 lengkap dengan subtitle tertanam (ASS/SSA/SRT/PGS) pada perangkat RAM 3 GB seperti iPhone 7 Plus (iOS 15).
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Version-v1.1.0-111827?style=flat-square" alt="v1.1.0" />
  <img src="https://img.shields.io/badge/iOS-15.0%2B-007AFF?style=flat-square&logo=apple&logoColor=white" alt="iOS 15.0+" />
  <img src="https://img.shields.io/badge/Swift-5.0-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 5.0" />
  <img src="https://img.shields.io/badge/Engine-MPVKit%20%2F%20libmpv-6C3483?style=flat-square" alt="MPVKit / libmpv" />
  <img src="https://img.shields.io/badge/Install-TrollStore-10B981?style=flat-square" alt="TrollStore" />
</p>

---

## Fitur Utama (`v1.1.0`)

### Streaming Google Drive (MKV/MP4 + Subtitle Utuh)
- Berbasis **MPVKit** (`libmpv` + `FFmpeg` + `libass` + `libplacebo` + `MoltenVK`) dengan akselerasi perangkat keras `hwdec=videotoolbox,videotoolbox-copy` dan renderer `vo=gpu-next`.
- Streaming langsung dari Google Drive via protokol kustom `drive://` (`DriveByteSource` + `mpv_stream_cb`) menggunakan HTTP Range `4 MiB` (1 prefetch + pin blok awal/akhir) tanpa perlu mengunduh file penuh; `open()` langsung 0-network saat ukuran file sudah diketahui dengan fallback metadata *lazy* yang selalu dapat dibatalkan seketika.
- Atribusi event mpv secara ketat melalui `playlist_entry_id` & penandaan generasi stream agar perpindahan episode cepat (Next/Prev) bebas kontaminasi state.
- Mendukung penuh **subtitle tertanam** (`.ass`/`.ssa` lengkap dengan styling & posisi, `.srt`, `.vtt`, hingga PGS) serta **deteksi otomatis subtitle eksternal** di folder yang sama (prioritas bahasa Indonesia/Inggris, dilengkapi pemilih manual).

### Anti-Putus, Ketahanan Data & Ramah RAM 3 GB
- **Pemulihan background mulus & simpan posisi real-time (`ActiveSessionStore`):** membatalkan soket basi saat masuk background dan langsung menyambung ulang mulus saat kembali ke foreground sesuai status terakhir (Playing tetap Playing, Pause tetap Pause), ditambah pemulihan cold-start 1-ketuk pasca jetsam iOS.
- **Single-flight OAuth refresh (`TokenManager`):** mencegah badai refresh 401 paralel, melakukan retry aman untuk gangguan jaringan transien, dan mengecualikan waktu app tersuspend dari jendela gagal 60 detik.
- **Pemulihan jaringan otomatis (`NWPathMonitor`):** menahan pemutaran dengan aman saat Wi-Fi/seluler terputus dan melanjutkannya otomatis begitu koneksi pulih.
- **Background memory trim & pengamanan RAM 3 GB:** memangkas demuxer cache (`8MiB`/`4MiB`), menonaktifkan output video (`vid=no`), dan mengosongkan cache memori gambar saat masuk background, menerima memory warning, maupun saat membuka pemutar video.
- **Perlindungan berkas JSON korup (`JSONPersistenceGuard`):** otomatis mencadangkan berkas lokal yang korup ke `.corrupt.<timestamp>.json` (maks. 2 cadangan) dengan decoding toleran per-entri untuk `WatchRecord` agar riwayat tontonan tidak pernah tertimpa kosong.

### Pemutar Video Modern (Gaya VLC + Kontrol Penuh)
- **Tata letak HUD bergaya VLC yang bersih (bebas haptic & bebas spinner bulat pengganggu):**
  - Tombol **Play/Pause optimistis** tetap di tengah layar dan responsif kapan saja termasuk saat loading/buffering tanpa kedipan ikon.
  - **Poster adegan terakhir `0 ms`** & durasi awal langsung tampil sebelum frame pertama terbuka.
  - Indikator waktu berjalan (kiri) dan total durasi / sisa waktu (kanan, ketuk untuk toggle) tepat di atas scrubber.
  - **Scrubber real-time tanpa suara robotik** (paused throttled keyframe preview + kapsul waktu melayang 60fps + exact seek saat dilepas).
  - **Gestur geser horizontal kiri/kanan di tengah layar** untuk skip cepat tanpa membuka bar bawah, lengkap dengan kapsul delta angka gaya VLC (`+00:10`, `-01:15`, `+1:01:05`).
  - Ketuk ganda akumulatif sisi kiri/kanan (`-00:10` / `+00:10`, zona 30% / 40% / 30%).
  - Tahan sisi kanan layar untuk mempercepat sementara ke **`2x`** (ikon SF Symbol `forward.fill`, otomatis kembali ke kecepatan semula saat dilepas).
  - Geser vertikal tepi kiri untuk **Kecerahan** (dengan **pemulihan kecerahan otomatis** saat keluar player) dan tepi kanan untuk **Volume Booster hingga `200%`** (`volume-max=200` dengan bar putih `0–100%` dan oranye/amber `101–200%`), lengkap dengan **dukungan tombol volume fisik** via KVO `outputVolume` (otomatis step-down boost saat Volume Turun & unmute hanya saat volume dinaikkan).
  - **Pinch-to-zoom 1x–4x** & **pan/geser GPU 60fps** (`CGAffineTransform`), tombol **Fit / Fill**, dan rotasi Portrait ↔ Landscape mulus tanpa glitch pojok saat Playing maupun Paused.
- **Menu Opsi `•••` bergaya VLC (`PlayerOptionsSheetViewController`):**
  - **Filter Video GPU real-time:** Kecerahan, Kontras, Rona, Saturasi, dan Gamma (`-100...100`) + Reset & indikator aktif di tepi layar.
  - **Gaya Subtitle + Pratinjau Langsung:** pilih warna teks, jenis font iOS, 4 gaya tepi (*Garis Tepi*, *Bayangan*, *Tepi + Bayangan*, *Tanpa Tepi*), ukuran (`60%–180%`), posisi vertikal dari bawah (`0–20%`), tebal (Bold), latar kotak gelap (`background-box`), dan opsi timpa gaya `.ass` (anime MKV).
  - **Pengatur Waktu Tidur (Sleep Timer):** picker Jam & Menit, otomatis pause & mengizinkan layar mati saat waktu habis.
  - **Pilih Babak (Chapters MKV):** daftar babak tertanam dengan sorotan babak aktif & exact seek 1-ketuk.
- **Navigasi episode & memori track:** tombol **Episode Sebelumnya / Berikutnya** dalam satu folder, serta **memori preferensi track Audio & Subtitle per akun & per folder** (`FolderTrackPreferencesStore` dengan migrasi otomatis preferensi lama).

### Kunci Orientasi & Kunci Layar (Screen Lock)
- **Pengunci Orientasi 3-mode (`OrientationLockManager`):** otomatis, kunci Portrait, atau kunci Landscape—tetap dapat masuk mode Landscape meskipun *Portrait Orientation Lock* sistem iOS sedang aktif.
- **Screen Lock anti-tembus (`ScreenLockOverlayView`):** menonaktifkan seluruh gestur dan kontrol selama menonton; ketuk layar memunculkan tombol gembok selama 2,5 detik, lalu tahan selama 0,7 detik (dengan indikator cincin progres melingkar) untuk membuka kunci.

### Multi-Akun, Beranda, Jelajah & Privasi
- **Multi-Akun Google OAuth 2.0 PKCE (`drive.readonly`)** dengan penyimpanan token aman di **iOS Keychain** (`AfterFirstUnlockThisDeviceOnly`), isolasi cache per `accountId`, dan pembersihan total seluruh token, riwayat, sesi aktif, folder tersembunyi, preferensi track, serta cache saat akun dihapus.
- **Tab Beranda (*Lanjutkan Menonton*) & Jelajah:** menampilkan riwayat tontonan terbaru beserta **thumbnail adegan terakhir** (`screenshot-raw` → JPEG `320px`) baik di Beranda maupun di Jelajah, dilengkapi mode **Pilih** (multi-select hapus batch) dengan animasi 60fps tanpa disk I/O di main thread.
- **Tab Jelajah bersih & tangguh:** menyaring hanya **Folder, Video, dan Foto** (menyembunyikan PDF/ZIP/RAR/SRT sambil tetap memuat subtitle otomatis), mendukung **Sembunyikan Folder**, tampilan Daftar/Grid lengkap dengan **tombol refresh khusus mode Grid** untuk iOS 15, toleran terhadap shortcut Drive rusak, pengurutan, dan **pencarian real-time** (debounce `380 ms`).
- **Photo Viewer cepat 2 lapis:** pratinjau instan `=s1600` yang ditingkatkan ke decode `ImageIO` hingga `2048 px` (menghormati EXIF) dengan pembatasan decode paralel serta pembatalan prefetch saat memory warning.
- **Diagnostik ringkas & aman privasi:** HUD diagnostik opsional di player serta ekspor log ringkas (level `warn` libmpv, maks. 1.500 baris terbaru) dengan penyensoran otomatis untuk token OAuth, header `Authorization`/`Bearer`, `code_verifier`, dan alamat email.

---

## Target Perangkat & Arsitektur

- **Target Utama:** iPhone 7 Plus (Apple A10, `arm64`, RAM 3 GB, iOS 15.0–15.8.8) dan perangkat iOS 15.0+ lainnya (`arm64`).
- **Arsitektur Hibrida:** **UIKit** untuk siklus hidup window, penguncian orientasi, pemutar video (`VideoPlayerViewController`), dan penampil foto (`PhotoPagerViewController`); **SwiftUI** (`NavigationView` `.stack`) untuk antarmuka utama (`HomeView`, `DriveBrowserView`, `SettingsView`).
- **Isolasi Engine:** `import Libmpv` dibatasi ketat hanya di dalam `Sources/Engine/` (diverifikasi otomatis oleh `scripts/preflight.py`).

```text
Sources/
├── App/                    # AppDelegate, SceneDelegate, OrientationLockManager, RootTabView
├── Core/
│   ├── Auth/               # OAuthPKCEClient, TokenManager, AccountStore, KeychainStore, OAuthModels
│   ├── Diagnostics/        # DiagnosticLogger, SessionMarker, SystemMetricsMonitor
│   ├── Drive/              # DriveAPIClient, DriveItem
│   ├── Media/              # DriveImagePipeline (cache per-akun & decode ImageIO)
│   └── Persistence/        # ActiveSessionStore, AppPreferences, ContinueThumbCache,
│                           # FolderTrackPreferencesStore, HiddenFoldersStore, JSONPersistenceGuard
├── Engine/                 # PlayerEngine, MPVEngine, MetalLayerView, MPVStreamBridge (Libmpv)
├── Streaming/              # ByteStreamSource, DriveByteSource (HTTP Range + drive://)
├── Features/
│   ├── Home/               # HomeView, HomeViewModel (Lanjutkan Menonton)
│   ├── Browser/            # DriveBrowserView, DriveBrowserViewModel
│   ├── Photo/              # PhotoPagerViewController, PhotoPageViewController
│   ├── Player/             # VideoPlayerViewController, PlayerOptionsSheetViewController,
│   │                       # CustomScrubberControl, SeekRippleOverlayView, VerticalAdjustHUDView,
│   │                       # ScreenLockOverlayView, ExternalSubtitleManager, FolderPlaylistLoader
│   └── Settings/           # SettingsView, SettingsViewModel
└── Resources/
    └── Assets.xcassets/    # AppIcon.appiconset
```

---

## Panduan Build Sendiri (Tanpa Mac via GitHub Actions + TrollStore)

Proyek ini menggunakan **XcodeGen** (`project.yml`) dan workflow **GitHub Actions** (`.github/workflows/build-ipa.yml`) untuk membangun IPA `arm64` yang di-fake-sign dengan `ldid` beserta entitlements TrollStore (`Signing/DriveStream.entitlements`), dilengkapi validasi wajib `GDRIVE_CLIENT_ID` pada tag rilis `v*` serta masa simpan artefak **`1 hari`** (`retention-days: 1`).

### 1. Siapkan OAuth Client di Google Cloud Console
1. Buka [Google Cloud Console](https://console.cloud.google.com/) dan buat proyek baru (atau pilih proyek yang ada).
2. Aktifkan **Google Drive API** melalui *APIs & Services → Library*.
3. Konfigurasi **OAuth consent screen** (*Google Auth Platform → Audience*):
   - Pilih tipe pengguna **External**.
   - Tambahkan scope **`https://www.googleapis.com/auth/drive.readonly`**.
   - Ubah status publikasi ke **In production** agar refresh token tidak kedaluwarsa setiap 7 hari (untuk penggunaan pribadi tidak perlu mengajukan verifikasi Google).
4. Buat kredensial di *Credentials → Create Credentials → OAuth client ID*:
   - Application type: **iOS**
   - Bundle ID: **`com.rafi.drivestream`**
5. Salin nilai **Client ID** yang dihasilkan (format: `<CLIENT_ID>.apps.googleusercontent.com`).

### 2. Tambahkan GitHub Secret
1. Fork atau clone repositori ini ke akun GitHub Anda.
2. Buka **Settings → Secrets and variables → Actions → New repository secret**.
3. Tambahkan secret:
   - **Name:** `GDRIVE_CLIENT_ID`
   - **Secret:** `<CLIENT_ID>.apps.googleusercontent.com` milik Anda.

### 3. Jalankan Build IPA
Workflow **`Build DriveStream IPA`** berjalan otomatis pada runner `macos-15` saat:
- Anda menjalankannya secara manual dari tab **Actions → Build DriveStream IPA → Run workflow** (`workflow_dispatch`), atau
- Anda melakukan push tag berawalan `v*` (misalnya `git tag v1.1.0 && git push origin v1.1.0`).

Setelah selesai, segera unduh artefak **`DriveStream.ipa`** pada halaman ringkasan workflow (tersedia selama **1 hari**).

### 4. Instalasi via TrollStore & Login Google
1. Kirim file `DriveStream.ipa` ke iPhone (via AirDrop, Files, Telegram, dsb.) lalu buka dengan **TrollStore** untuk menginstal.
2. Buka **DriveStream → Pengaturan → Tambah Akun Google**.
3. Saat muncul layar peringatan **"Google belum memverifikasi aplikasi ini"** (*Google hasn't verified this app*), itu **normal** untuk aplikasi pribadi yang belum diajukan verifikasi publik Google. Ketuk **Lanjutan (Advanced) → Buka DriveStream (tidak aman)** lalu izinkan akses baca Drive (`drive.readonly`).

---

## Kredit & Catatan Lisensi

- Engine pemutaran video menggunakan [**MPVKit**](https://github.com/mpvkit/MPVKit) (`v1.0.0`, distribusi **LGPL**) yang memaketkan `libmpv` (`v0.41.0`), `FFmpeg` (`n8.1.2`), `libass` (`0.17.5`), `libplacebo` (`7.360.1`), dan `MoltenVK` (`1.4.2`).
- **Privasi & Keamanan:** Repositori ini **tidak menyimpan token, kredensial, maupun Client ID** apa pun. `GDRIVE_CLIENT_ID` disuntikkan hanya saat proses build melalui GitHub Secrets, seluruh token akun pengguna disimpan lokal di iOS Keychain perangkat, dan log diagnostik disensor otomatis dari token serta alamat email sebelum diekspor.
