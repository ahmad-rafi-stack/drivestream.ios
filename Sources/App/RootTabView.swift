import SwiftUI

struct RootTabView: View {
    var body: some View {
        TabView {
            AccountsView()
                .tabItem {
                    Image(systemName: "person.crop.circle.badge.checkmark")
                    Text("Akun")
                }

            SpikeLabView()
                .tabItem {
                    Image(systemName: "play.rectangle.fill")
                    Text("M0.5 Spike")
                }

            DiagnosticsDashboardView()
                .tabItem {
                    Image(systemName: "waveform.path.ecg")
                    Text("Diagnostik")
                }
        }
    }
}
