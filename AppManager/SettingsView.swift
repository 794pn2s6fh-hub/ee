import SwiftUI
import UIKit
import PartyUI

struct SettingsView: View {
    @ObservedObject var pairing: PairingStore
    @ObservedObject var account: AppleAccountStore
    @ObservedObject var artifacts: DowngradeArtifactStore

    @Environment(\.isSceneCaptured) private var isSceneCaptured
    @State private var showPairingImporter = false
    @State private var showSignOutConfirmation = false
    @State private var shareItem: IPAExportShareItem?
    @State private var dataError: String?

    @AppStorage("autoCleanIPAs") private var autoCleanIPAs = false
    @AppStorage("hideAccount") private var hideAccount = false
    @AppStorage("showAppGroups") private var showAppGroups = true

    private var settingsAlertMessage: String {
        account.errorMessage ?? pairing.alertMessage ?? ""
    }

    private var creditsFooter: AttributedString {
        var prefix = AttributedString("This app was made by ")
        prefix.foregroundColor = .secondary

        var author = AttributedString("ceoca")
        author.foregroundColor = AppTheme.accent
        author.link = URL(string: "https://t.me/usrlibexec")

        var suffix = AttributedString(".")
        suffix.foregroundColor = .secondary
        return prefix + author + suffix
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LogView()
                        .modifier(TerminalPlatter())
                } header: {
                    HeaderLabel("Logs", symbol: "terminal")
                }

                if !hideAccount {
                    Section {
                        if account.isSignedIn {
                            Text(account.accountName.isEmpty ? account.accountEmail : account.accountName)
                                .foregroundStyle(.primary)

                            Text(isSceneCaptured ? "" : account.accountEmail)
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)

                            // Keep the same completed sign-in row used by the
                            // original account screen: disabled label + native
                            // green confirmation checkmark.
                            Button {} label: {
                                HStack {
                                    Text("Sign In")
                                    Spacer()
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.green)
                                }
                                .contentShape(Rectangle())
                            }
                            .disabled(true)
                        } else {
                            TextField("Apple ID", text: $account.email)
                                .keyboardType(.emailAddress)
                                .textContentType(.username)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .disabled(account.isProcessing)

                            SecureField("Password", text: $account.password)
                                .textContentType(.password)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .disabled(account.isProcessing)

                            if account.requiresVerificationCode {
                                TextField("Code", text: $account.verificationCode)
                                    .keyboardType(.numberPad)
                                    .textContentType(.oneTimeCode)
                                    .autocorrectionDisabled()
                                    .disabled(account.isProcessing)
                            }

                            Button {
                                Task { await account.signIn() }
                            } label: {
                                Text(account.isProcessing ? "Processing.." : (account.requiresVerificationCode ? "Continue" : "Sign In"))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .disabled(account.isProcessing)
                        }
                    } header: {
                        HeaderLabel("Account", symbol: "person")
                    } footer: {
                        Text("This may take a while. Please do not leave app while signing in.")
                    }
                }

                Section {
                    Button {
                        showPairingImporter = true
                    } label: {
                        HStack {
                            if pairing.hasPairingFile {
                                // Do not assign a foreground color here. The
                                // disabled List button supplies the native
                                // muted color, matching the original patch.
                                Text("Import Pairing File")
                            } else {
                                Text("Import Pairing File")
                                    .foregroundStyle(AppTheme.accent)
                            }
                            Spacer()
                            if pairing.hasValidPairing {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(.green)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .disabled(pairing.hasPairingFile)

                    Button(role: .destructive) {
                        pairing.deletePairingFile()
                    } label: {
                        Text("Delete Pairing File")
                    }
                    .disabled(!pairing.hasPairingFile)
                } header: {
                    HeaderLabel("Pairing", symbol: "doc.text")
                }

                Section {
                    Toggle("Auto-Clean .ipa's", isOn: $autoCleanIPAs)
                    Toggle("Hide Account", isOn: $hideAccount)
                    Toggle("Show App Groups", isOn: $showAppGroups)
                } header: {
                    HeaderLabel("Preferences", symbol: "gear")
                }

                Section {
                    Button {
                        do {
                            let url = try artifacts.makeExportCopy()
                            artifacts.setShareSheetPresented(true)
                            shareItem = IPAExportShareItem(url: url)
                        } catch {
                            dataError = error.localizedDescription
                        }
                    } label: {
                        Text("Export Last Downgraded")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .disabled(!artifacts.hasLastDowngradedIPA)

                    Button {
                        do {
                            try artifacts.cleanTemporaryIPAs()
                        } catch {
                            dataError = error.localizedDescription
                        }
                    } label: {
                        Text("Clean .ipa's")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    Button {
                        Task { await account.refreshLogin() }
                    } label: {
                        Text("Refresh Login")
                    }

                    Button(role: .destructive) {
                        showSignOutConfirmation = true
                    } label: {
                        Text("Sign Out")
                    }
                } header: {
                    HeaderLabel("Data", symbol: "loupe")
                }

                Section {
                    LinkCreditCell(
                        image: Image("CreditJailbreakParty"),
                        name: "jailbreak.party",
                        description: "PancakeStore and PartyUI",
                        url: "https://github.com/jailbreakdotparty"
                    )
                    LinkCreditCell(
                        image: Image("CreditCelloSerenity"),
                        name: "CelloSerenity",
                        description: "StikDebug & mobile_installation_proxy",
                        url: "https://github.com/CelloSerenity"
                    )
                    LinkCreditCell(
                        image: Image("CreditMajd"),
                        name: "Majd",
                        description: "ipatool",
                        url: "https://github.com/majd"
                    )
                } header: {
                    HeaderLabel("Credits", symbol: "heart.fill")
                } footer: {
                    Text(creditsFooter)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.large)
            .onChange(of: dataError) { _, message in
                guard let message else { return }
                AppManagerAlertPresenter.presentOK(title: "Data", message: message) {
                    dataError = nil
                }
            }
            .onChange(of: showSignOutConfirmation) { _, shouldShow in
                guard shouldShow else { return }
                AppManagerAlertPresenter.present(
                    title: "Do you want to Sign Out?",
                    message: "This will Sign Out you from this app.",
                    actions: [
                        .init("Cancel", style: .cancel) { showSignOutConfirmation = false },
                        .init("Confirm", style: .default) {
                            showSignOutConfirmation = false
                            account.signOut()
                        }
                    ]
                )
            }
            .onChange(of: settingsAlertMessage) { _, message in
                guard !message.isEmpty else { return }
                AppManagerAlertPresenter.presentOK(title: "Settings", message: message) {
                    pairing.alertMessage = nil
                    account.errorMessage = nil
                }
            }
            .fileImporter(
                isPresented: $showPairingImporter,
                allowedContentTypes: [.propertyList, .data],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first {
                        pairing.importPairingFile(from: url)
                    }
                case .failure(let error):
                    pairing.alertMessage = "Import cancelled or failed: \(error.localizedDescription)"
                }
            }
            .sheet(item: $shareItem, onDismiss: {
                artifacts.setShareSheetPresented(false)
            }) { item in
                IPAActivityViewController(activityItems: [item.url])
            }
        }
    }
}

private struct IPAExportShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

private struct IPAActivityViewController: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
