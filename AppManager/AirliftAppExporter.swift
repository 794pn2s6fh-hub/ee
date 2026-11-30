import Foundation
import CryptoKit
import AirliftFFI

/// Exports an installed app as a plain `.app` directory using the same
/// AirTraffic read primitives used by Erosion's Prepare workflow.
enum AirliftAppExporter {
    enum ExportError: LocalizedError {
        case unsupportedLocation
        case invalidBundlePath
        case readFailed(String)
        case missingSnapshot(String)
        case extractionFailed(String, Int32)
        case emptyBundle
        case invalidInfoPlist
        case unsafeFileName
        case checksumMismatch(String)

        var errorDescription: String? {
            switch self {
            case .unsupportedLocation:
                return "Export .app is available only for apps installed in /var/containers/Bundle/Application."
            case .invalidBundlePath:
                return "The application bundle path is invalid."
            case .readFailed(let detail):
                return detail
            case .missingSnapshot(let path):
                return "Airlift did not return a local snapshot for \(path)."
            case .extractionFailed(let path, let code):
                return "Could not extract Airlift snapshot (code \(code)): \(path)"
            case .emptyBundle:
                return "The exported application bundle is empty."
            case .invalidInfoPlist:
                return "Info.plist does not contain a valid CFBundleExecutable."
            case .unsafeFileName:
                return "The application contains an invalid file name."
            case .checksumMismatch(let name):
                return "The checksum of \(name) does not match the device-side file."
            }
        }
    }

    private actor ExportWorker {
        func run(
            app: InstalledApp,
            pairingPath: String,
            progress: @escaping @Sendable (Int) -> Void
        ) throws -> URL {
            try AirliftAppExporter.exportSynchronously(
                app: app,
                pairingPath: pairingPath,
                progress: progress
            )
        }
    }

    private static let worker = ExportWorker()

    static func export(
        app: InstalledApp,
        pairingPath: String,
        progress: @escaping @Sendable (Int) -> Void = { _ in }
    ) async throws -> URL {
        try await worker.run(app: app, pairingPath: pairingPath, progress: progress)
    }

    private static func exportSynchronously(
        app: InstalledApp,
        pairingPath: String,
        progress: @escaping @Sendable (Int) -> Void
    ) throws -> URL {
        guard app.bundlePath.hasPrefix("/var/containers/Bundle/Application/") else {
            throw ExportError.unsupportedLocation
        }

        let relativePath = app.bundlePath.dropFirst("/var/containers/Bundle/Application/".count)
        let pathComponents = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard pathComponents.count == 2,
              UUID(uuidString: String(pathComponents[0])) != nil else {
            throw ExportError.invalidBundlePath
        }
        let appName = String(pathComponents[1])
        guard isSafeComponent(appName), appName.lowercased().hasSuffix(".app") else {
            throw ExportError.invalidBundlePath
        }

        let fileManager = FileManager.default
        let supportRoot = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("AppManagerAirlift", isDirectory: true)
        let stagingRoot = supportRoot.appendingPathComponent("Preparing-\(UUID().uuidString)", isDirectory: true)
        let stagingApp = stagingRoot.appendingPathComponent(appName, isDirectory: true)

        try fileManager.createDirectory(at: stagingApp, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: stagingRoot) }

        progress(0)

        // 1. Read the full .app directory using Airlift's folder reader.
        let folderSnapshot = try readFolder(pairingPath: pairingPath, remotePath: app.bundlePath)
        defer { try? fileManager.removeItem(at: folderSnapshot.url) }
        progress(18)
        try extractFolderSnapshot(folderSnapshot, into: stagingApp)
        progress(36)

        let initialEntries = try fileManager.contentsOfDirectory(atPath: stagingApp.path)
        guard !initialEntries.isEmpty else { throw ExportError.emptyBundle }

        // 2. Re-read Info.plist through the Airlift file reader, then use its
        // CFBundleExecutable value to request the executable explicitly.
        if let infoSnapshot = try? readFile(pairingPath: pairingPath, remotePath: app.bundlePath + "/Info.plist") {
            // If the dedicated read/verification fails, retain the broad
            // directory snapshot and fall back to its Info.plist like Erosion.
            try? mergeFileSnapshot(infoSnapshot, named: "Info.plist", into: stagingApp)
        }
        progress(46)
        let executableName = try? Self.executableName(in: stagingApp)

        // Keep the same supplement set/order as Erosion Prepare. Failures of
        // individual supplemental files are non-fatal because the broad app
        // folder snapshot is already safely staged.
        var supplementalFiles: [String] = []
        if let executableName { supplementalFiles.append(executableName) }
        supplementalFiles.append(contentsOf: ["Assets.car", "PkgInfo"])

        let safeSupplementalFiles = supplementalFiles.filter(isSafeComponent)
        for (index, fileName) in safeSupplementalFiles.enumerated() {
            if let snapshot = try? readFile(
                pairingPath: pairingPath,
                remotePath: app.bundlePath + "/" + fileName
            ) {
                try? mergeFileSnapshot(snapshot, named: fileName, into: stagingApp)
            }
            let fraction = Double(index + 1) / Double(max(safeSupplementalFiles.count, 1))
            progress(46 + Int((24.0 * fraction).rounded()))
        }

        // 3. Frameworks and PlugIns are optional. Replace the broad-snapshot
        // copy only when a dedicated Airlift directory snapshot is complete.
        let supplementalDirectories = ["Frameworks", "PlugIns"]
        for (index, directoryName) in supplementalDirectories.enumerated() {
            if let snapshot = try? readFolder(
                pairingPath: pairingPath,
                remotePath: app.bundlePath + "/" + directoryName
            ) {
                defer { try? fileManager.removeItem(at: snapshot.url) }
                let temporaryDirectory = stagingApp.appendingPathComponent(
                    ".airlift-\(directoryName)-\(UUID().uuidString)",
                    isDirectory: true
                )
                defer { try? fileManager.removeItem(at: temporaryDirectory) }
                do {
                    try fileManager.createDirectory(at: temporaryDirectory, withIntermediateDirectories: true)
                    try extractFolderSnapshot(snapshot, into: temporaryDirectory)
                    if !snapshot.isPartial,
                       !(try fileManager.contentsOfDirectory(atPath: temporaryDirectory.path)).isEmpty {
                        let destination = stagingApp.appendingPathComponent(directoryName, isDirectory: true)
                        if fileManager.fileExists(atPath: destination.path) {
                            try fileManager.removeItem(at: destination)
                        }
                        try fileManager.moveItem(at: temporaryDirectory, to: destination)
                    }
                } catch {
                    // Preserve any directory already present in the broad snapshot.
                }
            }
            progress(70 + (index + 1) * 10)
        }

        // Restore executable bits from the bundle's own Info.plist files;
        // ZIP extraction otherwise materializes regular files with host defaults.
        restoreExecutablePermissions(in: stagingApp)
        progress(94)

        let exportedRoot = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ExportedApps", isDirectory: true)
        let bundleDirectory = exportedRoot.appendingPathComponent(safeBundleDirectory(app.bundleID), isDirectory: true)
        try fileManager.createDirectory(at: bundleDirectory, withIntermediateDirectories: true)
        let finalAppURL = bundleDirectory.appendingPathComponent(appName, isDirectory: true)
        if fileManager.fileExists(atPath: finalAppURL.path) {
            try fileManager.removeItem(at: finalAppURL)
        }
        try fileManager.moveItem(at: stagingApp, to: finalAppURL)
        progress(100)
        return finalAppURL
    }

    private struct Snapshot {
        let url: URL
        let sha256: String?
        let isPartial: Bool
    }

    /// Erosion's read bridge can return either the preferred ZIP (`localPath`)
    /// or a recovered local directory (`localRecoveryPath`) when ZIP packaging
    /// failed. Support both forms rather than silently losing a valid snapshot.
    private static func extractFolderSnapshot(_ snapshot: Snapshot, into destination: URL) throws {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: snapshot.url.path, isDirectory: &isDirectory) else {
            throw ExportError.missingSnapshot(snapshot.url.path)
        }

        if isDirectory.boolValue {
            let children = try fileManager.contentsOfDirectory(
                at: snapshot.url,
                includingPropertiesForKeys: nil,
                options: []
            )
            for child in children {
                guard isSafeComponent(child.lastPathComponent) else {
                    throw ExportError.unsafeFileName
                }
                let target = destination.appendingPathComponent(child.lastPathComponent)
                if fileManager.fileExists(atPath: target.path) {
                    try fileManager.removeItem(at: target)
                }
                try fileManager.copyItem(at: child, to: target)
            }
            return
        }

        let code = snapshot.url.path.withCString { archivePath in
            destination.path.withCString { destinationPath in
                al_zip_extract_all(archivePath, destinationPath)
            }
        }
        guard code == 0 else {
            throw ExportError.extractionFailed(snapshot.url.path, code)
        }
    }

    private static func readFolder(pairingPath: String, remotePath: String) throws -> Snapshot {
        var outputJSON: UnsafeMutablePointer<CChar>?
        var outputError: UnsafeMutablePointer<CChar>?
        let result = pairingPath.withCString { pairingCString in
            remotePath.withCString { remoteCString in
                al_exploit_read_folder(pairingCString, remoteCString, nil, nil, &outputJSON, &outputError)
            }
        }
        defer {
            if let outputJSON { al_string_free(outputJSON) }
            if let outputError { al_string_free(outputError) }
        }

        let error = outputError.map { String(cString: $0) }
        guard result == 0, let outputJSON,
              let data = String(cString: outputJSON).data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ExportError.readFailed(error ?? "Airlift could not read directory: \(remotePath) (code \(result)).")
        }
        let candidates = [payload["localPath"], payload["localRecoveryPath"]]
            .compactMap { $0 as? String }
            .filter { !$0.isEmpty }
        guard let localPath = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) else {
            throw ExportError.missingSnapshot(remotePath)
        }
        let url = URL(fileURLWithPath: localPath)
        return Snapshot(url: url, sha256: nil, isPartial: payload["partial"] as? Bool == true)
    }

    private static func readFile(pairingPath: String, remotePath: String) throws -> Snapshot {
        var outputJSON: UnsafeMutablePointer<CChar>?
        var outputError: UnsafeMutablePointer<CChar>?
        let result = pairingPath.withCString { pairingCString in
            remotePath.withCString { remoteCString in
                al_exploit_read_file(pairingCString, remoteCString, nil, nil, &outputJSON, &outputError)
            }
        }
        defer {
            if let outputJSON { al_string_free(outputJSON) }
            if let outputError { al_string_free(outputError) }
        }

        let error = outputError.map { String(cString: $0) }
        guard result == 0, let outputJSON,
              let data = String(cString: outputJSON).data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ExportError.readFailed(error ?? "Airlift could not read file: \(remotePath) (code \(result)).")
        }
        guard let localPath = payload["localPath"] as? String, !localPath.isEmpty else {
            throw ExportError.missingSnapshot(remotePath)
        }
        let url = URL(fileURLWithPath: localPath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw ExportError.missingSnapshot(remotePath)
        }
        return Snapshot(url: url, sha256: payload["sha256"] as? String, isPartial: false)
    }

    private static func mergeFileSnapshot(_ snapshot: Snapshot, named fileName: String, into appURL: URL) throws {
        defer { try? FileManager.default.removeItem(at: snapshot.url) }
        guard isSafeComponent(fileName) else { throw ExportError.unsafeFileName }
        let data = try Data(contentsOf: snapshot.url, options: [.mappedIfSafe])
        if let expected = snapshot.sha256?.lowercased(), !expected.isEmpty {
            let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard actual == expected else { throw ExportError.checksumMismatch(fileName) }
        }
        let destination = appURL.appendingPathComponent(fileName, isDirectory: false)
        let temporary = appURL.appendingPathComponent(".airlift-\(UUID().uuidString).tmp")
        try data.write(to: temporary, options: .atomic)
        if FileManager.default.fileExists(atPath: destination.path) {
            try FileManager.default.removeItem(at: destination)
        }
        try FileManager.default.moveItem(at: temporary, to: destination)
    }

    private static func executableName(in appURL: URL) throws -> String {
        let infoURL = appURL.appendingPathComponent("Info.plist")
        let data = try Data(contentsOf: infoURL)
        guard let dictionary = try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let executable = dictionary["CFBundleExecutable"] as? String,
              isSafeComponent(executable) else {
            throw ExportError.invalidInfoPlist
        }
        return executable
    }

    private static func restoreExecutablePermissions(in appURL: URL) {
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(
            at: appURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var executables = Set<String>()
        for case let fileURL as URL in enumerator where fileURL.lastPathComponent == "Info.plist" {
            guard let data = try? Data(contentsOf: fileURL),
                  let dictionary = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                  let executable = dictionary["CFBundleExecutable"] as? String,
                  isSafeComponent(executable) else { continue }
            let candidate = fileURL.deletingLastPathComponent().appendingPathComponent(executable).standardizedFileURL
            guard candidate.path.hasPrefix(appURL.standardizedFileURL.path + "/") else { continue }
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: candidate.path, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
            executables.insert(candidate.path)
        }
        if let enumerator = fileManager.enumerator(at: appURL, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) {
            for case let fileURL as URL in enumerator where fileURL.pathExtension.lowercased() == "dylib" {
                executables.insert(fileURL.standardizedFileURL.path)
            }
        }
        for path in executables {
            try? fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        }
    }

    private static func isSafeComponent(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".."
            && !value.contains("/") && !value.contains("\\") && !value.contains(":")
    }

    private static func safeBundleDirectory(_ bundleID: String) -> String {
        let safe = bundleID.map { $0.isLetter || $0.isNumber || ".-_".contains($0) ? $0 : "_" }
        return String(safe)
    }
}
