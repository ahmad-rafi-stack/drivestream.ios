# PRD DriveStream v1.2

**Status:** Siap dieksekusi sampai M0.5. M1 ke atas dikunci setelah M0.5 lulus.
**Target:** iPhone 7 Plus (A10, 3 GB RAM), iOS 15.0 minimum, diuji di iOS 15.8.8
**Repo Lokal & GitHub:** `D:\drivestream.ios` (`ahmad-rafi-stack/drivestream.ios`)
**Build:** XcodeGen + GitHub Actions `macos-15` (Xcode 16.4 + fallback), fake-sign `ldid`, instal TrollStore. Tanpa Mac.

---

## 0. Perubahan dari v1.1 ke v1.2

| Area | v1.1 | v1.2 |
|---|---|---|
| Background Jetsam / Cold Start | Hanya handle app yang masih hidup | Tambah simpan sesi aktif + kurangi memori saat background + pemulihan 1-tap pas cold start |
| Entitlements TrollStore | Belum ada `team-identifier` | Tambah `com.apple.developer.team-identifier` + verifikasi otomatis `ldid -e` di CI |
| GitHub Actions CI | Build macOS di tiap push, tanpa cache SPM | Preflight Linux tiap push; build macOS khusus tag `v*` / manual; `concurrency`; cache SPM; fallback Xcode |
| Renderer & HWDec di A10 | `vo=gpu-next` → `gpu`, `hwdec=videotoolbox` | Tambah `hwdec=videotoolbox,videotoolbox-copy` + cadangan `vo=libmpv` (OpenGL ES) sebelum VLCKit |
| Audio Default | Belum ditentukan | **Langsung bersuara** (unmuted default) |
| OAuth `drive.readonly` | Belum catat layar peringatan Google | Dicatat resmi: layar *"Google belum memverifikasi aplikasi ini"* normal (klik Lanjutan → Buka) |
| UX Kunci Layar & Orientasi | Belum sebut cara munculin gembok & Portrait Lock | Tap di mana saja munculin tombol gembok 2–3 dtk; catat perilaku Portrait Lock + iOS 16+ `#available` |
| Thumbnail MKV & Hi10P | Belum dicatat | Ikon cadangan per tipe file + header Auth untuk `thumbnailLink`; ekspektasi Hi10P 720p vs 1080p di A10 |

---

## 1. Tujuan dan Non-Goal

Memutar video (terutama anime MKV) dan menampilkan foto langsung dari Google Drive (multi-akun), dengan tiga prioritas utama:

1. MKV beserta subtitle tertanam (termasuk font & styling ASS/SSA) serta multi-audio berfungsi mulus.
2. Keluar app sebentar (misal balas WhatsApp) atau layar mati tidak memutus tontonan secara permanen — baik saat app masih hidup di background maupun jika dimatikan iOS (jetsam).
3. Kunci orientasi landscape dan kunci layar (gembok) 100% konsisten.

**Non-goal MVP:** unduhan offline, PiP, AirPlay, HDR/EDR, edit/hapus file Drive, iPad, background audio.

---

## 2. Batasan

- Swift 5.0, UIKit lifecycle (`AppDelegate` + `SceneDelegate`), SwiftUI untuk layar non-media.
- Tanpa API iOS 16+ kecuali di dalam blok `#available(iOS 16.0, *)`.
- Satu-satunya dependency eksternal: `MPVKit` (produk LGPL, bukan `MPVKit-GPL`), dipin ke versi eksak yang terverifikasi kompatibel dengan Xcode 16.4 & iOS 15.0.
- Seluruh kode di luar `Sources/Engine/` dilarang `import Libmpv` (dicek otomatis di `scripts/preflight.py`).
- Tidak ada rahasia/token di repositori (`GDRIVE_CLIENT_ID` diinjeksi lewat GitHub Secrets).

---

## 3. Arsitektur

```text
SwiftUI: Home, Browser, Settings      UIKit: PlayerVC, PhotoPagerVC
                     |                          |
        DriveAPIClient / TokenManager     PlayerEngine (protocol)
                     |                          |
                     |                    MPVEngine (Plan A)
                     |                          | mpv_stream_cb "drive://"
                     +------------------> DriveByteSource (URLSession, Range)
```

```text
Sources/
  App/        AppDelegate, SceneDelegate, OrientationLockManager
  Core/       Auth/, Drive/, Persistence/, Diagnostics/
  Streaming/  DriveByteSource
  Engine/     PlayerEngine, MPVEngine, MetalLayerView, MPVStreamBridge
  Features/   Home/, Browser/, Settings/, Player/, Photo/
Signing/      DriveStream.entitlements
scripts/      preflight.py
project.yml
.github/workflows/build-ipa.yml
```

```swift
protocol PlayerEngine: AnyObject {
    var onEvent: ((PlayerEvent) -> Void)? { get set }  // selalu dipanggil di main
    func load(_ item: MediaRef, startAt: Double, paused: Bool)
    func setPaused(_ paused: Bool)
    func seek(to seconds: Double, exact: Bool)
    func setSpeed(_ speed: Double)
    func setMuted(_ muted: Bool)
    func tracks() -> [MediaTrack]
    func select(_ track: MediaTrack?, kind: TrackKind)
    func addSubtitle(fileURL: URL)
    func setVideoEnabled(_ enabled: Bool)
    func setMemoryTrimmed(_ trimmed: Bool) // kecilkan demuxer cache saat background
    func setZoom(scale: Double, panX: Double, panY: Double)
    func setFill(_ fill: Bool)
    func shutdown()
}
```

---

## 4. Streaming: `DriveByteSource`

URL pemutaran: `drive://<accountId>/<fileId>`. Access token **tidak pernah** masuk ke opsi mpv.

**Aturan baca:**
- Ambil per HTTP `Range` 4 MiB, dengan prefetch maksimal 1 blok (berfungsi sekaligus sebagai backpressure).
- Simpan blok awal file dan blok indeks terakhir (maks. 2 blok tambahan) agar seek MKV instan.
- Setiap request mengambil access token terbaru dari `TokenManager`.
- Wajib HTTP `206` dengan `Content-Range` yang cocok. Body error tidak pernah diteruskan ke mpv.
- Retry dimulai dari offset byte terakhir yang sudah diserahkan.
- Sediakan metode `clearTransientCache()` untuk mengosongkan blok cache sementara saat masuk background / memory warning.

**Aturan callback `mpv_stream_cb`:**
- Dilarang memanggil API libmpv dari dalam callback (mencegah deadlock).
- `read` memblokir thread mpv memakai `NSCondition`. Short read diperbolehkan.
- `cancel` membangunkan `read` seketika dari thread lain dan membatalkan `URLSessionTask`.
- `read` mengembalikan `0` hanya jika `offset >= fileSize`. Kegagalan permanen mengembalikan `-1`.
- `seek` membatalkan blok yang tidak lagi relevan. `size` berasal dari metadata Drive.
- Delegate `URLSession` berjalan di `OperationQueue` sendiri (bukan main).
- `URLSession` di-`invalidateAndCancel()` saat stream ditutup.

**Redirect:** pertahankan header `Range`. Header `Authorization` hanya dikirim untuk host `*.googleapis.com`; perilaku redirect ke host lain dicatat di M0.5 sebelum diputuskan.

### 4.1 Penanganan Error

| Kondisi | Tindakan |
|---|---|
| `401` | Refresh paksa (single-flight), ulangi maks. 2 kali |
| `403 cannotDownloadAbusiveFile` | Ulangi dengan `acknowledgeAbuse=true`, khusus file itu saja. Jika tetap gagal, tampilkan penjelasan ke pengguna |
| `403` rate limit, `429`, `5xx` | Exponential backoff 1, 2, 4, 8 detik + jitter |
| `403 downloadQuotaExceeded` | Berhenti, tampilkan pesan kuota unduhan Google Drive terlampaui |
| `403` lain, `404` | Berhenti, tampilkan pesan akses ditolak / file tidak ditemukan |
| `416` | Muat ulang metadata (ukuran file berubah) |
| Jaringan putus | Tahan `read`, tampilkan *"Menunggu koneksi..."*, lanjut otomatis saat `NWPathMonitor` pulih |
| Gagal > 60 detik | Kembalikan `-1`, simpan posisi, tampilkan tombol *"Coba lagi"* |
| `invalid_grant` | Tandai akun *"Perlu login ulang"*, tanpa retry |

Permintaan pertama selalu tanpa `acknowledgeAbuse`. Parameter wajib: `alt=media&supportsAllDrives=true`.

---

## 5. Konfigurasi `MPVEngine`

Diset sebelum `mpv_initialize`:

| Opsi | Nilai |
|---|---|
| `wid` | pointer `CAMetalLayer` (`Int64`) |
| `vo` | `gpu-next` (cadangan berurutan: `gpu` → `libmpv` OpenGL ES jika tersedia → Plan B VLCKit) |
| `gpu-api` / `gpu-context` | `vulkan` / `moltenvk` |
| `hwdec` | `videotoolbox,videotoolbox-copy` |
| `profile` | `fast` |
| `config`, `ytdl`, `load-scripts` | `no` |
| `cache` | `yes` |
| `demuxer-max-bytes` | `64MiB` (diturunkan ke `8MiB` saat masuk background) |
| `demuxer-max-back-bytes` | `32MiB` (diturunkan ke `4MiB` saat masuk background) |
| `keep-open` | `yes` |
| `embeddedfonts` | `yes` |
| `sub-auto` | `no` |
| `slang` / `alang` | `id,ind,en,eng` / `jpn,ja` |

> [!NOTE]
> Memasang `hwdec=videotoolbox,videotoolbox-copy` memastikan jika jalur zero-copy ke MoltenVK gagal di chip A10, mpv turun ke `videotoolbox-copy` (tetap hardware decode), bukan langsung jatuh ke CPU software decode yang bikin HP panas. Nilai aktual `hwdec-current` selalu dipantau di HUD Diagnostik.

**Aturan thread:**
- Semua perintah mpv lewat satu serial queue dengan varian async. Nol panggilan mpv sinkron di main thread.
- Event loop (`mpv_wait_event`) di queue/thread terpisah.
- `mpv_terminate_destroy` tidak pernah dipanggil di main thread.
- `CAMetalLayer` dipertahankan (retain) selama instance mpv hidup.

**`CAMetalLayer`:**
- Subclass yang mengabaikan `drawableSize <= 1x1`.
- `contentsScale = UIScreen.main.nativeScale`; frame diperbarui di `layoutSubviews`.
- View video `isUserInteractionEnabled = false`.
- Rotasi saat playing dan saat pause wajib diuji di M0.5A.

**`loadfile`:** pada mpv 0.38+ urutan argumennya `["loadfile", url, "replace", "-1", "start=123.4"]`.

**Zoom/Fit:** `video-zoom = log2(skala)`, `video-pan-x/y`, mode Fill memakai `panscan=1`.

**Telemetri:** `hwdec-current`, `frame-drop-count`, `decoder-frame-drop-count`, `demuxer-cache-duration`.

---

## 6. Lifecycle, Background Trim, dan Jetsam Recovery

State: `idle`, `loading`, `ready`, `background`, `restoring`, `failed`. Simpan `userIntent` (`play`/`pause`) dan `generation` (naik setiap `load`; event generasi lama dibuang).

**Penyimpanan posisi & sesi aktif:**
- Hanya aktif setelah `file-loaded` **dan** `playback-restart` untuk generasi aktif.
- Beku saat `loading`, `restoring`, atau sedang scrubbing/seek.
- Tulis ke memori tiap 1 detik; flush atomik ke disk tiap 10 detik, saat pause, saat `willResignActive`, saat `didEnterBackground`, dan saat player ditutup.
- Simpan `ActivePlayerSession` (`accountId`, `fileId`, `parentFolderId`, `fileName`, `position`, `audioTrackPref`, `subTrackPref`, `orientationMode`, `isScreenLocked`, `updatedAt`) saat masuk background; hapus ketika user menutup player secara normal.
- Status "Sudah ditonton" hanya jika `position >= 90%` dari durasi valid (`end-file` saja tidak cukup).

**`willResignActive`:**
- Simpan posisi & `ActivePlayerSession`, pause, catat `userIntent`. Tidak ada reload.

**`didEnterBackground`:**
1. `beginBackgroundTask`.
2. Flush riwayat & `ActivePlayerSession` ke disk; ambil `screenshot-raw` (opsional, dengan batas waktu ketat).
3. **Kurangi memori (anti-jetsam untuk RAM 3 GB):**
   - Panggil `vid=no` secara async (jangan blokir main thread dengan semaphore).
   - Kecilkan `demuxer-max-bytes=8MiB` & `demuxer-max-back-bytes=4MiB`.
   - Kosongkan blok cache sementara `DriveByteSource.clearTransientCache()`.
   - Bersihkan cache memori foto & thumbnail (`ImageCache.removeAll()`).
4. Akhiri background task setelah balasan atau saat expiry.

Jika `load` masih berjalan saat masuk background, load tersebut wajib memakai `vid=no` sampai kembali ke foreground.

**`willEnterForeground` / `didBecomeActive` (App masih hidup):**
1. Kembalikan `demuxer-max-bytes=64MiB`, `demuxer-max-back-bytes=32MiB`, lalu `vid=auto` + seek exact ke posisi tersimpan.
2. Pulihkan play/pause sesuai `userIntent`.
3. Socket mati ditangani transparan oleh `DriveByteSource`; mpv tidak di-reload.
4. Jika dalam 8 detik tidak ada `playback-restart`: `loadfile` ulang dengan `start=<posisi>`.
5. Jika masih gagal: hancurkan & buat ulang mpv + layer sekali, lalu tampilkan tombol *"Coba lagi"* manual.

**Pemulihan Cold Start (jika iOS mematikan app / jetsam saat background):**
- Saat app diluncurkan kembali dan menemukan `ActivePlayerSession` yang valid (tidak ditutup normal oleh user):
  - Tampilkan banner/card menonjol di paling atas Beranda: **"Lanjutkan `<Nama Episode>` • `12:34`"** (1-tap langsung membuka player di detik terakhir beserta preferensi track & orientasi).
  - Tersedia opsi di Pengaturan: *"Otomatis buka ulang player saat kembali dari jetsam"* (default: banner 1-tap agar tetap terasa ringan & terkendali).

---

## 7. Audio

- **Default saat membuka video:** **Langsung bersuara (`mute = false`)** sesuai kebutuhan pemutar anime pribadi.
- `AVAudioSession`: `.playback`, mode `.moviePlayback`. Verifikasi nilai akhirnya di HUD karena audio output mpv juga bisa menyentuh audio session.
- Audio Interruption (telepon masuk, voice note WA): pause saat mulai; lanjut otomatis hanya jika `shouldResume` dan `userIntent == play`.
- `oldDeviceUnavailable` (earphone/Bluetooth dicabut): otomatis pause.
- `mediaServicesWereReset`: buat ulang engine di posisi tersimpan.
- Mute dikontrol via properti `mute` mpv. Tombol volume fisik memakai perilaku sistem.

---

## 8. Subtitle dan Track

- Menu Audio dan Subtitle diambil dari `track-list` mpv, termasuk opsi **"Mati"**.
- Pilihan track diingat **per folder** (dicocokkan berdasarkan kode bahasa + judul track, bukan nomor ID).
- **Subtitle eksternal:** cocokkan nama dasar file di folder yang sama (misal `Ep01.mkv` dengan `Ep01.ass`, `Ep01.id.srt`, `Ep01.vtt`), unduh ke `Caches/Subs/`, lalu muat lewat `sub-add`.
- **Font:** gunakan font tertanam di dalam MKV (`embeddedfonts=yes`). Untuk subtitle eksternal tanpa font tertanam, uji fallback lewat `sub-fonts-dir` + satu font bawaan yang bersih jika dibutuhkan.

---

## 9. UI, Gestur, Orientasi, dan Kunci Layar

**Tab Utama:**
1. **Beranda:** Lanjutkan Menonton (termasuk banner pemulihan cepat jika baru terkena jetsam).
2. **Jelajah:** Pemilih akun Drive, folder/subfolder, pencarian awalan kata, sort (Nama/Episode, Tanggal, Ukuran), daftar & grid.
3. **Pengaturan:** Kelola akun Google Drive, preferensi pemutar, bersihkan cache, dan Diagnostik.

**Overlay Player:**
- **Bar Atas:** Kembali, Judul file, Audio, Subtitle, Kecepatan (`0.5x – 2x`), Fit/Fill, Gembok (Kunci Layar).
- **Bar Bawah (terkunci dari gestur swipe samping/tutup):** Scrubber (area sentuh minimal 44 pt, bisa tap langsung di garis), Mute, Prev Episode, Next Episode, Rotate/Orientasi.

| Gestur | Aturan |
|---|---|
| Tap tunggal | Satu recognizer dengan penghitung sendiri; toggle HUD setelah jeda ~0,25 dtk |
| Tap beruntun kiri/kanan (35% sisi) | Skip ±10 dtk, akumulatif dalam jendela 0,65 dtk (`-20d`, `+30d`, dst.) |
| Tahan kanan (40% sisi kanan) ≥ 0,35 dtk | Percepat `2x` (+ haptic ringan + pill `2x ⏩`); lepas kembali ke kecepatan sebelumnya |
| Pinch 1–4x & pan saat zoom | Zoom mulus; double-tap tengah saat zoomed mereset ke 1x; subtitle diuji tetap terbaca |
| Scrubber (hit area ≥ 44 pt) | Kunci target sementara (anti-loncat balik); satu seek berjalan, simpan target terbaru; keyframe saat drag, exact saat lepas |

**Orientasi (`OrientationLockManager`):**
- Tiga mode: `free`, `landscape`, `pinned(side)`.
- Sisi landscape aktif dibaca dari `windowScene.interfaceOrientation`.
- Mask orientasi `AppDelegate` dan `UIViewController` dijamin tidak pernah beririsan kosong.
- Rotasi paksa:
  - iOS 15: `UIDevice.current.setValue(..., forKey: "orientation")` + `UIViewController.attemptRotationToDeviceOrientation()`.
  - iOS 16+ (di dalam `#available(iOS 16.0, *)`): `windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: ...))` + `setNeedsUpdateOfSupportedInterfaceOrientations()`.
- **Catatan Portrait Lock iOS:** Jika *Kunci Orientasi Potret* di Control Center aktif, mode `free` tetap mengikuti sistem (tidak berputar otomatis), sedangkan tombol **Rotate** (`landscape` / `pinned`) tetap memaksa & mengunci layar ke landscape sampai user mematikannya atau menutup player.
- Reset ke mode bebas hanya saat `isBeingDismissed`.

**Kunci Layar (Screen Lock):**
- Seluruh gestur player dipasang di `gestureSurface` (sibling dari `lockOverlay`), dan di-disable total saat terkunci.
- **Saat terkunci:** tap di mana saja pada layar hanya memunculkan 1 tombol gembok transparan selama **2–3 detik** lalu menghilang kembali.
- **Membuka kunci:** tekan dan tahan tombol gembok tersebut selama **0,7 detik** (dengan indikator progress melingkar / haptic).
- `preferredScreenEdgesDeferringSystemGestures = .all` dan status bar tersembunyi.
- Status terkunci & orientasi tetap bertahan setelah kembali dari background maupun saat ganti episode.

---

## 10. Akun dan Google Drive

**OAuth 2.0 (Multi-Akun):**
- Project Google Cloud terpisah khusus DriveStream, tipe **External**, status **In production** (agar refresh token tidak kedaluwarsa tiap 7 hari), OAuth Client tipe **iOS** untuk bundle ID `com.rafi.drivestream`.
- Scope hanya `https://www.googleapis.com/auth/drive.readonly`. Verifikasi scope yang benar-benar diberikan pada respons token.
- > [!IMPORTANT]
  > Karena `drive.readonly` termasuk *restricted scope* dan aplikasi pribadi ini tidak menjalani verifikasi publik Google, setiap kali login akan muncul layar peringatan **"Google belum memverifikasi aplikasi ini"**. Ini **100% normal** (batas hingga 100 pengguna) — cukup ketuk **Lanjutan → Buka DriveStream (tidak aman)**.
- Alur login: PKCE `S256` + `state`, `ASWebAuthenticationSession`, `access_type=offline`, `prompt=select_account consent`.
- `callbackURLScheme` = reversed client ID; redirect URI `<scheme>:/oauth2redirect`.
- Profil akun: `about.get?fields=user(displayName,emailAddress,permissionId,photoLink)`. ID akun = `permissionId`; inisial nama sebagai cadangan avatar.
- Respons refresh yang tidak mengembalikan `refresh_token` baru **tidak boleh** menimpa `refresh_token` lama.
- Penyimpanan token di Keychain dengan atribut `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`.

**Browser Google Drive:**
- Query daftar: `'<folderId>' in parents and trashed=false`; `orderBy=folder,name_natural`; paginasi `pageSize` + `nextPageToken`; aktifkan `supportsAllDrives=true` & `includeItemsFromAllDrives=true`.
- Pencarian memakai `name contains` (pencocokan awalan kata, bukan substring bebas — labeli jelas di UI sebagai *"Cari awalan nama..."*). Escape tanda kutip tunggal.
- Sort ukuran: `quotaBytesUsed` (jika pada file shared hasilnya tidak konsisten, fallback sort `size` di klien setelah halaman termuat).
- Shortcut Google Drive di-resolve otomatis ke target aslinya.
- Thumbnail: Google Drive sering tidak menyediakan thumbnail untuk file `.mkv`, dan `thumbnailLink` kadang memerlukan header `Authorization` serta berumur pendek (ambil ulang saat kedaluwarsa). Sediakan ikon cadangan bersih per jenis file (video/MKV, foto, folder).
- Prev/Next episode memakai daftar folder lengkap (seluruh halaman), difilter khusus file video sesuai urutan aktif.

---

## 11. Photo Viewer

- `UIPageViewController` + `UIScrollView` (zoom 1–4x, double-tap zoom/reset).
- Unduh ke file sementara, lalu downsample memakai ImageIO dengan sisi terpanjang **2048 px** (rasio 4:3 ≈ 12,6 MB bitmap).
- Opsi ImageIO: `kCGImageSourceCreateThumbnailFromImageAlways`, `kCGImageSourceCreateThumbnailWithTransform`, `kCGImageSourceShouldCacheImmediately`.
- Hidup maksimal 3 halaman sekaligus; decode maksimal 2 gambar paralel.
- Kunci cache: `fileId + modifiedTime`; batas memori 50 MB (langsung dibersihkan saat background/memory warning), disk 150 MB.
- GIF: frame pertama saja di MVP. Zoom > 2x agak lembut (diterima).

---

## 12. Data Lokal

- `WatchRecord`: `accountId`, `fileId`, `parentFolderId`, `fileName`, `position`, `duration`, `isWatched`, `lastPlayedAt`. Disimpan secara atomik (JSON) di `Application Support`.
- `ActivePlayerSession`: disimpan terpisah secara atomik di `Application Support` untuk pemulihan cold-start/jetsam.
- Thumbnail Lanjutkan Menonton: `Caches/ContinueThumbs/{fileId}.jpg` (boleh dibersihkan sistem; tampilkan placeholder jika hilang).

---

## 13. Diagnostik (Wajib Sejak M0)

- Log aplikasi berotasi ke file, bisa diekspor lewat share sheet. Token, query sensitif, dan header `Authorization` wajib disensor.
- Log internal mpv (`mpv_request_log_messages`) ditulis ke file yang sama.
- HUD Diagnostik (toggle di Pengaturan): `phys_footprint`, `os_proc_available_memory()`, thermal state, `vo` & `hwdec-current` aktif, `frame-drop-count`, durasi cache, dan jumlah request aktif.
- Penanda sesi: jika sesi sebelumnya tidak berakhir normal, tampilkan indikasi crash/jetsam di layar Diagnostik.

---

## 14. Build & CI/CD

> [!NOTE]
> Ukuran IPA dengan MPVKit diperkirakan sekitar **80–150 MB** (wajar untuk binary libmpv + FFmpeg + MoltenVK dan tidak bermasalah di TrollStore). Ukuran eksak dan output `otool -L` dicatat pada M0.

### `project.yml`

```yaml
name: DriveStream
options:
  deploymentTarget:
    iOS: "15.0"
packages:
  MPVKit:
    url: https://github.com/mpvkit/MPVKit.git
    exactVersion: "VERIFIED_RELEASE_TAG" # diisi tag eksak MPVKit yang teruji di M0 (Xcode 16.4, iOS 15.0+)
settings:
  base:
    SWIFT_VERSION: "5.0"
    ARCHS: "arm64"
    ONLY_ACTIVE_ARCH: NO
    TARGETED_DEVICE_FAMILY: "1"
    IPHONEOS_DEPLOYMENT_TARGET: "15.0"
    MARKETING_VERSION: "1.0.0"
    CURRENT_PROJECT_VERSION: "1"
    CODE_SIGN_STYLE: Manual
    CODE_SIGNING_REQUIRED: NO
    CODE_SIGNING_ALLOWED: NO
    CODE_SIGN_IDENTITY: ""
targets:
  DriveStream:
    type: application
    platform: iOS
    deploymentTarget: "15.0"
    scheme: {}
    sources: [Sources]
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: com.rafi.drivestream
    info:
      path: Generated/Info.plist
      properties:
        CFBundleDisplayName: DriveStream
        GDriveClientID: $(GDRIVE_CLIENT_ID)
        UILaunchScreen: {}
        UISupportedInterfaceOrientations:
          - UIInterfaceOrientationPortrait
          - UIInterfaceOrientationLandscapeLeft
          - UIInterfaceOrientationLandscapeRight
        UIApplicationSceneManifest:
          UIApplicationSupportsMultipleScenes: false
          UISceneConfigurations:
            UIWindowSceneSessionRoleApplication:
              - UISceneConfigurationName: Default
                UISceneDelegateClassName: $(PRODUCT_MODULE_NAME).SceneDelegate
    dependencies:
      - package: MPVKit
        product: MPVKit
```

*(Tidak ada blok `entitlements:` di `project.yml`; entitlements disematkan langsung lewat `ldid` saat packaging IPA.)*

### `Signing/DriveStream.entitlements`

Mengikuti pola yang sudah terbukti bekerja 100% untuk Keychain di TrollStore pada CalcPad:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>application-identifier</key>
	<string>A7X9K2M4P1.com.rafi.drivestream</string>
	<key>com.apple.developer.team-identifier</key>
	<string>A7X9K2M4P1</string>
	<key>keychain-access-groups</key>
	<array>
		<string>A7X9K2M4P1.com.rafi.drivestream</string>
	</array>
</dict>
</plist>
```

### `.github/workflows/build-ipa.yml`

Pola hemat antrean (sama seperti CalcPad):
- **Job `preflight` (Linux `ubuntu-latest`)**: jalan di setiap push & PR, menjalankan `python3 scripts/preflight.py` (cek kompatibilitas API iOS 15.0 di luar `#available`, larangan `import Libmpv` di luar `Sources/Engine/`, validasi `project.yml` & `Signing/DriveStream.entitlements`).
- **Job `build` (macOS `macos-15`)**: **hanya** jalan saat `workflow_dispatch` atau push tag `v*`, memakai `concurrency` (`cancel-in-progress: true`).
- **Pemilihan Xcode dengan cadangan:** `Xcode_16.4.app` → `Xcode_16*.app` terbaru → `Xcode_26*.app` → `Xcode.app`.
- **Cache SPM (`actions/cache`)**: menyimpan `SourcePackages` agar binary MPVKit tidak diunduh ulang tiap build.
- **Verifikasi `ldid -e` wajib lulus:** build digagalkan jika `application-identifier`, `com.apple.developer.team-identifier`, atau `keychain-access-groups` tidak tersemat di binary akhir.

---

## 15. Scope

- **MVP:** multi-akun Google Drive; browse, search awalan kata, sort; photo viewer; streaming MKV/MP4 via mpv; subtitle tertanam (ASS/SSA/PGS) & eksternal (ASS/SRT/VTT); switch audio/subtitle; resume, background recovery & cold-start jetsam recovery; Lanjutkan Menonton; orientasi & kunci layar; gestur (double-tap ±10d, tahan kanan 2x, pinch zoom, anti-geser panel bawah); prev/next episode.
- **Phase 2:** swipe brightness/volume, PiP, skip intro, offset & gaya subtitle, countdown episode berikutnya, pin folder, Shared with me, unduhan sementara, GIF animasi.

---

## 16. Milestone dan Exit Criteria

Milestone berikutnya tidak dimulai sebelum exit criteria terpenuhi.

### M0: Fondasi
Isi: setup repo `D:\drivestream.ios`, `project.yml`, `scripts/preflight.py`, CI/CD hemat antrean, logger, HUD memori/thermal, tes Keychain persist, MPVKit ter-link (`mpv_create` + tampilkan versi mpv & opsi renderer tersedia).
Lulus jika:
- [ ] Preflight Linux & build macOS hijau (Xcode 16.4 atau fallback).
- [ ] Verifikasi `ldid -e` lulus untuk semua 3 key entitlements.
- [ ] IPA terpasang via TrollStore dan terbuka tanpa crash di iPhone 7 Plus (iOS 15.8.8).
- [ ] Item Keychain bertahan setelah force quit dan restart perangkat.
- [ ] Ukuran IPA dan hasil `otool -L` tercatat.
- [ ] Log bisa diekspor via share sheet.

### M0.5: Spike Engine
File uji (dari koleksi sendiri):
- **F1:** 1080p H.264 8-bit MKV, ASS dengan typesetting berat dan font tertanam
- **F2:** 1080p H.264 10-bit (Hi10P) *(catatan: tidak ada hardware decoder di iPhone mana pun — 720p mungkin lancar, 1080p bisa berat di A10)*
- **F3:** 1080p HEVC 10-bit
- **F4:** MKV dengan PGS dan 2+ track audio
- **F5:** File > 2 GB

**0.5A — File lokal (impor lewat Files):**
- [ ] F1: font dan posisi subtitle sesuai referensi PC (bandingkan screenshot).
- [ ] F1, F3, F4: drop frame < 1% selama 10 menit; catat `vo` dan `hwdec-current` aktif.
- [ ] F2: ukur drop frame & thermal state selama 10 menit (catatan ekspektasi Hi10P di A10).
- [ ] Rotasi 30 kali (saat playing dan saat pause) tanpa layar hitam atau crash.
- [ ] Ganti audio/subtitle 20 kali tanpa crash.

**0.5B — Drive lewat `DriveByteSource`** *(access token ditempel manual untuk spike)*:
- [ ] F5: mulai putar ≤ 5 dtk di Wi-Fi memadai; 20 seek cepat tanpa error atau hang.
- [ ] Token sengaja dirusak: pulih otomatis setelah token baru tersedia, tanpa reload.
- [ ] Wi-Fi mati 30 dtk lalu hidup kembali: lanjut otomatis.
- [ ] Background 15 menit (buka WhatsApp) & layar mati 15 menit, masing-masing 3 kali:
  - Jika app masih hidup: lanjut ≤ 5 dtk, selisih posisi ≤ 2 dtk, 0 crash.
  - Jika app dimatikan iOS (jetsam): 0 crash log, posisi tersimpan akurat (selisih ≤ 2 dtk), dan bisa lanjut ≤ 10 dtk sejak app dibuka kembali.
- [ ] Putar 30 menit: puncak `phys_footprint` ≤ 350 MB (angka awal, boleh dikalibrasi), kenaikan menit 10→30 ≤ 30 MB, tanpa jetsam saat aktif.
- [ ] Tutup dan buka player 20 kali: memori kembali mendekati baseline.

**Tabel Keputusan M0.5:**

| Hasil | Tindakan |
|---|---|
| Semua lulus | Kunci Plan A (`MPVEngine`) |
| `vo=gpu-next` bermasalah di A10 | Uji `vo=gpu`, lalu `vo=libmpv` (OpenGL ES) jika tersedia; ukur ulang |
| Masih bermasalah setelah 2 putaran perbaikan | Spike VLCKit 4.0 (Plan B) dengan tes yang sama |
| Hanya F2 (Hi10P 1080p) berat karena CPU decode | Tetap lanjut Plan A; jangan ganti engine demi Hi10P 1080p |

### M1: Akun (Multi-Akun OAuth)
- [ ] 2 akun Google login sukses (termasuk melewati layar *"Google belum memverifikasi aplikasi ini"*), bertahan setelah force quit & restart.
- [ ] 10 request paralel dengan token kedaluwarsa hanya memicu 1 refresh (single-flight).
- [ ] Akses dicabut dari pengaturan akun Google: tampil *"Perlu login ulang"*.

### M2: Browser dan Photo Viewer
- [ ] Folder > 1000 item termuat lengkap, urutan episode natural benar, ikon cadangan MKV rapi.
- [ ] Geser 100 foto: tanpa jetsam, puncak memori ≤ 250 MB.
- [ ] Orientasi EXIF benar.

### M3: Player Lengkap
- [ ] Semua gestur (tap, double-tap ±10d, tahan kanan 2x, pinch zoom, scrubber anti-geser panel bawah) lulus 20 percobaan tanpa salah picu.
- [ ] Tidak ada loncatan balik pada bulatan scrubber.
- [ ] Prev/Next episode dan subtitle eksternal bekerja.

### M4: Recovery, Audio, dan Kunci Layar
- [ ] Ulangi tes background/jaringan/jetsam M0.5B lewat UI final.
- [ ] Telepon masuk, voice note WA, cabut earphone: sesuai §7.
- [ ] Terkunci + diputar dan disentuh 2 menit: 0 gestur tembus, 0 rotasi; tap memunculkan gembok 2–3 dtk, tahan 0,7 dtk membuka kunci.
- [ ] Posisi tersimpan tidak pernah menjadi `0` setelah 20 kali recovery.

### M5: Lanjutkan Menonton dan Polish
- [ ] Preferensi track audio/subtitle per folder diterapkan otomatis.
- [ ] Setiap baris tabel error §4.1 punya pesan/perilaku teruji.

### M6: Rilis v1.0.0
- [ ] Maraton > 65 menit melewati masa kedaluwarsa access token.
- [ ] 7 hari pemakaian harian tanpa crash berulang.

---

## 17. Risiko

| Risiko | Mitigasi |
|---|---|
| MPVKit jarang dirawat; dukungan Metal berupa patch | Pin versi eksak, simpan salinan binary & checksum |
| Binary rilis MPVKit gagal di-link Xcode 16.4 | Diuji sejak M0; mundur ke tag sebelumnya jika gagal |
| MoltenVK / `gpu-next` bermasalah di GPU A10 | Rantai cadangan: `gpu-next` → `gpu` → `libmpv` OpenGL ES → Plan B VLCKit; `hwdec=videotoolbox,videotoolbox-copy` |
| Software decode Hi10P 1080p berat di A10 | Ekspektasi jelas di M0.5A F2 (720p mungkin lancar, 1080p konversi jika perlu) |
| Jetsam di iPhone 7 Plus (RAM 3 GB) saat background | Trim memori di `didEnterBackground` + pemulihan 1-tap `ActivePlayerSession` saat cold start |
| Metal crash di background / rotasi | §5, §6, uji rotasi & background ketat di M0.5 |
| `mpv_stream_cb` ditandai belum stabil | Terisolasi penuh di `MPVStreamBridge`; versi dipin |
| Lisensi LGPL | Pemakaian pribadi. Tinjau kewajiban LGPL sebelum membagikan IPA ke publik |
