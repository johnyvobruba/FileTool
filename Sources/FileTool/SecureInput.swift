import AppKit
import Carbon.HIToolbox      // zvlášť od SwiftUI – Carbon má vlastní Button apod.

/// Dokud je heslo zobrazené jako text a okno je aktivní, zapne macOS „Secure Event Input“ – jiné programy pak
/// nemohou číst stisky kláves (skryté pole NSSecureTextField to dělá samo). Mimo aktivní okno se vždy vypne.
final class SecureInputGuard: NSView {
    private var on = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let nc = NotificationCenter.default
        for n in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            nc.removeObserver(self, name: n, object: nil)
            if let w = window { nc.addObserver(self, selector: #selector(changed(_:)), name: n, object: w) }
        }
        apply(window?.isKeyWindow == true)
    }

    @objc private func changed(_ n: Notification) { apply(n.name == NSWindow.didBecomeKeyNotification) }

    private func apply(_ v: Bool) {
        guard v != on else { return }
        on = v
        if v { EnableSecureEventInput() } else { DisableSecureEventInput() }
    }
}
