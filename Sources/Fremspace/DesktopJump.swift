import AppKit

/// Shows a desktop that has no window to give the keyboard to. macOS has no call for "show this
/// desktop"; it shows the desktop of the window that takes the keyboard. So a window of Fremspace's
/// own, of one transparent point, is sent to the desktop and made key, then closed.
enum DesktopJump {
    private final class Helper: NSPanel {
        override var canBecomeKey: Bool { true }
    }

    private static var helper: NSPanel?

    /// Shows a desktop and answers as soon as it is there, and `until` holds: a step of
    /// `WindowCarrier`, which gives the keyboard back at the end of all of them.
    static func flip(to sid: UInt64, until arrived: @escaping () -> Bool = { true }, completion: @escaping (Bool) -> Void) {
        func isThere() -> Bool { Spaces.managed().displays.contains { $0.current == sid } && arrived() }
        guard let uuid = Spaces.managed().desktop(ofSpace: sid)?.displayUUID,
              let display = Displays.connected().first(where: { $0.uuid == uuid }), let window = makeHelper(on: display) else {
            return completion(false)
        }
        SpaceMover.send(UInt32(window.windowNumber), toSpace: sid, lookEvery: SpaceMover.eagerPollInterval) { sent in
            func finish(_ shown: Bool) {
                window.close()
                // The next desktop is shown for a window that takes the keyboard: macOS is given the
                // time to see this one gone.
                DispatchQueue.main.asyncAfter(deadline: .now() + (shown ? 0.1 : 0.4)) { completion(shown) }
            }
            guard sent else { return finish(false) }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            let deadline = Date().addingTimeInterval(1.2)
            func look() {
                if isThere() { return finish(true) }
                if Date() >= deadline { return finish(false) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.02, execute: look)
            }
            look()
        }
    }

    /// Fremspace's own window of one transparent point, on a display.
    private static func makeHelper(on display: Displays.Connected) -> NSPanel? {
        guard let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) else { return nil }
        let centre = NSPoint(x: display.frameAX.midX, y: primary.frame.height - display.frameAX.midY)
        let window = Helper(contentRect: NSRect(origin: centre, size: NSSize(width: 1, height: 1)), styleMask: [.borderless],
                            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.orderFrontRegardless()
        return window
    }

    /// `completion(true)` once the display shows the desktop.
    static func show(spaceID sid: UInt64, on display: Displays.Connected, completion: ((Bool) -> Void)? = nil) {
        helper?.close()
        guard let window = makeHelper(on: display) else {
            completion?(false)
            return
        }
        helper = window
        let before = NSWorkspace.shared.frontmostApplication
        SpaceMover.send(UInt32(window.windowNumber), toSpace: sid) { arrived in
            guard arrived else {
                Log.app.error("desktop jump: the helper window did not reach space \(sid)")
                window.close()
                completion?(false)
                return
            }
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                let shown = Spaces.managed().displays.first(where: { $0.uuid == display.uuid })?.current == sid
                window.close()
                if helper === window { helper = nil }
                // Fremspace has nothing to show there: the keyboard goes back to an app.
                if NSApp.isActive, NSApp.keyWindow == nil {
                    NSApp.hide(nil)
                    if !shown { before?.activate() }
                }
                Log.app.info("desktop jump to space \(sid): \(shown ? "shown" : "not shown", privacy: .public)")
                completion?(shown)
            }
        }
    }
}
