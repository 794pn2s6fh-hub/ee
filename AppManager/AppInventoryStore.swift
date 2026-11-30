import Foundation
import Combine
import UIKit
import Darwin
import AirliftFFI

struct InstalledAppGroup: Identifiable, Hashable, Sendable {
    let groupID: String
    let path: String

    var id: String { groupID + "|" + path }
}

struct InstalledApp: Identifiable, Hashable, Sendable {
    let bundleID: String
    let displayName: String
    let bundlePath: String
    let version: String?
    let minimumOSVersion: String?
    let dataPath: String?
    let owner: String?
    let group: String?
    let isSideloaded: Bool
    let isAppStore: Bool
    let installedAt: Date?
    let appGroups: [InstalledAppGroup]

    var id: String { bundlePath + "|" + bundleID }
    var canExportAppBundle: Bool { bundlePath.hasPrefix("/var/containers/Bundle/Application/") }
}

private struct InstallationProxyScanResult: Sendable {
    let apps: [InstalledApp]
    let error: String?
}

@MainActor
final class AppInventoryStore: ObservableObject {
    @Published private(set) var apps: [InstalledApp] = []
    @Published private(set) var iconDataByBundleID: [String: Data] = [:]
    @Published private(set) var isLoading = false
    @Published private(set) var scanError: String?
    private(set) var hasScannedForCurrentPairing = false
    private var scanGeneration = 0

    func removeFromInventory(bundleID: String) {
        apps.removeAll { $0.bundleID == bundleID }
        iconDataByBundleID.removeValue(forKey: bundleID)
    }

    func reset() {
        guard !apps.isEmpty || !iconDataByBundleID.isEmpty || isLoading || scanError != nil || hasScannedForCurrentPairing else { return }
        scanGeneration &+= 1
        apps = []
        scanError = nil
        isLoading = false
        hasScannedForCurrentPairing = false
        // Keep the persistent icon cache. It is intentionally retained when the
        // connection drops or the app is closed and reopened.
    }

    func scan(pairingPath: String) async {
        guard !isLoading else { return }
        isLoading = true
        scanError = nil
        let generation = scanGeneration

        let result = await Task.detached(priority: .utility) {
            Self.performInstallationProxyScan(pairingPath: pairingPath)
        }.value

        guard generation == scanGeneration else { return }

        let sortedApps = result.apps.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }

        // Do not publish any rows until every app icon has either been loaded
        // from the on-disk cache or fetched through Airlift. Up to three requests
        // run concurrently to keep the initial scan reasonably quick.
        let icons = await Self.prefetchIcons(for: sortedApps, pairingPath: pairingPath)
        guard generation == scanGeneration else { return }

        iconDataByBundleID.merge(icons) { _, new in new }
        apps = sortedApps
        scanError = result.error
        isLoading = false
        hasScannedForCurrentPairing = true
    }

    nonisolated private static func prefetchIcons(
        for apps: [InstalledApp],
        pairingPath: String
    ) async -> [String: Data] {
        await withTaskGroup(of: (String, Data?).self, returning: [String: Data].self) { group in
            var iterator = apps.makeIterator()
            let initialCount = min(3, apps.count)

            for _ in 0..<initialCount {
                guard let app = iterator.next() else { continue }
                group.addTask {
                    (app.bundleID, await Self.fetchAppIconData(bundleID: app.bundleID, pairingPath: pairingPath))
                }
            }

            var result: [String: Data] = [:]
            while let (bundleID, data) = await group.next() {
                if let data {
                    result[bundleID] = data
                }
                if let nextApp = iterator.next() {
                    group.addTask {
                        (nextApp.bundleID, await Self.fetchAppIconData(bundleID: nextApp.bundleID, pairingPath: pairingPath))
                    }
                }
            }
            return result
        }
    }

    nonisolated private static func performInstallationProxyScan(pairingPath: String) -> InstallationProxyScanResult {
        var outputJSON: UnsafeMutablePointer<CChar>?
        var outputError: UnsafeMutablePointer<CChar>?

        let resultCode = pairingPath.withCString { pairingCString in
            al_list_app_containers(pairingCString, nil, nil, &outputJSON, &outputError)
        }

        defer {
            if let outputJSON { al_string_free(outputJSON) }
            if let outputError { al_string_free(outputError) }
        }

        let errorMessage = outputError.map { String(cString: $0) }
        guard resultCode == 0,
              let outputJSON,
              let jsonData = String(cString: outputJSON).data(using: .utf8),
              let payload = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            return InstallationProxyScanResult(
                apps: [],
                error: errorMessage ?? "InstallationProxy scan failed (code \(resultCode))."
            )
        }

        let appGroupRecords = payload["appGroups"] as? [[String: Any]] ?? []
        let groupIdentifierRecords = payload["groupIdentifiers"] as? [[String: Any]] ?? []
        var groupPathsByBundleID: [String: Set<String>] = [:]
        var groupIDsByBundleID: [String: Set<String>] = [:]
        var appGroupsByBundleID: [String: Set<InstalledAppGroup>] = [:]

        for record in appGroupRecords {
            guard let rawPath = record["container"] as? String else { continue }
            let path = Self.normalizedPath(rawPath) ?? rawPath
            let sourceApps = record["sourceApps"] as? [String] ?? []
            let groupIDs = record["groupIDs"] as? [String] ?? []
            for sourceBundleID in sourceApps {
                groupPathsByBundleID[sourceBundleID, default: []].insert(path)
                for groupID in groupIDs where !groupID.isEmpty {
                    appGroupsByBundleID[sourceBundleID, default: []].insert(
                        InstalledAppGroup(groupID: groupID, path: path)
                    )
                }
            }
        }

        for record in groupIdentifierRecords {
            guard let groupID = record["groupID"] as? String, !groupID.isEmpty else { continue }
            let sourceApps = record["sourceApps"] as? [String] ?? []
            for sourceBundleID in sourceApps {
                groupIDsByBundleID[sourceBundleID, default: []].insert(groupID)
            }
        }

        // If InstallationProxy returned exactly one identifier and exactly one
        // physical App Group path for an app, their relationship is unambiguous.
        // For multiple groups, only use the direct GroupContainers map above.
        for (sourceBundleID, paths) in groupPathsByBundleID {
            let identifiers = groupIDsByBundleID[sourceBundleID] ?? []
            if paths.count == 1, identifiers.count == 1,
               let path = paths.first, let groupID = identifiers.first {
                appGroupsByBundleID[sourceBundleID, default: []].insert(
                    InstalledAppGroup(groupID: groupID, path: path)
                )
            }
        }

        let bundleRecords = payload["bundles"] as? [[String: Any]] ?? []
        let parsedApps = bundleRecords.compactMap { record -> InstalledApp? in
            guard let bundleID = record["bundleID"] as? String,
                  !bundleID.isEmpty,
                  let rawPath = record["bundlePath"] as? String ?? record["path"] as? String else {
                return nil
            }

            guard let path = Self.normalizedAppBundlePath(rawPath) else { return nil }

            let rawName = (record["displayName"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = rawName.flatMap { $0.isEmpty ? nil : $0 } ?? "Unknown"
            let localIdentity = POSIXIdentityResolver.metadata(at: path)

            return InstalledApp(
                bundleID: bundleID,
                displayName: displayName,
                bundlePath: path,
                version: Self.stringValue(record["version"]),
                minimumOSVersion: Self.stringValue(record["minimumOSVersion"]),
                dataPath: Self.normalizedPath(record["dataPath"] as? String),
                owner: localIdentity.owner ?? POSIXIdentityResolver.userName(for: Self.stringValue(record["owner"])),
                group: localIdentity.group ?? POSIXIdentityResolver.groupName(for: Self.stringValue(record["group"])),
                isSideloaded: record["isSideloaded"] as? Bool ?? false,
                isAppStore: record["isAppStore"] as? Bool ?? false,
                installedAt: localIdentity.installedAt,
                appGroups: (appGroupsByBundleID[bundleID] ?? []).sorted {
                    $0.groupID.localizedCaseInsensitiveCompare($1.groupID) == .orderedAscending
                }
            )
        }

        return InstallationProxyScanResult(apps: parsedApps, error: nil)
    }

    nonisolated private static func normalizedAppBundlePath(_ rawPath: String) -> String? {
        var path = rawPath.hasPrefix("file://") ? String(rawPath.dropFirst("file://".count)) : rawPath
        if path.hasPrefix("/private/var/") || path.hasPrefix("/private/Applications/") {
            path = String(path.dropFirst("/private".count))
        }
        path = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        path = "/" + path

        if path.hasPrefix("/Applications/") {
            let components = path.dropFirst("/Applications/".count)
                .split(separator: "/", omittingEmptySubsequences: false)
            guard components.count == 1 else { return nil }
            let appName = String(components[0])
            guard appName.count > 4, appName.lowercased().hasSuffix(".app"), appName != ".app" else { return nil }
            return "/Applications/" + appName
        }

        let root = "/var/containers/Bundle/Application/"
        guard path.hasPrefix(root) else { return nil }
        let components = path.dropFirst(root.count)
            .split(separator: "/", omittingEmptySubsequences: false)
        guard components.count == 2,
              UUID(uuidString: String(components[0])) != nil else { return nil }
        let appName = String(components[1])
        guard appName.count > 4, appName.lowercased().hasSuffix(".app"), appName != ".app" else { return nil }
        return root + String(components[0]) + "/" + appName
    }

    nonisolated private static func stringValue(_ value: Any?) -> String? {
        guard let value else { return nil }
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let number = value as? NSNumber {
            return number.stringValue
        }
        return nil
    }

    nonisolated private static func normalizedPath(_ path: String?) -> String? {
        guard let path, !path.isEmpty else { return nil }
        return path.hasPrefix("/private/var/")
            ? String(path.dropFirst("/private".count))
            : path
    }

    nonisolated private static func iconCacheDirectory() -> URL {
        let supportDirectory = FileManager.default.urls(
            for: .applicationSupportDirectory,
            in: .userDomainMask
        )[0]
        let directory = supportDirectory.appendingPathComponent("AppIconCache", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    nonisolated private static func iconCacheURL(bundleID: String) -> URL {
        let encoded = Data(bundleID.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
        return iconCacheDirectory().appendingPathComponent(encoded).appendingPathExtension("png")
    }

    nonisolated static func fetchAppIconData(bundleID: String, pairingPath: String) async -> Data? {
        await Task.detached(priority: .utility) {
            let cacheURL = iconCacheURL(bundleID: bundleID)
            if let cached = try? Data(contentsOf: cacheURL), !cached.isEmpty {
                return cached
            }

            AppIconRequestSemaphore.shared.wait()
            defer { AppIconRequestSemaphore.shared.signal() }

            let outputURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("app-manager-icon-\(UUID().uuidString).png")
            defer { try? FileManager.default.removeItem(at: outputURL) }

            var outputError: UnsafeMutablePointer<CChar>?
            let code = pairingPath.withCString { pairingCString in
                bundleID.withCString { bundleCString in
                    outputURL.path.withCString { outputCString in
                        al_get_app_icon_png(pairingCString, bundleCString, outputCString, nil, nil, &outputError)
                    }
                }
            }
            defer {
                if let outputError { al_string_free(outputError) }
            }

            guard code == 0,
                  let data = try? Data(contentsOf: outputURL),
                  !data.isEmpty else {
                return nil
            }

            try? data.write(to: cacheURL, options: .atomic)
            return data
        }.value
    }
}

private enum AppIconRequestSemaphore {
    static let shared = DispatchSemaphore(value: 3)
}


/// Resolves numeric POSIX identities supplied by InstallationProxy UID values
/// into the actual account names on the device (for example `_installd`).
private enum POSIXIdentityResolver {
    private static let lock = NSLock()
    private static var users: [uid_t: String] = [:]
    private static var groups: [gid_t: String] = [:]

    // Keep Erosion's fallback identities for systems where getpwuid/getgrgid
    // cannot resolve a service account from the live account database.
    private static let fallbackUsers: [Int32: String] = [
        -2: "nobody", 0: "root", 1: "daemon", 24: "_networkd", 25: "_wireless",
        34: "_neagent", 64: "_securityd", 65: "_mdnsresponder", 75: "_sshd",
        98: "_ftp", 99: "_unknown", 241: "_distnote", 245: "_astris", 501: "mobile"
    ]
    private static let fallbackGroups: [Int32: String] = [
        -2: "nobody", -1: "nogroup", 0: "wheel", 1: "daemon", 2: "kmem", 3: "sys",
        4: "tty", 5: "operator", 6: "mail", 7: "bin", 8: "procview", 9: "procmod",
        10: "owner", 12: "everyone", 16: "group", 20: "staff", 24: "_networkd",
        25: "_wireless", 26: "_lp", 27: "_postfix", 28: "_postdrop", 29: "certusers",
        30: "_keytabusers", 34: "_neagent", 45: "utmp", 50: "authedusers",
        51: "interactusers", 52: "netusers", 53: "consoleusers", 54: "_mcxalr",
        58: "_serialnumberd", 59: "_devdocs", 60: "_sandbox", 61: "localaccounts",
        62: "netaccounts", 64: "_securityd", 65: "_mdnsresponder", 66: "_uucp",
        67: "_ard", 68: "dialer", 69: "network", 70: "_www", 72: "_cvs", 73: "_svn",
        74: "_mysql", 75: "_sshd", 76: "_qtss", 78: "_mailman", 79: "_appserverusr",
        80: "admin", 81: "_appserveradm", 82: "_clamav", 83: "_amavisd", 84: "_jabber",
        87: "_appowner", 88: "_windowserver", 89: "_spotlight", 90: "accessibility",
        91: "_tokend", 92: "_securityagent", 93: "_calendar", 94: "_teamsserver",
        95: "_update_sharing", 96: "_installer", 97: "_atsserver", 98: "_lpadmin",
        99: "_unknown", 241: "_distnote", 501: "mobile"
    ]

    static func metadata(at path: String) -> (owner: String?, group: String?, installedAt: Date?) {
        var metadata = stat()
        let found = path.withCString { cPath in
            lstat(cPath, &metadata) == 0
        }
        guard found else { return (nil, nil, nil) }
        let birthSeconds = TimeInterval(metadata.st_birthtimespec.tv_sec)
        let installedAt = birthSeconds > 1_000_000_000 && birthSeconds <= Date().timeIntervalSince1970
            ? Date(timeIntervalSince1970: birthSeconds)
            : nil
        return (userName(metadata.st_uid), groupName(metadata.st_gid), installedAt)
    }

    static func userName(for rawValue: String?) -> String? {
        resolve(rawValue, isGroup: false)
    }

    static func groupName(for rawValue: String?) -> String? {
        resolve(rawValue, isGroup: true)
    }

    private static func resolve(_ rawValue: String?, isGroup: Bool) -> String? {
        guard let rawValue, !rawValue.isEmpty else { return nil }
        // InstallationProxy can provide either a numeric UID/GID or an
        // already-resolved account name. Preserve the latter unchanged.
        guard let parsed = Int64(rawValue) else { return rawValue }
        let numericID = Int32(truncatingIfNeeded: parsed)

        lock.lock()
        defer { lock.unlock() }

        if isGroup {
            let gid = gid_t(UInt32(bitPattern: numericID))
            if let cached = groups[gid] { return cached }
            let resolved: String
            if let record = getgrgid(gid), let rawName = record.pointee.gr_name {
                let name = String(cString: rawName)
                resolved = name.isEmpty
                    ? (databaseName(path: "/etc/group", id: numericID) ?? fallbackGroups[numericID] ?? rawValue)
                    : name
            } else {
                resolved = databaseName(path: "/etc/group", id: numericID) ?? fallbackGroups[numericID] ?? rawValue
            }
            groups[gid] = resolved
            return resolved
        } else {
            let uid = uid_t(UInt32(bitPattern: numericID))
            if let cached = users[uid] { return cached }
            let resolved: String
            if let record = getpwuid(uid), let rawName = record.pointee.pw_name {
                let name = String(cString: rawName)
                resolved = name.isEmpty
                    ? (databaseName(path: "/etc/passwd", id: numericID) ?? fallbackUsers[numericID] ?? rawValue)
                    : name
            } else {
                resolved = databaseName(path: "/etc/passwd", id: numericID) ?? fallbackUsers[numericID] ?? rawValue
            }
            users[uid] = resolved
            return resolved
        }
    }

    private static func userName(_ uid: uid_t) -> String {
        resolve(String(UInt32(uid)), isGroup: false) ?? String(uid)
    }

    private static func groupName(_ gid: gid_t) -> String {
        resolve(String(UInt32(gid)), isGroup: true) ?? String(gid)
    }

    private static func databaseName(path: String, id: Int32) -> String? {
        guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else { return nil }
        for line in contents.split(whereSeparator: \.isNewline) {
            let columns = line.split(separator: ":", omittingEmptySubsequences: false)
            guard columns.count > 2, Int32(columns[2]) == id else { continue }
            let name = String(columns[0])
            if !name.isEmpty && !name.hasPrefix("+") { return name }
        }
        return nil
    }
}
