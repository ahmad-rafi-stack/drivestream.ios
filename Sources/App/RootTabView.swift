import SwiftUI

struct RootTabView: View {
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

            SettingsView()
                .tabItem {
                    Image(systemName: "gearshape.fill")
                    Text("Pengaturan")
                }
        }
    }
}
