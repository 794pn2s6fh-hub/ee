import Foundation
import Combine
import Security
import UIKit

@MainActor
final class AppleAccountStore: ObservableObject {
    @Published var email = ""
    @Published var password = ""
    @Published var verificationCode = ""
    @Published private(set) var requiresVerificationCode = false
    @Published private(set) var isProcessing = false
    @Published private(set) var isSignedIn = false
    @Published private(set) var accountName = ""
    @Published private(set) var accountEmail = ""
    @Published var errorMessage: String?

    private var savedAccount: [String: Any] = [:]

    init() {
        restoreSavedAccount()
    }

    func signIn() async {
        guard !isProcessing, !isSignedIn else { return }
        guard !email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !password.isEmpty else {
            errorMessage = "Enter your Apple ID and password."
            return
        }
        if requiresVerificationCode && verificationCode.isEmpty {
            errorMessage = "Enter the verification code."
            return
        }

        isProcessing = true
        defer { isProcessing = false }

        let previous = AppleAccountVault.load() ?? savedAccount
        let keychainState = previous["nativeKeychain"] as? [String: String] ?? [:]
        let cookieState: [NativeIPAToolCookieRecord] = {
            guard let encoded = previous["nativeCookies"] as? String,
                  let data = Data(base64Encoded: encoded),
                  let decoded = try? JSONDecoder().decode([NativeIPAToolCookieRecord].self, from: data) else {
                return []
            }
            return decoded
        }()

        let request = NativeIPAToolRequest(
            email: email.trimmingCharacters(in: .whitespacesAndNewlines),
            password: password,
            authCode: requiresVerificationCode ? verificationCode : "",
            deviceIdentifier: Self.deviceIdentifier(),
            hardwareID: previous["nativeHardwareAddress"] as? String ?? "",
            homeDirectory: NSHomeDirectory(),
            keychain: keychainState,
            cookies: cookieState
        )

        let response = await Task.detached(priority: .userInitiated) {
            NativeIPAToolBridge.login(request)
        }.value

        let receivedCookies = NativeIPAToolBridge.cookies(from: response.cookies)
        let archivedCookies = NSKeyedArchiver.archivedData(withRootObject: receivedCookies)
        var authHeaders: [String: String] = [:]
        if let account = response.account {
            if let dsid = account.directoryServicesIdentifier, !dsid.isEmpty {
                authHeaders["X-Dsid"] = dsid
                authHeaders["iCloud-Dsid"] = dsid
            }
            if let storefront = account.storeFront, !storefront.isEmpty {
                authHeaders["X-Apple-Store-Front"] = storefront
            }
            if let token = account.passwordToken, !token.isEmpty {
                authHeaders["X-Token"] = token
            }
        }

        let isSuccessful = response.success && response.account != nil
        let pendingCode = response.authCodeRequired || (!verificationCode.isEmpty && !isSuccessful)
        var stored: [String: Any] = [
            "nativeAuthVersion": 1,
            "nativeAuthPending2FA": pendingCode,
            "appleId": request.email,
            "password": password,
            "guid": response.hardwareID?.replacingOccurrences(of: ":", with: "")
                ?? (previous["guid"] as? String ?? ""),
            "nativeHardwareAddress": response.hardwareID
                ?? (previous["nativeHardwareAddress"] as? String ?? ""),
            "accountName": response.account?.name ?? (previous["accountName"] as? String ?? ""),
            "accountEmail": response.account?.email ?? request.email,
            "authHeaders": authHeaders,
            "authCookies": archivedCookies.base64EncodedString(),
            "pod": response.account?.pod ?? (previous["pod"] as? String ?? ""),
            "nativeKeychain": response.keychain,
            "nativeCookies": (try? JSONEncoder().encode(response.cookies).base64EncodedString()) ?? ""
        ]
        if let account = response.account,
           let data = try? JSONEncoder().encode(account),
           let object = try? JSONSerialization.jsonObject(with: data) {
            stored["nativeAccount"] = object
        } else if let oldAccount = previous["nativeAccount"] {
            stored["nativeAccount"] = oldAccount
        }

        do {
            try AppleAccountVault.save(stored)
            savedAccount = stored
        } catch {
            errorMessage = "Could not securely save Apple account information: \(error.localizedDescription)"
            return
        }

        if isSuccessful, let account = response.account {
            let resolvedAccountName = (account.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedAccountEmail = (account.email ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            accountName = resolvedAccountName.isEmpty ? request.email : resolvedAccountName
            accountEmail = resolvedAccountEmail.isEmpty ? request.email : resolvedAccountEmail
            email = accountEmail
            isSignedIn = true
            requiresVerificationCode = false
            verificationCode = ""
            errorMessage = nil
            return
        }

        if response.authCodeRequired {
            requiresVerificationCode = true
            errorMessage = nil
            return
        }

        if pendingCode {
            requiresVerificationCode = true
        }
        errorMessage = response.error ?? "Apple ID sign-in failed. Please check your credentials and try again."
    }

    /// Uses the exact native ipatool session established by Sign In to retrieve
    /// App Store version identifiers. The bridge may rotate Anisette state, so
    /// the returned keychain and cookies are persisted before returning.
    func signOut() {
        AppleAccountVault.delete()
        savedAccount.removeAll()
        email = ""
        password = ""
        verificationCode = ""
        requiresVerificationCode = false
        isProcessing = false
        isSignedIn = false
        accountName = ""
        accountEmail = ""
        errorMessage = nil
    }

    /// Rebuilds the native App Store session from the credentials already saved
    /// in the encrypted account vault. This intentionally performs a real sign-out
    /// followed by the same sign-in flow used by the Account section.
    func refreshLogin() async {
        guard !isProcessing else { return }

        let stored = AppleAccountVault.load() ?? savedAccount
        let savedEmail = (stored["appleId"] as? String ?? email)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let savedPassword = stored["password"] as? String ?? password

        guard !savedEmail.isEmpty, !savedPassword.isEmpty else {
            errorMessage = "Saved Apple ID credentials are unavailable. Sign in again manually."
            return
        }

        print("[*] Refreshing Apple Account login using saved credentials...")
        signOut()
        email = savedEmail
        password = savedPassword
        await signIn()
    }

    func fetchAppStoreVersionIDs(appID: String) async throws -> [String] {
        let session = try nativeStoreSession()
        let request = NativeIPAToolVersionsRequest(
            appId: appID,
            deviceIdentifier: Self.deviceIdentifier(),
            hardwareID: session.hardwareID,
            homeDirectory: NSHomeDirectory(),
            keychain: session.keychain,
            cookies: session.cookies
        )

        let response = await Task.detached(priority: .userInitiated) {
            NativeIPAToolBridge.listVersions(request)
        }.value

        try persistNativeStoreState(keychain: response.keychain, cookies: response.cookies)
        guard response.success else {
            throw accountStoreError(response.error ?? "Could not retrieve App Store versions.")
        }
        guard !response.externalVersionIdentifiers.isEmpty else {
            throw accountStoreError("No downloadable App Store versions were returned for this application.")
        }
        return response.externalVersionIdentifiers
    }

    /// Downloads the selected external version using the signed-in account and
    /// the same native ipatool bridge as PancakeStore LE.
    func downloadAppStoreVersion(appID: String, versionID: String) async throws -> NativeIPAToolDownloadResponse {
        let session = try nativeStoreSession()
        let downloadDirectory = try AppManagerTemporaryStorage.prepareDownloadsDirectory()
        let outputURL = downloadDirectory
            .appendingPathComponent("AppManager-\(appID)-\(UUID().uuidString).ipa", isDirectory: false)
        let request = NativeIPAToolDownloadRequest(
            appId: appID,
            externalVersionID: versionID,
            outputPath: outputURL.path,
            deviceIdentifier: Self.deviceIdentifier(),
            hardwareID: session.hardwareID,
            homeDirectory: NSHomeDirectory(),
            keychain: session.keychain,
            cookies: session.cookies
        )

        let response = await Task.detached(priority: .userInitiated) {
            NativeIPAToolBridge.download(request)
        }.value

        try persistNativeStoreState(keychain: response.keychain, cookies: response.cookies)
        guard response.success else {
            throw accountStoreError(response.error ?? "The App Store download failed.")
        }
        guard let destinationPath = response.destinationPath,
              FileManager.default.fileExists(atPath: destinationPath) else {
            throw accountStoreError("ipatool reported success, but the downloaded IPA file is missing.")
        }
        return response
    }

    private struct NativeStoreSession: Sendable {
        let hardwareID: String
        let keychain: [String: String]
        let cookies: [NativeIPAToolCookieRecord]
    }

    private func nativeStoreSession() throws -> NativeStoreSession {
        let stored = AppleAccountVault.load() ?? savedAccount
        guard isSignedIn,
              (stored["nativeAuthVersion"] as? Int) == 1,
              let keychain = stored["nativeKeychain"] as? [String: String],
              let encodedCookies = stored["nativeCookies"] as? String,
              let cookieData = Data(base64Encoded: encodedCookies),
              let cookies = try? JSONDecoder().decode([NativeIPAToolCookieRecord].self, from: cookieData) else {
            throw accountStoreError("The saved native App Store session is unavailable. Sign in again in Settings → Account.")
        }
        return NativeStoreSession(
            hardwareID: stored["nativeHardwareAddress"] as? String ?? "",
            keychain: keychain,
            cookies: cookies
        )
    }

    private func persistNativeStoreState(keychain: [String: String], cookies: [NativeIPAToolCookieRecord]) throws {
        guard !keychain.isEmpty else { return }
        var updated = AppleAccountVault.load() ?? savedAccount
        updated["nativeKeychain"] = keychain
        if let encodedCookies = try? JSONEncoder().encode(cookies) {
            updated["nativeCookies"] = encodedCookies.base64EncodedString()
            let archivedCookies = NativeIPAToolBridge.cookies(from: cookies)
            updated["authCookies"] = NSKeyedArchiver.archivedData(withRootObject: archivedCookies).base64EncodedString()
        }
        try AppleAccountVault.save(updated)
        savedAccount = updated
    }

    private func accountStoreError(_ message: String) -> NSError {
        NSError(domain: "AppManager.AppleAccountStore", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func restoreSavedAccount() {
        if FileManager.default.fileExists(atPath: AppleAccountVault.authInfoURL.path) {
            guard let saved = AppleAccountVault.load() else {
                errorMessage = "The saved Apple account could not be unlocked. Please sign in again."
                return
            }
            savedAccount = saved
            email = saved["appleId"] as? String ?? ""
            password = saved["password"] as? String ?? ""
            accountName = saved["accountName"] as? String ?? ""
            accountEmail = saved["accountEmail"] as? String ?? email
            requiresVerificationCode = (saved["nativeAuthPending2FA"] as? Bool) ?? false
            isSignedIn = (saved["nativeAuthVersion"] as? Int) == 1
                && saved["nativeAccount"] != nil
                && !requiresVerificationCode
            return
        }

        do {
            try AppleAccountVault.ensureKey()
        } catch {
            errorMessage = "Could not initialize secure Apple account storage: \(error.localizedDescription)"
        }
    }

    private static func deviceIdentifier() -> String {
        let key = "AppManager.ipatool.deviceIdentifier"
        if let existing = UserDefaults.standard.string(forKey: key), !existing.isEmpty {
            return existing
        }
        let value = UIDevice.current.identifierForVendor?.uuidString ?? UUID().uuidString
        UserDefaults.standard.set(value, forKey: key)
        return value
    }
}

/// Uses the same Secure Enclave ECIES storage pattern as PancakeStore, but with
/// an App Manager-specific key tag and auth file so the two apps stay isolated.
private enum AppleAccountVault {
    private static let keyTag = Data("com.ceoca.AppManager.apple-account.key".utf8)
    static let authInfoURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("appstore-authinfo", isDirectory: false)

    static func ensureKey() throws {
        if privateKey() != nil { return }
        let access = SecAccessControlCreateWithFlags(
            kCFAllocatorDefault,
            kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
            [.privateKeyUsage],
            nil
        )
        guard let access else {
            throw vaultError("Could not create Secure Enclave access control.")
        }
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecAttrTokenID as String: kSecAttrTokenIDSecureEnclave,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: keyTag,
                kSecAttrAccessControl as String: access
            ]
        ]
        var error: Unmanaged<CFError>?
        guard SecKeyCreateRandomKey(attributes as CFDictionary, &error) != nil else {
            let description = (error?.takeRetainedValue() as Error?)?.localizedDescription
                ?? "Secure Enclave key generation failed."
            throw vaultError(description)
        }
    }

    static func save(_ object: [String: Any]) throws {
        try ensureKey()
        let json = try JSONSerialization.data(withJSONObject: object, options: [])
        let base64 = json.base64EncodedString()
        guard let privateKey = privateKey(),
              let publicKey = SecKeyCopyPublicKey(privateKey) else {
            throw vaultError("Secure Enclave key was not found.")
        }
        var error: Unmanaged<CFError>?
        guard let encrypted = SecKeyCreateEncryptedData(
            publicKey,
            .eciesEncryptionCofactorVariableIVX963SHA256AESGCM,
            Data(base64.utf8) as CFData,
            &error
        ) else {
            let description = (error?.takeRetainedValue() as Error?)?.localizedDescription
                ?? "Could not encrypt Apple account information."
            throw vaultError(description)
        }
        try (encrypted as Data).write(to: authInfoURL, options: .atomic)
    }

    static func delete() {
        try? FileManager.default.removeItem(at: authInfoURL)
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrApplicationTag as String: keyTag
        ]
        SecItemDelete(query as CFDictionary)
    }

    static func load() -> [String: Any]? {
        guard let encrypted = try? Data(contentsOf: authInfoURL),
              let privateKey = privateKey() else { return nil }
        var error: Unmanaged<CFError>?
        guard let decrypted = SecKeyCreateDecryptedData(
            privateKey,
            .eciesEncryptionCofactorVariableIVX963SHA256AESGCM,
            encrypted as CFData,
            &error
        ),
        let base64 = String(data: decrypted as Data, encoding: .utf8),
        let json = Data(base64Encoded: base64),
        let object = try? JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            return nil
        }
        return object
    }

    private static func privateKey() -> SecKey? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrApplicationTag as String: keyTag,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess else { return nil }
        return (result as! SecKey)
    }

    private static func vaultError(_ message: String) -> NSError {
        NSError(domain: "AppManager.AppleAccountVault", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
