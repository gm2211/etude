import SwiftUI
import SafariServices

/// A provider's sign-in page inside the app. The app has to stay in front while the user signs in: the provider
/// redirects to a listener on this device that only runs while the app does. The sheet closes by itself when the
/// sign-in finishes or fails (`AIHub.browserPage` goes back to nil). For device-code sign-ins (Grok) the code to enter
/// is shown above the page with a Copy button.
struct SignInBrowser: View {
    let page: SignInPage
    var hub: AIHub = .shared
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Sign in to \(page.provider.displayName)").font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.ink)
                    Text(page.url.host() ?? page.url.absoluteString).font(.system(size: 12)).foregroundStyle(Theme.ink3).lineLimit(1)
                }
                Spacer(minLength: 8)
                Button("Done") { dismiss() }.font(.system(size: 15, weight: .semibold))
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            if let code = hub.deviceCode[page.provider] {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Enter this code on the page").font(.system(size: 12)).foregroundStyle(Theme.ink3)
                        Text(code).font(.mono(26, weight: .semibold)).foregroundStyle(Theme.ink).textSelection(.enabled)
                    }
                    Spacer(minLength: 8)
                    Button(copied ? "Copied" : "Copy") {
                        Pasteboard.setString(code)
                        copied = true
                    }
                    .buttonStyle(QuietButtonStyle())
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(Theme.surface2)
            }
            Divider()
            SafariView(url: page.url)
                .ignoresSafeArea(edges: .bottom)
        }
        .background(Theme.surface)
    }
}

private struct SafariView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let c = SFSafariViewController(url: url)
        c.dismissButtonStyle = .close
        return c
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}
}
