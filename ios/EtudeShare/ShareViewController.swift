import UIKit

/// The share sheet's "Étude" entry. It shows a small card, copies the shared item into the App Group inbox, asks the
/// app to open, and finishes. The app does the actual reading and shows its usual import confirmation.
@objc(ShareViewController)
final class ShareViewController: UIViewController {
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let titleLabel = UILabel()
    private let detailLabel = UILabel()
    private let doneButton = UIButton(type: .system)

    // The app's palette (Assets.xcassets/Colors) without the asset catalog.
    private static func color(light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat)) -> UIColor {
        UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(red: dark.0, green: dark.1, blue: dark.2, alpha: 1)
            : UIColor(red: light.0, green: light.1, blue: light.2, alpha: 1) }
    }
    private let bg = color(light: (0.9255, 0.9333, 0.9137), dark: (0.0588, 0.0784, 0.0745))
    private let surface = color(light: (0.9725, 0.9725, 0.9608), dark: (0.0902, 0.1137, 0.1059))
    private let ink = color(light: (0.0941, 0.1255, 0.1176), dark: (0.9059, 0.9255, 0.9137))
    private let ink2 = color(light: (0.2627, 0.3098, 0.2941), dark: (0.7137, 0.7569, 0.7373))
    private let accent = color(light: (0.1137, 0.2314, 0.2118), dark: (0.8471, 0.6471, 0.2471))
    private let accentInk = color(light: (0.9569, 0.9686, 0.9608), dark: (0.0902, 0.0667, 0.0392))

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor.black.withAlphaComponent(0.35)
        buildCard()
        Task { await run() }
    }

    private func buildCard() {
        let card = UIView()
        card.backgroundColor = surface
        card.layer.cornerRadius = 16
        card.layer.cornerCurve = .continuous
        card.layer.borderWidth = 1
        card.layer.borderColor = ink2.withAlphaComponent(0.2).cgColor
        card.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.text = "Opening in \u{00C9}tude\u{2026}"
        titleLabel.font = UIFont(descriptor: UIFont.systemFont(ofSize: 22).fontDescriptor.withDesign(.serif) ?? UIFont.systemFont(ofSize: 22).fontDescriptor, size: 22)
        titleLabel.textColor = ink
        titleLabel.textAlignment = .center
        titleLabel.numberOfLines = 0

        detailLabel.font = .preferredFont(forTextStyle: .subheadline)
        detailLabel.textColor = ink2
        detailLabel.textAlignment = .center
        detailLabel.numberOfLines = 0
        detailLabel.isHidden = true

        spinner.color = accent
        spinner.startAnimating()

        var config = UIButton.Configuration.filled()
        config.title = "Done"
        config.baseBackgroundColor = accent
        config.baseForegroundColor = accentInk
        config.cornerStyle = .capsule
        doneButton.configuration = config
        doneButton.isHidden = true
        doneButton.addAction(UIAction { [weak self] _ in self?.finish() }, for: .touchUpInside)

        let stack = UIStackView(arrangedSubviews: [spinner, titleLabel, detailLabel, doneButton])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        view.addSubview(card)

        NSLayoutConstraint.activate([
            card.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            card.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            card.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            card.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 24),
            card.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -24),
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: 24),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -24),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -24),
        ])
        // Fixed width when there is room, so the card does not shrink to the label.
        let width = card.widthAnchor.constraint(equalToConstant: 320)
        width.priority = .defaultHigh
        width.isActive = true
    }

    // MARK: Hand-over

    private func run() async {
        let items = (extensionContext?.inputItems as? [NSExtensionItem]) ?? []
        guard let payload = await ShareLoader.load(from: items) else {
            return fail("Nothing in this share could be imported.", canRetry: false)
        }
        guard let dir = ShareInbox.directory() else {
            return fail("\u{00C9}tude's shared storage isn't available.", canRetry: false)
        }
        let manifest: ShareManifest
        do {
            manifest = try ShareInbox.write(kind: payload.kind, payload: payload.data, originalName: payload.originalName, in: dir)
        } catch {
            return fail("The item could not be saved.", canRetry: false)
        }
        guard let url = URL(string: "etude://import?id=\(manifest.id)"), await openApp(url) else {
            return fail("Open \u{00C9}tude to finish importing.", canRetry: true)
        }
        finish()
    }

    /// A share extension has no public API to open its app; the documented-enough route is the `UIApplication` further up
    /// the responder chain.
    private func openApp(_ url: URL) async -> Bool {
        var responder: UIResponder? = self
        while let r = responder {
            if let app = r as? UIApplication {
                return await withCheckedContinuation { cont in
                    app.open(url, options: [:]) { cont.resume(returning: $0) }
                }
            }
            responder = r.next
        }
        return false
    }

    private func fail(_ message: String, canRetry: Bool) {
        spinner.stopAnimating()
        spinner.isHidden = true
        titleLabel.text = canRetry ? "Saved for \u{00C9}tude" : "Couldn't share"
        detailLabel.text = message
        detailLabel.isHidden = false
        doneButton.isHidden = false
    }

    private func finish() {
        extensionContext?.completeRequest(returningItems: nil)
    }
}
