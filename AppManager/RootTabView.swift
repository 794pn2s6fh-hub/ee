import SwiftUI

struct RootTabView: View {
    @ObservedObject var pairing: PairingStore
    @ObservedObject var inventory: AppInventoryStore
    @ObservedObject var account: AppleAccountStore

    @StateObject private var exportCoordinator = AppExportCoordinator()
    @StateObject private var downgradeArtifacts = DowngradeArtifactStore()
    @Environment(\.scenePhase) private var scenePhase
    @State private var connectionReady = false
    @State private var selectedTab = 0

    var body: some View {
        TabView(selection: $selectedTab) {
            AppsView(
                pairing: pairing,
                inventory: inventory,
                connectionReady: connectionReady,
                exportCoordinator: exportCoordinator
            )
            .tabItem {
                Label {
                    Text("Apps")
                } icon: {
                    Image("AppsTabIcon")
                        .renderingMode(.template)
                }
            }
            .tag(0)

            DowngradeView(pairing: pairing, inventory: inventory, account: account, artifacts: downgradeArtifacts)
                .tabItem {
                    Label("Downgrade", systemImage: "arrow.down.app.fill")
                }
                .tag(1)

            SettingsView(pairing: pairing, account: account, artifacts: downgradeArtifacts)
                .tabItem {
                    Label("Settings", systemImage: "gearshape")
                }
                .tag(2)
        }
        .onAppear {
            // Clean stale IPA data from the previous app session on launch.
            downgradeArtifacts.cleanTemporaryIPAsIfNeeded(force: true)
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                downgradeArtifacts.cleanTemporaryIPAsIfNeeded(force: true)
            case .background:
                downgradeArtifacts.cleanTemporaryIPAsIfNeeded()
            default:
                break
            }
        }
        .task {
            await monitorConnection()
        }
    }

    @MainActor
    private func monitorConnection() async {
        while !Task.isCancelled {
            pairing.refresh()

            let isReady = pairing.hasValidPairing && NetworkStatus.loopbackVPNUp()
            if connectionReady != isReady {
                connectionReady = isReady
            }

            if isReady {
                if !inventory.hasScannedForCurrentPairing {
                    await inventory.scan(pairingPath: pairing.pairingFilePath)
                }
            } else {
                inventory.reset()
            }

            do {
                try await Task.sleep(for: .seconds(1))
            } catch {
                break
            }
        }
    }
}
