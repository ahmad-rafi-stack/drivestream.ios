import SwiftUI

struct RootTabView: View {
    @ObservedObject private var downloadManager = OfflineDownloadManager.shared

    var body: some View {
        TabView {
            HomeView()
                .tabItem {
                    Image(systemName: "house.fill")
                    Text("Beranda")
                }

            DriveBrowserView()
                .tabItem {
                    Image(systemName: "folder.fill")
                    Text("Jelajah")
                }

            DownloadsView()
                .tabItem {
                    Image(systemName: "arrow.down.circle.fill")
                    Text("Unduhan")
                }
                .badge(downloadManager.activeDownloadCount)

            SettingsView()
                .tabItem {
                    Image(systemName: "gearshape.fill")
                    Text("Pengaturan")
                }
        }
    }
}
