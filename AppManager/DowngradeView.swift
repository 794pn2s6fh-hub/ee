import SwiftUI
import Combine
import UIKit
import SafariServices
import Telegraph

struct DowngradeView: View {
    @ObservedObject var pairing: PairingStore
    @ObservedObject var inventory: AppInventoryStore
    @ObservedObject var account: AppleAccountStore
    @ObservedObject var artifacts: DowngradeArtifactStore

    @StateObject private var downgradeFlow = AppStoreDowngradeFlow()
    @State private var storeURL = ""

    // This list comes exclusively from the shared InstallationProxy inventory.
    // ProfileValidated is the same sideload marker used by StikDebug.
    private var appStoreApps: [InstalledApp] {
        inventory.apps.filter {
            $0.bundlePath.hasPrefix("/var/containers/Bundle/Application/")
                && !$0.bundleID.hasPrefix("com.apple")
                && !$0.isSideloaded
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    TextField("URL", text: $storeURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Button {
                        Task {
                            await downgradeFlow.beginDowngrade(urlString: storeURL, account: account, artifacts: artifacts)
                        }
                    } label: {
                        Text(downgradeFlow.isProcessing ? "Processing…" : "Downgrade Application")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .disabled(downgradeFlow.isProcessing || !account.isSignedIn)
                } header: {
                    HeaderLabel("Downgrade App", symbol: "arrow.down.app")
                } footer: {
                    Text("This might take a while. Signing in is required to start downgrading.")
                }

                if pairing.hasValidPairing {
                    Section {
                        ForEach(appStoreApps) { app in
                            Button(app.displayName) {
                                Task { await resolveAppStoreURL(for: app) }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    } header: {
                        HeaderLabel("Apps", symbol: "app")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Downgrade")
            .navigationBarTitleDisplayMode(.large)
            .onChange(of: downgradeFlow.errorMessage) { _, message in
                guard let message else { return }
                let failed = downgradeFlow.isDowngradeFailure
                AppManagerAlertPresenter.presentOK(
                    title: failed ? "Failed to Downgrade app!" : "Downgrade",
                    message: failed ? "Check the logs and try Refreshing Login." : message
                ) {
                    downgradeFlow.dismissError()
                }
            }
        }
    }

    private func resolveAppStoreURL(for app: InstalledApp) async {
        do {
            // Resolve the App Store product using Apple's public iTunes lookup
            // endpoint. This is a normal HTTPS lookup; no Airlift file reads or
            // remote iTunesMetadata.plist access are involved.
            var components = URLComponents(string: "https://itunes.apple.com/lookup")!
            components.queryItems = [URLQueryItem(name: "bundleId", value: app.bundleID)]
            guard let lookupURL = components.url else {
                throw NSError(domain: "AppManager.AppStoreLookup", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not create the App Store lookup URL."])
            }

            let (data, response) = try await URLSession.shared.data(from: lookupURL)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw NSError(domain: "AppManager.AppStoreLookup", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "App Store lookup returned HTTP \(http.statusCode)."] )
            }

            let lookupPayload = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            var results = lookupPayload?["results"] as? [[String: Any]] ?? []

            // Some storefront responses do not resolve bundleId lookups. Fall back
            // to the Search API, but still require an exact bundle-ID match.
            if !results.contains(where: {
                ($0["bundleId"] as? String)?.caseInsensitiveCompare(app.bundleID) == .orderedSame
            }) {
                var searchComponents = URLComponents(string: "https://itunes.apple.com/search")!
                searchComponents.queryItems = [
                    URLQueryItem(name: "term", value: app.bundleID),
                    URLQueryItem(name: "entity", value: "software"),
                    URLQueryItem(name: "limit", value: "200")
                ]
                if let searchURL = searchComponents.url {
                    let (searchData, searchResponse) = try await URLSession.shared.data(from: searchURL)
                    if let http = searchResponse as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                        throw NSError(domain: "AppManager.AppStoreLookup", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "App Store search returned HTTP \(http.statusCode)."] )
                    }
                    let searchPayload = try JSONSerialization.jsonObject(with: searchData) as? [String: Any]
                    results = searchPayload?["results"] as? [[String: Any]] ?? []
                }
            }

            let match = results.first {
                ($0["bundleId"] as? String)?.caseInsensitiveCompare(app.bundleID) == .orderedSame
            }
            let rawTrackID = match?["trackId"]
            let trackID: String? = {
                if let value = rawTrackID as? String { return value }
                if let value = rawTrackID as? NSNumber { return value.stringValue }
                return nil
            }()
            guard let trackID, !trackID.isEmpty, trackID.allSatisfy(\.isNumber) else {
                throw NSError(domain: "AppManager.AppStoreLookup", code: 2, userInfo: [NSLocalizedDescriptionKey: "No App Store listing was found for \(app.displayName)."])
            }

            storeURL = "https://apps.apple.com/app/id\(trackID)"
        } catch {
            downgradeFlow.presentLookupError(error)
        }
    }
}

@MainActor
private final class AppStoreDowngradeFlow: ObservableObject {
    @Published private(set) var isProcessing = false
    @Published var errorMessage: String?
    @Published private(set) var isDowngradeFailure = false
    private var localServer: Server?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    func beginDowngrade(urlString: String, account: AppleAccountStore, artifacts: DowngradeArtifactStore) async {
        guard !isProcessing else { return }
        guard account.isSignedIn else {
            errorMessage = "Sign in to your Apple Account in Settings before downgrading applications."
            return
        }
        guard let appID = Self.appStoreID(from: urlString) else {
            errorMessage = "Enter a valid App Store URL containing an application ID (id followed by digits)."
            return
        }

        isProcessing = true
        errorMessage = nil
        isDowngradeFailure = false

        do {
            let versionIDs = try await account.fetchAppStoreVersionIDs(appID: appID)
            presentVersionSourcePicker(appID: appID, versionIDs: versionIDs, account: account, artifacts: artifacts)
        } catch {
            failDowngrade(error)
        }
    }

    func presentLookupError(_ error: Error) {
        print("[*] App Store lookup failed: \(error.localizedDescription)")
        errorMessage = error.localizedDescription
        isDowngradeFailure = false
    }

    func dismissError() {
        errorMessage = nil
        isDowngradeFailure = false
    }

    private func failDowngrade(_ error: Error) {
        let details = error.localizedDescription
        print("[*] Downgrade failed: \(details)")
        errorMessage = details
        isDowngradeFailure = true
        isProcessing = false
    }

    private func presentVersionSourcePicker(
        appID: String,
        versionIDs: [String],
        account: AppleAccountStore,
        artifacts: DowngradeArtifactStore
    ) {
        let alert = UIAlertController(
            title: "Version Source",
            message: "Choose where to get the available version list.",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Manual", style: .default) { [weak self] _ in
            DispatchQueue.main.async {
                self?.presentManualVersionPicker(appID: appID, versionIDs: versionIDs, account: account, artifacts: artifacts)
            }
        })
        alert.addAction(UIAlertAction(title: "Server", style: .default) { [weak self] _ in
            Task { @MainActor in
                await self?.loadServerVersions(appID: appID, account: account, artifacts: artifacts)
            }
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            self?.isProcessing = false
        })
        present(alert)
    }

    private func presentManualVersionPicker(
        appID: String,
        versionIDs: [String],
        account: AppleAccountStore,
        artifacts: DowngradeArtifactStore
    ) {
        let alert = UIAlertController(
            title: "Select Version",
            message: "Choose an App Store version identifier.",
            preferredStyle: .alert
        )
        for versionID in versionIDs {
            alert.addAction(UIAlertAction(title: versionID, style: .default) { [weak self] _ in
                Task { @MainActor in
                    await self?.downloadVersion(appID: appID, versionID: versionID, account: account, artifacts: artifacts)
                }
            })
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            self?.isProcessing = false
        })
        present(alert)
    }

    private func loadServerVersions(appID: String, account: AppleAccountStore, artifacts: DowngradeArtifactStore) async {
        do {
            let url = URL(string: "https://apis.bilin.eu.org/history/\(appID)")!
            let (data, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw flowError("Version history server returned HTTP \(http.statusCode).")
            }
            let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            let rawVersions = payload?["data"] as? [[String: Any]] ?? []
            let versions: [(title: String, externalID: String)] = rawVersions.compactMap { entry in
                guard let externalID = Self.stringValue(entry["external_identifier"]),
                      let title = Self.stringValue(entry["bundle_version"]),
                      !externalID.isEmpty, !title.isEmpty else { return nil }
                return (title, externalID)
            }
            guard !versions.isEmpty else {
                throw flowError("The version history server returned no versions for this application.")
            }

            let alert = UIAlertController(
                title: "Select Version",
                message: "Choose the version to download.",
                preferredStyle: .alert
            )
            for version in versions {
                alert.addAction(UIAlertAction(title: version.title, style: .default) { [weak self] _ in
                    Task { @MainActor in
                        await self?.downloadVersion(appID: appID, versionID: version.externalID, account: account, artifacts: artifacts)
                    }
                })
            }
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
                self?.isProcessing = false
            })
            present(alert)
        } catch {
            failDowngrade(error)
        }
    }

    private func downloadVersion(appID: String, versionID: String, account: AppleAccountStore, artifacts: DowngradeArtifactStore) async {
        artifacts.setDownloadInProgress(true)
        defer { artifacts.setDownloadInProgress(false) }
        do {
            let result = try await account.downloadAppStoreVersion(appID: appID, versionID: versionID)
            guard let bundleID = result.bundleIdentifier, !bundleID.isEmpty,
                  let path = result.destinationPath, !path.isEmpty else {
                throw flowError("The downloaded App Store package is missing its bundle identifier or IPA path.")
            }

            let ipaURL = URL(fileURLWithPath: path)
            guard FileManager.default.fileExists(atPath: ipaURL.path) else {
                throw flowError("The downloaded IPA file could not be found at \(ipaURL.path).")
            }

            let displayName = result.displayName ?? bundleID
            let version = result.shortVersion ?? result.bundleVersion ?? "unknown"
            artifacts.recordLastDowngradedIPA(
                url: ipaURL,
                bundleID: bundleID,
                displayName: displayName,
                version: version
            )
            try startLocalInstallServer(ipaURL: ipaURL, bundleID: bundleID, appName: displayName, version: version, artifacts: artifacts)
        } catch {
            failDowngrade(error)
        }
    }

    private func startLocalInstallServer(ipaURL: URL, bundleID: String, appName: String, version: String, artifacts: DowngradeArtifactStore) throws {
        if let existing = localServer, existing.isRunning {
            throw flowError("The local installation server is already serving another download. Finish that installation before starting a new one.")
        }
        // Resolve the presenter before starting a listener/background task. If
        // no foreground controller exists, fail without leaking a live server.
        guard let presenter = Self.topViewController() else {
            throw flowError("Could not open the iOS installation window.")
        }

        var manifestComponents = URLComponents()
        manifestComponents.scheme = "https"
        manifestComponents.host = "api.palera.in"
        manifestComponents.path = "/genPlist"
        manifestComponents.queryItems = [
            URLQueryItem(name: "bundleid", value: bundleID),
            URLQueryItem(name: "name", value: appName),
            URLQueryItem(name: "version", value: version),
            URLQueryItem(name: "fetchurl", value: "http://127.0.0.1:9090/signed.ipa")
        ]
        guard let manifestURL = manifestComponents.url else {
            throw flowError("Could not construct the installation manifest URL.")
        }
        guard let encodedManifestURL = manifestURL.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else {
            throw flowError("Could not encode the installation manifest URL.")
        }
        let itmsInstallURL = "itms-services://?action=download-manifest&url=\(encodedManifestURL)"

        let server = Server()
        server.route(.GET, "signed.ipa") { _ in
            let ipaData = try Data(contentsOf: ipaURL, options: [.mappedIfSafe])
            let response = HTTPResponse(body: ipaData)
            response.headers["Content-Type"] = "application/octet-stream"
            response.headers["Content-Length"] = String(ipaData.count)
            response.headers["Cache-Control"] = "no-store"
            return response
        }
        server.route(.GET, "install") { _ in
            let installPage = """
            <!doctype html>
            <html><head><meta name="viewport" content="width=device-width, initial-scale=1"></head>
            <body><p>Opening the iOS installer…</p>
            <script>window.location.href = "\(itmsInstallURL)";</script></body></html>
            """
            return HTTPResponse(.ok, headers: ["Content-Type": "text/html; charset=utf-8"], content: installPage)
        }

        backgroundTask = UIApplication.shared.beginBackgroundTask(
            withName: "App Manager App Store installation",
            expirationHandler: nil
        )
        do {
            try server.start(port: 9090, interface: "127.0.0.1")
        } catch {
            if backgroundTask != .invalid {
                UIApplication.shared.endBackgroundTask(backgroundTask)
                backgroundTask = .invalid
            }
            throw error
        }

        localServer = server
        artifacts.setServingInstallation(true)
        let localInstallURL = URL(string: "http://127.0.0.1:9090/install")!
        let safari = DowngradeSafariView(url: localInstallURL)
        presenter.present(UIHostingController(rootView: safari), animated: true)
        // The system installation handoff window is now presented. Match
        // PancakeStore's behavior: the button becomes available again here.
        isProcessing = false

        // Keep Telegraph alive while iOS requests the manifest and IPA, matching
        // the lifetime used by PancakeStore's local install handoff.
        let taskID = backgroundTask
        DispatchQueue.global(qos: .utility).async { [weak self] in
            while server.isRunning {
                Thread.sleep(forTimeInterval: 1)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                if taskID != .invalid {
                    UIApplication.shared.endBackgroundTask(taskID)
                }
                if self.backgroundTask == taskID {
                    self.backgroundTask = .invalid
                    self.localServer = nil
                }
                artifacts.setServingInstallation(false)
            }
        }
    }

    private func present(_ alert: UIAlertController) {
        guard let presenter = Self.topViewController() else {
            failDowngrade(flowError("Could not present the App Store version selection window."))
            return
        }
        // Match the system's adaptive label color instead of the app accent
        // for standard UIAlertController actions (Manual, Server, Cancel,
        // and version choices).
        alert.view.tintColor = .label
        presenter.present(alert, animated: true)
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.first(where: { $0.activationState == .foregroundActive })?.windows.first(where: \.isKeyWindow)
        var controller = window?.rootViewController
        while let presented = controller?.presentedViewController {
            controller = presented
        }
        return controller
    }

    private static func appStoreID(from rawValue: String) -> String? {
        let pattern = #"(?:^|/)id([0-9]+)(?:$|[?/#])"#
        guard let range = rawValue.range(of: pattern, options: .regularExpression) else { return nil }
        let match = String(rawValue[range])
        let digits = match.drop(while: { !$0.isNumber })
        let result = String(digits.prefix(while: \.isNumber))
        return result.isEmpty ? nil : result
    }

    private static func stringValue(_ value: Any?) -> String? {
        if let value = value as? String { return value }
        if let value = value as? NSNumber { return value.stringValue }
        return nil
    }

    private func flowError(_ message: String) -> NSError {
        NSError(domain: "AppManager.Downgrade", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

private struct DowngradeSafariView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url: url)
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}


/// Keeps downloaded downgrade IPA files in one dedicated subdirectory of the
/// app's temporary directory. This allows Auto-Clean without touching unrelated
/// temporary icon/export files created by other features.
enum AppManagerTemporaryStorage {
    static var rootDirectory: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("AppManager", isDirectory: true)
    }

    static var downloadsDirectory: URL {
        rootDirectory.appendingPathComponent("Downloads", isDirectory: true)
    }

    static var exportsDirectory: URL {
        rootDirectory.appendingPathComponent("Exports", isDirectory: true)
    }

    static func prepareDownloadsDirectory() throws -> URL {
        try FileManager.default.createDirectory(at: downloadsDirectory, withIntermediateDirectories: true)
        return downloadsDirectory
    }

    static func clean() throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: rootDirectory.path) {
            try manager.removeItem(at: rootDirectory)
        }

        // Remove IPA files left by builds before the dedicated folder was added.
        let temporaryRoot = manager.temporaryDirectory
        let legacyFiles = try manager.contentsOfDirectory(
            at: temporaryRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ).filter {
            $0.lastPathComponent.hasPrefix("AppManager-") && $0.pathExtension.lowercased() == "ipa"
        }
        for file in legacyFiles {
            try manager.removeItem(at: file)
        }
    }
}

@MainActor
final class DowngradeArtifactStore: ObservableObject {
    @Published private(set) var lastIPAURL: URL?
    @Published private(set) var lastBundleID = ""
    @Published private(set) var lastDisplayName = ""
    @Published private(set) var lastVersion = ""
    @Published private(set) var isDownloadInProgress = false
    @Published private(set) var isServingInstallation = false
    @Published private(set) var isShareSheetPresented = false

    private let defaults = UserDefaults.standard
    private let pathKey = "AppManager.lastDowngradedIPA.path"
    private let bundleIDKey = "AppManager.lastDowngradedIPA.bundleID"
    private let displayNameKey = "AppManager.lastDowngradedIPA.name"
    private let versionKey = "AppManager.lastDowngradedIPA.version"

    init() {
        restoreLastIPA()
    }

    var hasLastDowngradedIPA: Bool {
        guard let lastIPAURL else { return false }
        return FileManager.default.fileExists(atPath: lastIPAURL.path)
    }

    var isBusy: Bool {
        isDownloadInProgress || isServingInstallation || isShareSheetPresented
    }

    func recordLastDowngradedIPA(url: URL, bundleID: String, displayName: String, version: String) {
        lastIPAURL = url
        lastBundleID = bundleID
        lastDisplayName = displayName
        lastVersion = version
        defaults.set(url.path, forKey: pathKey)
        defaults.set(bundleID, forKey: bundleIDKey)
        defaults.set(displayName, forKey: displayNameKey)
        defaults.set(version, forKey: versionKey)
    }

    func makeExportCopy() throws -> URL {
        guard let sourceURL = lastIPAURL,
              FileManager.default.fileExists(atPath: sourceURL.path) else {
            clearLastIPARecord()
            throw NSError(
                domain: "AppManager.DowngradeExport",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "The last downgraded IPA is no longer available. Run the downgrade again."]
            )
        }

        try FileManager.default.createDirectory(at: AppManagerTemporaryStorage.exportsDirectory, withIntermediateDirectories: true)
        let safeBundleID = lastBundleID.replacingOccurrences(of: "/", with: "_")
        let safeVersion = lastVersion.replacingOccurrences(of: "/", with: "_")
        let destinationURL = AppManagerTemporaryStorage.exportsDirectory
            .appendingPathComponent("\(safeBundleID)-\(safeVersion).ipa", isDirectory: false)

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }
        try FileManager.default.copyItem(at: sourceURL, to: destinationURL)
        return destinationURL
    }

    func cleanTemporaryIPAs() throws {
        guard !isBusy else {
            throw NSError(
                domain: "AppManager.TemporaryStorage",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Temporary IPA files cannot be cleaned while an installation or export is in progress."]
            )
        }
        try AppManagerTemporaryStorage.clean()
        clearLastIPARecord()
    }

    /// Auto-Clean runs at app launch/foreground (force: true) and when the app
    /// moves to the background. It must not erase the most recent IPA merely
    /// because the install server or share sheet finished while the app is open.
    func cleanTemporaryIPAsIfNeeded(force: Bool = false) {
        guard defaults.bool(forKey: "autoCleanIPAs"), !isBusy else { return }
        if !force && UIApplication.shared.applicationState == .active { return }
        do {
            try AppManagerTemporaryStorage.clean()
            clearLastIPARecord()
        } catch {
            NSLog("[AppManager] Auto-Clean failed: %@", error.localizedDescription)
        }
    }

    func setDownloadInProgress(_ value: Bool) {
        isDownloadInProgress = value
        if !value { cleanTemporaryIPAsIfNeeded() }
    }

    func setServingInstallation(_ value: Bool) {
        isServingInstallation = value
        if !value { cleanTemporaryIPAsIfNeeded() }
    }

    func setShareSheetPresented(_ value: Bool) {
        isShareSheetPresented = value
        if !value { cleanTemporaryIPAsIfNeeded() }
    }

    private func restoreLastIPA() {
        guard let path = defaults.string(forKey: pathKey), !path.isEmpty else { return }
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: url.path) else {
            clearLastIPARecord()
            return
        }
        lastIPAURL = url
        lastBundleID = defaults.string(forKey: bundleIDKey) ?? ""
        lastDisplayName = defaults.string(forKey: displayNameKey) ?? ""
        lastVersion = defaults.string(forKey: versionKey) ?? ""
    }

    private func clearLastIPARecord() {
        lastIPAURL = nil
        lastBundleID = ""
        lastDisplayName = ""
        lastVersion = ""
        defaults.removeObject(forKey: pathKey)
        defaults.removeObject(forKey: bundleIDKey)
        defaults.removeObject(forKey: displayNameKey)
        defaults.removeObject(forKey: versionKey)
    }
}
