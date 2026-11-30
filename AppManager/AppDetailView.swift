import SwiftUI
import UIKit
import AirliftFFI

struct AppDetailView: View {
    let app: InstalledApp
    // These stores are intentionally held as references, not observed here.
    // The one-second connection monitor and inventory icon/cache updates must
    // not invalidate the native navigation-bar Menu while it is presented.
    let inventory: AppInventoryStore
    let pairing: PairingStore
    let exportCoordinator: AppExportCoordinator
    @Environment(\.dismiss) private var dismiss
    @AppStorage("showAppGroups") private var showAppGroups = true

    @State private var exportPickerURL: URL?
    @State private var showExportPicker = false
    @State private var exportError: String?
    @State private var deleteError: String?
    @State private var isDeleting = false

    // Export .app remains fully implemented, but is temporarily hidden from the menu.
    private let showExportAction = false

    private var iconData: Data? {
        inventory.iconDataByBundleID[app.bundleID]
    }

    var body: some View {
        List {
            Section {
                if let installedAt = app.installedAt {
                    infoRow("Installed", value: installedAt.formatted(date: .abbreviated, time: .shortened))
                }
                infoRow("Bundle ID", value: app.bundleID)
                optionalInfoRow("Version", value: app.version)
                optionalInfoRow("Minimum iOS", value: app.minimumOSVersion)
                optionalInfoRow("Data Path", value: app.dataPath)
                infoRow("Bundle Path", value: app.bundlePath)
                optionalInfoRow("Owner", value: app.owner)
                optionalInfoRow("Group", value: app.group)
            } header: {
                HeaderLabel("Info", symbol: "info.circle")
            }

            if showAppGroups && !app.appGroups.isEmpty {
                Section {
                    ForEach(app.appGroups) { group in
                        Text(group.groupID)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .contextMenu {
                                Menu {
                                    Button("Bundle ID") {
                                        UIPasteboard.general.string = group.groupID
                                    }
                                    Button("Path") {
                                        UIPasteboard.general.string = group.path
                                    }
                                } label: {
                                    Label("Copy", systemImage: "doc.on.doc")
                                        .foregroundStyle(.primary)
                                }
                                .tint(Color(uiColor: .label))
                            }
                    }
                } header: {
                    HeaderLabel("Shared Groups", symbol: "person.2")
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(app.displayName)
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                AppDetailActionsMenu(
                    bundleID: app.bundleID,
                    displayName: app.displayName,
                    canExportAppBundle: app.canExportAppBundle,
                    canRemove: app.bundleID != "com.apple.AppStore" && Self.canRemoveInstalledApp(at: app.bundlePath),
                    showExportAction: showExportAction,
                    exportProgress: exportCoordinator.progress(for: app.id),
                    isDeleting: isDeleting,
                    onCopyIcon: copyIcon,
                    onExport: exportAppBundle,
                    onRemove: deleteInstalledApp
                )
                .equatable()
            }
        }
        .onAppear {
            presentCompletedExportIfAvailable()
            presentExportErrorIfAvailable()
        }
        // Observe export changes in an isolated child view. The coordinator
        // publishes progress repeatedly; observing it from this screen used
        // to invalidate the navigation toolbar and make every native Menu row
        // flash while it was open.
        .background {
            AppExportResultObserver(
                coordinator: exportCoordinator,
                appID: app.id,
                onCompleted: { url in
                    guard !showExportPicker else { return }
                    exportPickerURL = url
                    showExportPicker = true
                },
                onFailed: { message in
                    guard exportError == nil, !showExportPicker else { return }
                    exportError = message
                    exportCoordinator.consumeError(for: app.id)
                }
            )
        }
        .sheet(isPresented: $showExportPicker, onDismiss: {
            exportPickerURL = nil
            exportCoordinator.consumeResult(for: app.id)
        }) {
            if let exportPickerURL {
                AppFolderExportPicker(url: exportPickerURL)
                    .ignoresSafeArea()
            }
        }
        .onChange(of: exportError) { _, message in
            guard let message else { return }
            presentDetailAlert(title: "Export .app", message: message)
        }
        .onChange(of: deleteError) { _, message in
            guard let message else { return }
            presentDetailAlert(title: "Remove App", message: message)
        }
    }

    private func presentDetailAlert(title: String, message: String) {
        AppManagerAlertPresenter.presentOK(title: title, message: message) {
            exportError = nil
            deleteError = nil
        }
    }

    @ViewBuilder
    private func optionalInfoRow(_ title: String, value: String?) -> some View {
        if let value {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && trimmed != "—" {
                infoRow(title, value: trimmed)
            }
        }
    }

    private func infoRow(_ title: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(title)
                .foregroundStyle(.primary)
            Spacer(minLength: 8)
            Text(value)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .contentShape(Rectangle())
        .contextMenu {
            Button {
                copy(value)
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
                    .foregroundStyle(.primary)
            }
            .tint(Color(uiColor: .label))
        }
    }

    private func copy(_ value: String) {
        UIPasteboard.general.string = value
    }

    private func copyIcon() {
        guard let iconData, let image = UIImage(data: iconData) else { return }
        UIPasteboard.general.image = image
    }

    private static func canRemoveInstalledApp(at bundlePath: String) -> Bool {
        let normalizedPath = bundlePath.hasPrefix("/private/")
            ? String(bundlePath.dropFirst("/private".count))
            : bundlePath
        // /Applications contains system/preinstalled bundles. Removal is only
        // exposed for user-installed bundles in the mobile container root.
        return normalizedPath.hasPrefix("/var/containers/Bundle/Application/")
    }

    private func deleteInstalledApp() {
        guard !isDeleting else { return }
        isDeleting = true
        let pairingPath = pairing.pairingFilePath
        let bundleID = app.bundleID

        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) {
                var errorPointer: UnsafeMutablePointer<CChar>?
                let status = pairingPath.withCString { pairingCString in
                    bundleID.withCString { bundleCString in
                        al_uninstall_app(pairingCString, bundleCString, nil, nil, &errorPointer)
                    }
                }
                let message = errorPointer.map { String(cString: $0) }
                if let errorPointer { al_string_free(errorPointer) }
                return (status, message)
            }.value

            isDeleting = false
            if result.0 == 0 {
                inventory.removeFromInventory(bundleID: bundleID)
                dismiss()
                Task { @MainActor in
                    await inventory.scan(pairingPath: pairingPath)
                }
            } else {
                deleteError = result.1 ?? "MobileInstallation Proxy could not uninstall this application (code \(result.0))."
            }
        }
    }

    private func exportAppBundle() {
        guard app.canExportAppBundle else { return }
        exportCoordinator.enqueue(app: app, pairingPath: pairing.pairingFilePath)
    }

    private func presentCompletedExportIfAvailable() {
        guard !showExportPicker, let url = exportCoordinator.completedURL(for: app.id) else { return }
        exportPickerURL = url
        showExportPicker = true
    }

    private func presentExportErrorIfAvailable() {
        guard exportError == nil, !showExportPicker,
              let message = exportCoordinator.error(for: app.id) else { return }
        exportError = message
        exportCoordinator.consumeError(for: app.id)
    }
}

private struct AppExportResultObserver: View {
    @ObservedObject var coordinator: AppExportCoordinator
    let appID: String
    let onCompleted: (URL) -> Void
    let onFailed: (String) -> Void

    var body: some View {
        Color.clear
            .onChange(of: coordinator.completedURL(for: appID)) { _, url in
                if let url { onCompleted(url) }
            }
            .onChange(of: coordinator.error(for: appID)) { _, message in
                if let message { onFailed(message) }
            }
            .accessibilityHidden(true)
    }
}

private struct AppFolderExportPicker: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
        picker.shouldShowFileExtensions = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator: NSObject, UIDocumentPickerDelegate {}
}


/// Keeps the native Menu subtree stable while inventory/export publishers update
/// the detail screen. This prevents menu rows from flashing during background work.
private struct AppDetailActionsMenu: View, Equatable {
    let bundleID: String
    let displayName: String
    let canExportAppBundle: Bool
    let canRemove: Bool
    let showExportAction: Bool
    let exportProgress: Int?
    let isDeleting: Bool
    let onCopyIcon: () -> Void
    let onExport: () -> Void
    let onRemove: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.bundleID == rhs.bundleID &&
        lhs.displayName == rhs.displayName &&
        lhs.canExportAppBundle == rhs.canExportAppBundle &&
        lhs.canRemove == rhs.canRemove &&
        lhs.showExportAction == rhs.showExportAction &&
        (!lhs.showExportAction || lhs.exportProgress == rhs.exportProgress) &&
        lhs.isDeleting == rhs.isDeleting
    }

    var body: some View {
        Menu {
            Menu {
                Button("Bundle ID") {
                    UIPasteboard.general.string = bundleID
                }
                Button("Name") {
                    UIPasteboard.general.string = displayName
                }
                Button("Icon", action: onCopyIcon)
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
            }

            Button {
                _ = LSApplicationWorkspace().openApplication(withBundleID: bundleID)
            } label: {
                Label("Open", systemImage: "arrow.up.forward.app")
            }

            if showExportAction && canExportAppBundle {
                Divider()
                Button(action: onExport) {
                    if let exportProgress {
                        Text("\(exportProgress)%")
                            .foregroundStyle(.primary)
                    } else {
                        Label("Export .app", systemImage: "archivebox")
                    }
                }
                .menuActionDismissBehavior(.disabled)
            }

            if canRemove {
                Button(role: .destructive, action: onRemove) {
                    Label {
                        Text("Remove")
                    } icon: {
                        Image(systemName: "trash")
                    }
                    .foregroundStyle(.red)
                }
                .tint(.red)
                .disabled(isDeleting)
            }
        } label: {
            Image(systemName: "ellipsis")
                .foregroundStyle(.primary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .tint(Color(uiColor: .label))
        .accessibilityLabel("More")
    }
}
