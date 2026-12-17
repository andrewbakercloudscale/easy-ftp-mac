import AppKit
import EasyFTPCore

/// "Share with a friend": an install message through the Mac's own share menu (Messages,
/// Mail, WhatsApp, AirDrop, Notes and anything else that takes text).
@MainActor
enum ShareApp {
    /// Always the newest release, under a name that never changes: signed by Apple and
    /// notarised, so it opens with no warnings.
    nonisolated static let downloadURL = "https://github.com/\(Updater.repo)/releases/latest/download/CloudScale-Easy-FTP.zip"
    nonisolated static let subject = "CloudScale Easy FTP: a free file transfer app for your Mac"

    nonisolated static var message: String {
        """
        I've been using CloudScale Easy FTP, a free Mac app for moving files to and from servers and cloud storage: SFTP, SCP, FTPS, FTP, S3 and WebDAV. Your Mac on the left, the server on the right, drag files across. Passwords stay in your Keychain and there is no tracking.

        To install it (macOS 14 or later, Apple silicon):
        1. Download it: \(downloadURL)
        2. Open the download and drag CloudScale Easy FTP onto Applications.
        3. Open it from Applications. It is signed and checked by Apple, so it opens without warnings.

        After that it tells you when there is an update and installs it with one click.

        More, and the source code: https://github.com/\(Updater.repo)
        """
    }

    /// Where IT serves updates from its own feed, the app is managed: the message would point
    /// colleagues at GitHub instead, so the option is not offered.
    static var available: Bool { Updater.source == .gitHub }

    private static let delegate = PickerDelegate()

    /// Opens the share menu under the mouse, in the window that was clicked.
    static func show() {
        guard available else { return }
        guard let window = NSApp.keyWindow ?? NSApp.windows.first(where: \.isVisible), let view = window.contentView else { return }
        let point = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let picker = NSSharingServicePicker(items: [message])
        picker.delegate = delegate
        picker.show(relativeTo: NSRect(x: point.x, y: point.y, width: 1, height: 1), of: view, preferredEdge: .minY)
    }

    private final class PickerDelegate: NSObject, NSSharingServicePickerDelegate {
        // macOS's share menu has no Copy for plain text; put one first, for pasting anywhere
        // (WhatsApp, Slack, Teams) that is not in the list.
        func sharingServicePicker(_ picker: NSSharingServicePicker, sharingServicesForItems items: [Any],
                                  proposedSharingServices proposed: [NSSharingService]) -> [NSSharingService] {
            let image = NSImage(systemSymbolName: "doc.on.doc", accessibilityDescription: "Copy") ?? NSImage()
            let copy = NSSharingService(title: "Copy to Clipboard", image: image, alternateImage: nil) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(ShareApp.message, forType: .string)
            }
            return [copy] + proposed
        }

        // Mail and others take a subject line.
        func sharingServicePicker(_ picker: NSSharingServicePicker, didChoose service: NSSharingService?) {
            service?.subject = ShareApp.subject
        }
    }
}
