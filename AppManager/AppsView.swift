import SwiftUI
import Foundation
import UIKit

struct AppsView: View {
    @ObservedObject var pairing: PairingStore
    @ObservedObject var inventory: AppInventoryStore
    let connectionReady: Bool
    let exportCoordinator: AppExportCoordinator

    @State private var searchText = ""

    private var filteredApps: [InstalledApp] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return inventory.apps }
        return inventory.apps.filter {
            $0.displayName.localizedCaseInsensitiveContains(query)
                || $0.bundleID.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        NavigationStack {
            if connectionReady {
                connectedContent
            } else {
                noConnectionContent
                    .navigationTitle("Applications")
                    .navigationBarTitleDisplayMode(.large)
            }
        }
    }

    private var noConnectionContent: some View {
        VStack(spacing: 8) {
            Spacer()
            Text("No Apps Found")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.primary)
            Text("Ensure you have imported Pairing File and turned LocalDevVPN on.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var connectedContent: some View {
        List {
            Section {
                if inventory.isLoading {
                    VStack(alignment: .leading) {
                        HStack {
                            ProgressView()
                                .offset(y: 0.5)
                                .tint(.secondary)
                            Text("Loading Applications…")
                                .fontWeight(.medium)
                                .foregroundStyle(.primary)
                        }
                        Text("This should only take a few seconds. Ensure you have a valid Pairing File and LocalDevVPN on.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } else if let scanError = inventory.scanError {
                    ContentUnavailableView(
                        "Unable to Load Apps",
                        systemImage: "exclamationmark.triangle",
                        description: Text(scanError)
                    )
                } else if inventory.apps.isEmpty {
                    ContentUnavailableView(
                        "No Apps Found",
                        systemImage: "app.dashed",
                        description: Text("InstallationProxy did not return any application bundles.")
                    )
                } else if !filteredApps.isEmpty {
                    ForEach(filteredApps) { app in
                        NavigationLink {
                            AppDetailView(
                                app: app,
                                inventory: inventory,
                                pairing: pairing,
                                exportCoordinator: exportCoordinator
                            )
                        } label: {
                            appRow(app)
                        }
                    }
                }
                // No empty-search placeholder: an unmatched query leaves this section blank.
            }
        }
        .listStyle(.insetGrouped)
        .searchable(
            text: $searchText,
            placement: .navigationBarDrawer(displayMode: .always),
            prompt: "Search"
        )
        .refreshable {
            guard connectionReady else { return }
            await inventory.scan(pairingPath: pairing.pairingFilePath)
        }
        .navigationTitle("Applications")
        .navigationBarTitleDisplayMode(.large)
    }

    private func appRow(_ app: InstalledApp) -> some View {
        HStack(spacing: 12) {
            InstalledAppIcon(data: inventory.iconDataByBundleID[app.bundleID])
                .frame(width: 42, height: 42)

            VStack(alignment: .leading, spacing: 3) {
                Text(app.displayName)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(app.bundleID)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }
}

private struct InstalledAppIcon: View {
    let data: Data?

    var body: some View {
        Group {
            if let data, let image = UIImage(data: data) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color(uiColor: .tertiarySystemFill))
                    .overlay {
                        Image(systemName: "app.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(.secondary)
                    }
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}
