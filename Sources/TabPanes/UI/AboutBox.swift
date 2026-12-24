import AppKit
import TabPanesCore

/// AppKit's own About box, reached from the status menu and from Settings › General.
///
/// The icon, name and version are read from the bundle's `Info.plist`, so there is nothing
/// of them here to keep in step. What we add is the license and the links.
final class AboutBox {
    func show() {
        // Activate first: an agent is rarely the active app, and the panel is ordered front
        // for the active app only.
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [
            .credits: credits,
            // The build number, which is always the version again: "0.4.0 (0.4.0)".
            .version: "",
            // The plist's copyright line, for Finder's Get Info, says what the credits do.
            .init(rawValue: "Copyright"): "",
        ])
    }

    private var credits: NSAttributedString {
        let text = NSMutableAttributedString(string: "Free software under the ")
        text.append(link("GNU GPL v3", AppLinks.license))
        text.append(NSAttributedString(string: "\n\n"))
        text.append(link("Website", AppLinks.website))
        text.append(NSAttributedString(string: " · "))
        text.append(link("Source Code", AppLinks.sourceCode))
        text.append(NSAttributedString(string: " · "))
        text.append(link("Support", AppLinks.support))

        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineSpacing = 3
        text.addAttributes([
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: style,
        ], range: NSRange(location: 0, length: text.length))
        return text
    }

    private func link(_ title: String, _ url: URL) -> NSAttributedString {
        NSAttributedString(string: title, attributes: [.link: url])
    }
}
