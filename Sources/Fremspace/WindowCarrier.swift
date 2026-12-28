import AppKit
import FremspaceCore

/// Sends one window to another desktop where macOS moves only whole apps (27.3 and later; see
/// `SpaceMover`): the Dock is told that the window is being dragged, the display shows the other
/// desktop, and the window comes along (docs/spikes/2026-11-spaces.md, step 8).
///
/// The display visibly goes there and back, and the keyboard with it. So only for what the owner
/// just asked for, never for a window Fremspace sends by itself.
enum WindowCarrier {
    private struct Job {
        let id: UInt32
        let sid: UInt64
        let completion: (Bool) -> Void
    }

    private static var jobs: [Job] = []
    private static var isRunning = false
    /// The window the Dock believes is being dragged. Left so, swipes between desktops stop working.
    private static var dragged: UInt32?
    /// What each display showed, and the app in front, before the first window was carried.
    private static var before: [String: UInt64] = [:]
    private static var frontmost: NSRunningApplication?
    /// Told when desktops start and stop changing under Fremspace's hand.
    static var onRunning: ((Bool) -> Void)?

    static var isPresent: Bool { PrivateCalls.dockDrag != nil }

    /// `completion(true)` once the window is on Space `sid` only. One window at a time. Main thread.
    static func carry(_ id: UInt32, toSpace sid: UInt64, completion: @escaping (Bool) -> Void) {
        guard isPresent else { return completion(false) }
        jobs.append(Job(id: id, sid: sid, completion: completion))
        guard !isRunning else { return }
        isRunning = true
        before = shown()
        frontmost = NSWorkspace.shared.frontmostApplication
        onRunning?(true)
        // Windows asked for in the same pass are all in before the first desktop changes.
        DispatchQueue.main.async { next() }
    }

    /// Ends a drag left open: Fremspace is quitting.
    static func release() {
        guard let id = dragged else { return }
        PrivateCalls.dockDrag?(2, id)
        dragged = nil
    }

    private static func shown() -> [String: UInt64] {
        Dictionary(Spaces.managed().displays.compactMap { display in display.current.map { (display.uuid, $0) } },
                   uniquingKeysWith: { first, _ in first })
    }

    private static func next() {
        guard let job = jobs.first else { return goBack() }
        attempt(job, triesLeft: 2) { arrived in
            Log.engine.info("window \(job.id) carried to space \(job.sid): \(arrived ? "yes" : "no", privacy: .public)")
            jobs.removeFirst()
            job.completion(arrived)
            next()
        }
    }

    /// Twice: a click or a key press of the owner's, as the desktop changes, gives the keyboard back
    /// to their app and the display stays where it was.
    private static func attempt(_ job: Job, triesLeft: Int, _ done: @escaping (Bool) -> Void) {
        whenMouseUp {
            let on = Spaces.spaceIDs(ofWindow: job.id)
            if on == [job.sid] { return done(true) }
            let managed = Spaces.managed()
            // Closed, on every desktop, or in full screen: not one to carry.
            guard triesLeft > 0, on.count == 1, let source = on.first, managed.desktop(ofSpace: source) != nil,
                  managed.desktop(ofSpace: job.sid) != nil else { return done(false) }
            let carryOver = {
                PrivateCalls.dockDrag?(1, job.id)
                dragged = job.id
                DesktopJump.flip(to: job.sid, until: { Spaces.spaceIDs(ofWindow: job.id) == [job.sid] }) { arrived in
                    release()
                    if arrived { return done(true) }
                    attempt(job, triesLeft: triesLeft - 1, done)
                }
            }
            // The window comes along as its desktop is reached: one already shown is left first.
            if shown().values.contains(job.sid) {
                if managed.desktop(ofSpace: source)?.displayUUID == managed.desktop(ofSpace: job.sid)?.displayUUID {
                    return DesktopJump.flip(to: source) { _ in carryOver() }
                }
                let siblings = managed.displays.first { $0.desktops.contains(job.sid) }?.desktops ?? []
                guard let other = siblings.first(where: { $0 != job.sid }) else { return done(false) }
                return DesktopJump.flip(to: other) { _ in carryOver() }
            }
            carryOver()
        }
    }

    private static func whenMouseUp(_ action: @escaping () -> Void) {
        guard NSEvent.pressedMouseButtons != 0 else { return action() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { whenMouseUp(action) }
    }

    /// The displays show again what they showed, and the app that was in front has the keyboard.
    private static func goBack(triesLeft: Int = 2) {
        let now = shown()
        guard triesLeft > 0, let (_, sid) = before.first(where: { now[$0.key] != nil && now[$0.key] != $0.value }) else {
            isRunning = false
            if NSApp.isActive, NSApp.keyWindow == nil { frontmost?.activate() }
            frontmost = nil
            onRunning?(false)
            // Asked for while the displays went back.
            let waiting = jobs
            jobs = []
            for job in waiting { carry(job.id, toSpace: job.sid, completion: job.completion) }
            return
        }
        DesktopJump.flip(to: sid) { shown in goBack(triesLeft: shown ? triesLeft : triesLeft - 1) }
    }
}
