import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// The few places where the Mac and iOS apps need different system types. Everything else is shared SwiftUI.

#if os(macOS)
typealias PlatformImage = NSImage
#else
typealias PlatformImage = UIImage
#endif

extension PlatformImage {
    /// The bitmap, for the board recognizer.
    var cgImageValue: CGImage? {
        #if os(macOS)
        cgImage(forProposedRect: nil, context: nil, hints: nil)
        #else
        if let cg = cgImage { return cg }
        // Images backed by CIImage (some pasteboard and Photos images): draw them once.
        let r = UIGraphicsImageRenderer(size: size)
        return r.image { _ in draw(at: .zero) }.cgImage
        #endif
    }

    static func load(contentsOf url: URL) -> PlatformImage? {
        #if os(macOS)
        NSImage(contentsOf: url)
        #else
        (try? Data(contentsOf: url)).flatMap { UIImage(data: $0) }
        #endif
    }

    static func from(cgImage: CGImage) -> PlatformImage {
        #if os(macOS)
        NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        #else
        UIImage(cgImage: cgImage)
        #endif
    }
}

extension Image {
    init(platformImage: PlatformImage) {
        #if os(macOS)
        self.init(nsImage: platformImage)
        #else
        self.init(uiImage: platformImage)
        #endif
    }
}

extension Color {
    /// A colour that follows light and dark mode (sRGB components).
    init(light: (Double, Double, Double), dark: (Double, Double, Double)) {
        #if os(macOS)
        self.init(nsColor: NSColor(name: nil) { appearance in
            let c = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1)
        })
        #else
        self.init(uiColor: UIColor { traits in
            let c = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
        })
        #endif
    }
}

/// The general pasteboard. On iOS reading it shows the system paste prompt, so it is only read on an explicit Paste.
@MainActor
enum Pasteboard {
    static func setString(_ s: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        #else
        UIPasteboard.general.string = s
        #endif
    }

    static var string: String? {
        #if os(macOS)
        NSPasteboard.general.string(forType: .string)
        #else
        UIPasteboard.general.string
        #endif
    }

    static var image: PlatformImage? {
        #if os(macOS)
        NSImage(pasteboard: .general)
        #else
        UIPasteboard.general.image
        #endif
    }

    /// A web link on the pasteboard (iOS copies links as URLs, not text).
    static var url: URL? {
        #if os(macOS)
        nil
        #else
        UIPasteboard.general.url
        #endif
    }
}

enum Platform {
    /// The app's name as its sentences use it.
    static var appName: String {
        #if os(macOS)
        "Chess Lens"
        #else
        "Étude"
        #endif
    }

    /// "Mac", "iPhone" or "iPad", for the few sentences that name the device.
    @MainActor static var deviceName: String {
        #if os(macOS)
        "Mac"
        #else
        UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #endif
    }

    /// Opens a URL with the system (browser, Settings).
    @MainActor static func open(_ url: URL) {
        #if os(macOS)
        NSWorkspace.shared.open(url)
        #else
        UIApplication.shared.open(url)
        #endif
    }

    static var isMac: Bool {
        #if os(macOS)
        true
        #else
        false
        #endif
    }
}

#if !os(macOS)
/// SwiftUI's macOS-only styles, mapped to their nearest iOS look so shared views keep one spelling.
extension ToggleStyle where Self == CheckboxToggleStyle {
    static var checkbox: CheckboxToggleStyle { CheckboxToggleStyle() }
}

/// A square check box with its label, like the Mac's.
struct CheckboxToggleStyle: ToggleStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 5) {
                Image(systemName: configuration.isOn ? "checkmark.square.fill" : "square")
                    .foregroundStyle(configuration.isOn ? Theme.accent : Theme.ink3)
                configuration.label.foregroundStyle(Theme.ink)
            }
            .opacity(enabled ? 1 : 0.45)
            .frame(minHeight: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

extension PrimitiveButtonStyle where Self == BorderlessButtonStyle {
    /// Links are plain tinted text buttons on iOS.
    static var link: BorderlessButtonStyle { BorderlessButtonStyle() }
}

extension View {
    /// The Mac's Escape handler; on iOS the views have their own close buttons.
    func onExitCommand(perform action: (() -> Void)?) -> some View { self }
    func navigationSubtitle(_ s: String) -> some View { self }
}
#endif

extension EnvironmentValues {
    /// A narrow layout: an iPhone in portrait, or a sheet or split-screen pane on iPad. Always false on the Mac.
    var isCompactWidth: Bool {
        #if os(iOS)
        horizontalSizeClass == .compact
        #else
        false
        #endif
    }
}

extension View {
    /// A popover under its button. On an iPhone, tall content (`sheetOnPhone`) becomes a scrollable sheet with
    /// medium and large detents; short content stays a popover sized to it.
    @ViewBuilder
    func panelPopover<Content: View>(isPresented: Binding<Bool>, sheetOnPhone: Bool = false,
                                     @ViewBuilder content: @escaping () -> Content) -> some View {
        #if os(macOS)
        popover(isPresented: isPresented, arrowEdge: .bottom, content: content)
        #else
        popover(isPresented: isPresented, arrowEdge: .bottom) {
            if sheetOnPhone {
                ScrollView { content() }
                    .presentationCompactAdaptation(.sheet)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .presentationBackground(Theme.surface)
            } else {
                content().presentationCompactAdaptation(.popover)
            }
        }
        #endif
    }
}
