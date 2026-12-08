import SwiftUI

struct RootTabView: View {
    var body: some View {
        TabView {
            DriveBrowserView()
                .tabItem {
                    Image(systemName: "folder.fill")
                    Text("Jelajah")
                }

            AccountsView()
                .tabItem {
                    Image(systemName: "person.crop.circle.badge.checkmark")
                    Text("Akun")
                }

            DiagnosticsDashboardView()
                .tabItem {
                    Image(systemName: "waveform.path.ecg")
                    Text("Diagnostik")
                }
        }
    }
}
