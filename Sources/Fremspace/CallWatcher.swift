import AppKit
import ApplicationServices
import FremspaceCore

/// Sends call windows to native full screen when the call starts, for the apps turned on in the
/// general settings (`Config.fullScreenCalls`). A window is sent once: taken out of full screen by
/// hand, it stays out. "Once" is once it got there: a request the app dropped is made again.
final class CallWatcher {
    /// Whether calls of this app go to full screen now (false while paused or not running).
    var wants: (String) -> Bool = { _ in false }

    private let windows: AXWindows
    private var sent: Set<UInt32> = []
    private var pending: Set<UInt32> = []
    /// The requests made for each window not yet seen in full screen.
    private var asked: [UInt32: Int] = [:]

    init(windows: AXWindows) {
        self.windows = windows
    }

    /// Something happened to this window (it appeared, its title changed, it came to the front):
    /// looks now and a little later, since the call controls come after the window and its title.
    func check(_ id: UInt32) {
        guard !sent.contains(id), !pending.contains(id) else { return }
        guard let (info, _) = windows.window(id: id), callWindowMarker(bundleID: info.bundleID) != nil,
              wants(info.bundleID) else { return }
        pending.insert(id)
        let delays = [0.2, 1.0, 2.5, 5.0]
        for (index, delay) in delays.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.pending.contains(id) else { return }
                if self.look(id) || index == delays.count - 1 { self.pending.remove(id) }
            }
        }
    }

    func forget(_ id: UInt32) {
        sent.remove(id)
        pending.remove(id)
        asked[id] = nil
    }

    /// True when the window was dealt with (sent, or already full screen).
    private func look(_ id: UInt32) -> Bool {
        guard let (info, element) = windows.window(id: id), let marker = callWindowMarker(bundleID: info.bundleID),
              wants(info.bundleID) else { return false }
        // The small call monitor and the sharing toolbar are not standard resizable windows.
        guard info.isStandard, !info.isFixedSize, !info.isMinimized else { return false }
        if info.isFullScreen {
            sent.insert(id)
            return true
        }
        // Never under a drag.
        guard NSEvent.pressedMouseButtons & 1 == 0 else { return false }
        guard inCall(info, element, marker) else { return false }
        sent.insert(id)
        ask(id, element, bundleID: info.bundleID)
        return true
    }

    private func inCall(_ info: WindowInfo, _ element: AXUIElement, _ marker: CallMarker) -> Bool {
        switch marker {
        case .control(let identifier): return windows.containsDOMIdentifier(identifier, in: element)
        case .titlePrefix: return isCallWindow(title: info.title, marker: marker) == true
        }
    }

    /// Asks, and looks again a little later: a request can be dropped (see `callFullScreenStep`).
    private func ask(_ id: UInt32, _ element: AXUIElement, bundleID: String) {
        let count = (asked[id] ?? 0) + 1
        asked[id] = count
        let done = windows.enterFullScreen(element)
        Log.windows.info("call window \(id) of \(bundleID, privacy: .public): full screen \(done ? "asked" : "refused", privacy: .public) (\(count))")
        confirm(id, after: callFullScreenChecks[min(count, callFullScreenChecks.count) - 1])
    }

    private func confirm(_ id: UInt32, after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            // Forgotten meanwhile: the window is gone.
            guard let self, let count = self.asked[id] else { return }
            guard let (info, element) = self.windows.window(id: id), let marker = callWindowMarker(bundleID: info.bundleID),
                  self.wants(info.bundleID) else { return self.asked[id] = nil }
            switch callFullScreenStep(isFullScreen: info.isFullScreen, asked: count) {
            case .done:
                self.asked[id] = nil
            case .askAgain:
                // Never under a drag: looked at again once the button is up.
                guard NSEvent.pressedMouseButtons & 1 == 0 else { return self.confirm(id, after: 1) }
                // The call may be over already, or the window put in the Dock: nothing to ask then.
                guard !info.isMinimized, self.inCall(info, element, marker) else { return self.asked[id] = nil }
                self.ask(id, element, bundleID: info.bundleID)
            case .giveUp:
                self.asked[id] = nil
                Log.windows.notice("call window \(id) of \(info.bundleID, privacy: .public) is not in full screen after \(count) requests; left where it is")
            }
        }
    }
}
