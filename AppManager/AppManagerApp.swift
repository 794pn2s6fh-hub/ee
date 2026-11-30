import SwiftUI
import UIKit
import Darwin

var pipe = Pipe()
var sema = DispatchSemaphore(value: 0)

@main
struct AppManagerApp: App {
    @StateObject private var pairing = PairingStore()
    @StateObject private var inventory = AppInventoryStore()
    @StateObject private var account = AppleAccountStore()

    init() {
        // Match PancakeStore LE: capture stdout so Swift and the embedded
        // ipatool bridge write into the in-app log stream.
        setvbuf(stdout, nil, _IONBF, 0)
        dup2(pipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO)
    }

    var body: some Scene {
        WindowGroup {
            RootTabView(pairing: pairing, inventory: inventory, account: account)
                .tint(AppTheme.accent)
        }
    }
}

enum AppTheme {
    // #DB38F2
    static let accent = Color(red: 219.0 / 255.0, green: 56.0 / 255.0, blue: 242.0 / 255.0)
}


/// Presents the app's informational/confirmation alerts with the same native
/// UIAlertController tint used by the working Downgrade version picker.
@MainActor
enum AppManagerAlertPresenter {
    struct Action {
        let title: String
        let style: UIAlertAction.Style
        let handler: (() -> Void)?

        init(_ title: String, style: UIAlertAction.Style = .default, handler: (() -> Void)? = nil) {
            self.title = title
            self.style = style
            self.handler = handler
        }
    }

    static func present(title: String, message: String, actions: [Action]) {
        guard let presenter = topViewController() else { return }

        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        for item in actions {
            alert.addAction(UIAlertAction(title: item.title, style: item.style) { _ in
                item.handler?()
            })
        }

        // This is the same line used by Downgrade's version picker. SwiftUI
        // .tint modifiers on Alert buttons were still inheriting AppTheme.accent.
        alert.view.tintColor = .label
        presenter.present(alert, animated: true)
    }

    static func presentOK(title: String, message: String, onOK: @escaping () -> Void) {
        present(title: title, message: message, actions: [
            Action("OK", style: .default, handler: onOK)
        ])
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.first(where: { $0.activationState == .foregroundActive })?
            .windows.first(where: \.isKeyWindow)
        var controller = window?.rootViewController
        while let presented = controller?.presentedViewController {
            controller = presented
        }
        return controller
    }
}
