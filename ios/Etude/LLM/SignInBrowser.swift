import SwiftUI
import SafariServices

/// A provider's sign-in page inside the app, in Safari's own sheet (it must be presented, not embedded). The app has
/// to stay in front while the user signs in: the provider redirects to a listener on this device that only runs while
/// the app does. Driven by `AIHub.browserPage`: the page opens when it is set and closes by itself when the sign-in
/// finishes or fails (it goes back to nil); closing the page by hand clears it. A device-code sign-in (Grok) opens
/// the page with the code filled in; Settings › AI shows it large with a Copy button too.
@MainActor
enum SignInBrowser {
    private static weak var current: SFSafariViewController?
    private static let delegate = Delegate()

    static func show(_ page: SignInPage?) {
        if let c = current {
            current = nil
            if c.presentingViewController != nil { c.dismiss(animated: page == nil) }
        }
        guard let page, let top = topController() else { return }
        let c = SFSafariViewController(url: page.url)
        c.dismissButtonStyle = .done
        c.delegate = delegate
        c.modalPresentationStyle = .pageSheet
        current = c
        top.present(c, animated: true)
    }

    private static func topController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        var top = scene?.keyWindow?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }

    private final class Delegate: NSObject, SFSafariViewControllerDelegate {
        func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
            MainActor.assumeIsolated {
                if SignInBrowser.current === controller { SignInBrowser.current = nil }
                AIHub.shared.browserPage = nil
            }
        }
    }
}
