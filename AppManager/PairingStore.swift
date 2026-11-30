import Foundation
import Combine

@MainActor
final class PairingStore: ObservableObject {
    @Published private(set) var hasValidPairing = false
    @Published private(set) var hasPairingFile = false
    @Published var alertMessage: String?

    private let activePairingPathKey = "erosionPairingActiveFilePath"

    var pairingFilePath: String {
        pairingFileURL.path
    }

    private var documentsURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    private var pairingFileURL: URL {
        documentsURL.appendingPathComponent("erosion_pairing.plist")
    }

    init() {
        refresh()
    }

    /// Mirrors PairingController's file recovery and validation behavior.
    func refresh() {
        let canonicalPath = pairingFileURL.path
        if FileManager.default.fileExists(atPath: canonicalPath) {
            let nonEmpty = ((try? FileManager.default.attributesOfItem(atPath: canonicalPath)[.size] as? Int) ?? 0) > 0
            let valid = Self.isValidPairingFile(at: canonicalPath)
            updatePairingStatus(hasFile: nonEmpty, isValid: valid)
            if valid { rememberActivePairingPath(canonicalPath) }
            return
        }

        let rememberedPath = UserDefaults.standard.string(forKey: activePairingPathKey)
        if let rememberedPath,
           rememberedPath != canonicalPath,
           Self.isValidPairingFile(at: rememberedPath) {
            _ = syncCanonicalPairingFile(from: rememberedPath)
            updatePairingStatus(hasFile: true, isValid: true)
            return
        }

        if let entries = try? FileManager.default.contentsOfDirectory(
            at: documentsURL,
            includingPropertiesForKeys: nil
        ) {
            for url in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard url.path != canonicalPath,
                      Self.isPairingExtension(url.pathExtension),
                      Self.isValidPairingFile(at: url.path) else { continue }
                _ = syncCanonicalPairingFile(from: url.path)
                updatePairingStatus(hasFile: true, isValid: true)
                return
            }
        }

        updatePairingStatus(hasFile: false, isValid: false)
    }

    /// Uses the same RPPairing plist validation and Documents storage as Erosion.
    func importPairingFile(from sourceURL: URL) {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        do {
            let data = try Data(contentsOf: sourceURL)
            guard !data.isEmpty else {
                throw PairingImportError.invalid("The pairing file is empty.")
            }

            guard let plist = try? PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
            ), let dictionary = plist as? [String: Any] else {
                throw PairingImportError.invalid("The file is not a valid property list.")
            }

            guard let publicKey = dictionary["public_key"] as? Data,
                  publicKey.count == 32 else {
                throw PairingImportError.invalid("The pairing file has an invalid public_key.")
            }
            guard let privateKey = dictionary["private_key"] as? Data,
                  privateKey.count == 32 else {
                throw PairingImportError.invalid("The pairing file has an invalid private_key.")
            }
            guard let identifier = dictionary["identifier"] as? String,
                  UUID(uuidString: identifier) != nil else {
                throw PairingImportError.invalid("The pairing file has an invalid identifier.")
            }
            if let altIRK = dictionary["alt_irk"] as? Data, altIRK.count != 16 {
                throw PairingImportError.invalid("The pairing file has an invalid alt_irk.")
            }

            try data.write(to: pairingFileURL, options: .atomic)
            rememberActivePairingPath(pairingFileURL.path)
            updatePairingStatus(hasFile: true, isValid: true)
        } catch {
            alertMessage = "Could not import pairing file: \(error.localizedDescription)"
            refresh()
        }
    }

    /// Mirrors AirliftBridge.deletePairing() for the standalone App Manager container.
    func deletePairingFile() {
        let fileManager = FileManager.default

        if fileManager.fileExists(atPath: pairingFileURL.path) {
            try? fileManager.removeItem(at: pairingFileURL)
        }

        UserDefaults.standard.removeObject(forKey: activePairingPathKey)
        UserDefaults.standard.removeObject(forKey: "erosionPairingHostAltIRK")
        UserDefaults.standard.removeObject(forKey: "airliftThemingReady")

        if let files = try? fileManager.contentsOfDirectory(at: documentsURL, includingPropertiesForKeys: nil) {
            for url in files where Self.isPairingExtension(url.pathExtension) {
                try? fileManager.removeItem(at: url)
            }
        }

        updatePairingStatus(hasFile: false, isValid: false)
    }

    private func updatePairingStatus(hasFile: Bool, isValid: Bool) {
        if hasPairingFile != hasFile { hasPairingFile = hasFile }
        if hasValidPairing != isValid { hasValidPairing = isValid }
    }

    private func rememberActivePairingPath(_ path: String) {
        UserDefaults.standard.set(path, forKey: activePairingPathKey)
    }

    @discardableResult
    private func syncCanonicalPairingFile(from sourcePath: String) -> String {
        let fileManager = FileManager.default
        if let data = try? Data(contentsOf: URL(fileURLWithPath: sourcePath)), !data.isEmpty {
            if sourcePath != pairingFileURL.path {
                try? data.write(to: pairingFileURL, options: .atomic)
                try? fileManager.removeItem(atPath: sourcePath)
            }
        }

        if let files = try? fileManager.contentsOfDirectory(at: documentsURL, includingPropertiesForKeys: nil) {
            for url in files where Self.isPairingExtension(url.pathExtension) && url.path != pairingFileURL.path {
                try? fileManager.removeItem(at: url)
            }
        }

        rememberActivePairingPath(pairingFileURL.path)
        return pairingFileURL.path
    }

    private static func isPairingExtension(_ extensionName: String) -> Bool {
        ["plist", "mobilepairing", "mobilepair"].contains(extensionName.lowercased())
    }

    private static func isValidPairingFile(at path: String) -> Bool {
        guard FileManager.default.fileExists(atPath: path),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              !data.isEmpty,
              let value = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dictionary = value as? [String: Any],
              let publicKey = dictionary["public_key"] as? Data,
              publicKey.count == 32,
              let privateKey = dictionary["private_key"] as? Data,
              privateKey.count == 32,
              let identifier = dictionary["identifier"] as? String,
              UUID(uuidString: identifier) != nil else {
            return false
        }

        if let altIRK = dictionary["alt_irk"] as? Data, altIRK.count != 16 {
            return false
        }
        return true
    }
}

private enum PairingImportError: LocalizedError {
    case invalid(String)

    var errorDescription: String? {
        switch self {
        case .invalid(let message): return message
        }
    }
}
