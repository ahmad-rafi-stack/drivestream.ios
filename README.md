<p align="center">
  <img src="AppIcon_1024.png" width="120" alt="DriveStream Icon" />
</p>

<h1 align="center">DriveStream</h1>

<p align="center">
  Pemutar video dan penjelajah media Google Drive native untuk iOS, dirancang khusus agar ringan, stabil, dan bebas putus saat memutar file MKV/MP4 lengkap dengan subtitle tertanam (ASS/SSA/SRT/PGS) pada perangkat RAM 3 GB seperti iPhone 7 Plus (iOS 15).
</p>

<p align="center">
  <img src="https://img.shields.io/badge/iOS-15.0%2B-007AFF?style=flat-square&logo=apple&logoColor=white" alt="iOS 15.0+" />
  <img src="https://img.shields.io/badge/Swift-5.0-F05138?style=flat-square&logo=swift&logoColor=white" alt="Swift 5.0" />
  <img src="https://img.shields.io/badge/Engine-MPVKit%20%2F%20libmpv-6C3483?style=flat-square" alt="MPVKit / libmpv" />
  <img src="https://img.shields.io/badge/Install-TrollStore-10B981?style=flat-square" alt="TrollStore" />
</p>

---

## Fitur Utama

### Streaming Google Drive (MKV/MP4 + Subtitle Utuh)
- Berbasis **MPVKit** (`libmpv` + `FFmpeg` + `libass` + `libplacebo` + `MoltenVK`) dengan akselerasi perangkat keras `hwdec=videotoolbox,videotoolbox-copy` dan renderer `vo=gpu-next`.
- Streaming langsung dari Google Drive via protokol kustom `drive://` (`DriveByteSource` + `mpv_stream_cb`) menggunakan HTTP Range request tanpa perlu mengunduh file penuh.
- Mendukung penuh **subtitle tertanam** (`.ass`/`.ssa` lengkap dengan styling & posisi, `.srt`, `.vtt`, hingga PGS) serta **deteksi otomatis subtitle eksternal** di folder yang sama (prioritas bahasa Indonesia/Inggris, juga tersedia tombol pemilih manual).

### Anti-Putus & Ramah RAM 3 GB
- **Simpan posisi tonton real-time** (`ActiveSessionStore`) untuk resume akurat setelah keluar, berpindah aplikasi, maupun cold-start pasca jetsam iOS (pemulihan 1-ketuk).
- **Single-flight OAuth refresh** (`TokenManager`) dengan manajemen kedaluwarsa otomatis—mencegah badai refresh 401 saat beberapa request berjalan bersamaan.
- **Pemulihan jaringan otomatis** (`NWPathMonitor`): menahan pemutaran dengan aman saat Wi-Fi/seluler terputus dan melanjutkannya kembali otomatis begitu koneksi pulih.
- **Background memory trim**: memangkas demuxer cache (`8MiB`/`4MiB`), menonaktifkan output video (`vid=no`), dan mengosongkan cache gambar sementara saat masuk background agar tidak mudah diterminasi sistem pada RAM 3 GB.

### Pemutar Video Modern
- **Gestur presisi tanpa getaran (bebas haptic):**
  - Ketuk ganda akumulatif sisi kiri/kanan (`-10s` / `+10s`, zona 30% / 40% / 30%).
  - Tahan sisi kanan layar untuk mempercepat sementara ke **`2x`** (otomatis kembali ke kecepatan semula saat dilepas).
  - Geser vertikal tepi kiri untuk **Kecerahan** dan tepi kanan untuk **Volume**, dengan indikator **bar vertikal ramping gaya VLC** di pinggir layar agar tidak menutupi area tengah video.
  - **Pinch-to-zoom 1x–4x** lengkap dengan **pan/geser 60fps** serta tombol **Fit / Fill**.
- **Scrubber ramping 44pt anti-jumpback**, tombol **Episode Sebelumnya / Berikutnya** dalam satu folder, serta **memori preferensi track Audio & Subtitle per folder** (`FolderTrackPreferencesStore`).

### Kunci Orientasi & Kunci Layar (Screen Lock)
- **Pengunci Orientasi 3-mode** (`OrientationLockManager`): otomatis, kunci Portrait, atau kunci Landscape—tetap dapat masuk mode Landscape meskipun *Portrait Orientation Lock* sistem iOS sedang aktif.
- **Screen Lock anti-tembus** (`ScreenLockOverlayView`): menonaktifkan seluruh gestur dan kontrol selama menonton; ketuk layar memunculkan tombol gembok selama 2,5 detik, lalu tahan selama 0,7 detik (dengan indikator cincin progres melingkar) untuk membuka kunci.

### Multi-Akun, Beranda & Jelajah Bersih
- **Multi-Akun Google OAuth 2.0 PKCE** (`drive.readonly`) dengan penyimpanan token aman di **iOS Keychain**.
- **Tab Beranda (*Lanjutkan Menonton*)**: menampilkan riwayat tontonan terbaru lengkap dengan **thumbnail adegan terakhir yang ditonton** (diambil dari frame `screenshot-raw` → JPEG `320px`).
- **Tab Jelajah bersih**: otomatis menyaring hanya **Folder, Video, dan Foto** (menyembunyikan dokumen/PDF/file non-media), mendukung fitur **Sembunyikan Folder**, tampilan Daftar/Grid, pengurutan, dan **pencarian real-time** (debounce `380 ms`).
- **Photo Viewer cepat 2 lapis**: pratinjau instan `=s1600` yang dilanjutkan dengan decode `ImageIO` hingga `2048 px` yang menghormati orientasi EXIF, lengkap dengan swipe antar foto dan zoom.

---

## Target Perangkat & Arsitektur

- **Target Utama:** iPhone 7 Plus (Apple A10, `arm64`, RAM 3 GB, iOS 15.0–15.8.8) dan perangkat iOS 15.0+ lainnya (arm64).
- **Arsitektur Hibrida:** **UIKit** untuk siklus hidup window, penguncian orientasi, pemutar video (`VideoPlayerViewController`), dan penampil foto (`PhotoPagerViewController`); **SwiftUI** (`NavigationView` `.stack`) untuk antarmuka utama (`HomeView`, `DriveBrowserView`, `SettingsView`).
- **Isolasi Engine:** `import Libmpv` dibatasi ketat hanya di dalam `Sources/Engine/` sehingga lapisan UI, jaringan, dan autentikasi tetap terpisah bersih.

```text
Sources/
├── App/                    # AppDelegate, SceneDelegate, OrientationLockManager, RootTabView
├── Core/
│   ├── Auth/               # OAuthPKCEClient, TokenManager, AccountStore, KeychainStore, OAuthModels
│   ├── Diagnostics/        # DiagnosticLogger, SessionMarker, SystemMetricsMonitor
│   ├── Drive/              # DriveAPIClient, DriveItem
│   ├── Media/              # DriveImagePipeline (cache thumbnail & decode ImageIO)
│   └── Persistence/        # ActiveSessionStore, AppPreferences, ContinueThumbCache,
│                           # FolderTrackPreferencesStore, HiddenFoldersStore
├── Engine/                 # PlayerEngine, MPVEngine, MetalLayerView, MPVStreamBridge (Libmpv)
├── Streaming/              # ByteStreamSource, DriveByteSource (HTTP Range + drive://)
├── Features/
│   ├── Home/               # HomeView, HomeViewModel (Lanjutkan Menonton)
│   ├── Browser/            # DriveBrowserView, DriveBrowserViewModel
│   ├── Photo/              # PhotoPagerViewController, PhotoPageViewController
│   ├── Player/             # VideoPlayerViewController, CustomScrubberControl, SeekRippleOverlayView,
│   │                       # VerticalAdjustHUDView, ScreenLockOverlayView, ExternalSubtitleManager,
│   │                       # FolderPlaylistLoader
│   └── Settings/           # SettingsView, SettingsViewModel
└── Resources/
    └── Assets.xcassets/    # AppIcon.appiconset
```

---

## Panduan Build Sendiri (Tanpa Mac via GitHub Actions + TrollStore)

Proyek ini menggunakan **XcodeGen** (`project.yml`) dan workflow **GitHub Actions** (`.github/workflows/build-ipa.yml`) untuk membangun IPA `arm64` yang sudah di-fake-sign menggunakan `ldid` beserta entitlements TrollStore (`Signing/DriveStream.entitlements`).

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
- Anda melakukan push tag berawalan `v*` (misalnya `git tag v1.0.0 && git push origin v1.0.0`).

Setelah selesai, unduh artefak **`DriveStream.ipa`** pada halaman ringkasan workflow (tersedia selama 14 hari).

### 4. Instalasi via TrollStore & Login Google
1. Kirim file `DriveStream.ipa` ke iPhone (via AirDrop, Files, Telegram, dsb.) lalu buka dengan **TrollStore** untuk menginstal.
2. Buka **DriveStream → Pengaturan → Tambah Akun Google**.
3. Saat muncul layar peringatan **"Google belum memverifikasi aplikasi ini"** (*Google hasn't verified this app*), itu **normal** untuk aplikasi pribadi yang belum diajukan verifikasi publik Google. Ketuk **Lanjutan (Advanced) → Buka DriveStream (tidak aman)** lalu izinkan akses baca Drive (`drive.readonly`).

---

## Kredit & Catatan Lisensi

- Engine pemutaran video menggunakan [**MPVKit**](https://github.com/mpvkit/MPVKit) (`v1.0.0`, distribusi **LGPL**) yang memaketkan `libmpv` (`v0.41.0`), `FFmpeg` (`n8.1.2`), `libass` (`0.17.5`), `libplacebo` (`7.360.1`), dan `MoltenVK` (`1.4.2`).
- **Privasi & Keamanan:** Repositori ini **tidak menyimpan token, kredensial, maupun Client ID** apa pun. `GDRIVE_CLIENT_ID` disuntikkan hanya saat proses build melalui GitHub Secrets, dan seluruh token akun pengguna disimpan lokal di iOS Keychain perangkat.
