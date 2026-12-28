import AppKit
import FremspaceCore
import ObjectiveC

/// Sends a window to another desktop with SkyLight's bridged window-management operation, which
/// works with SIP on (spike step 6, docs/spikes/2026-11-spaces.md: 43/44 on macOS 27.0.1). Private
/// and resolved at runtime: when the classes or selectors are missing, `isPresent` is false and
/// Fremspace arranges windows where they are, as before.
///
/// Asynchronous only: the synchronous variant is reported to crash. Every send is checked with the
/// window's Space list, and submitted a second time when the window did not arrive.
///
/// macOS 27.3 rejects that operation from every app. There the window's whole app is assigned to the
/// desktop, and released at once, when no other window of it would be carried along
/// (`canMoveWholeApp`; step 7 of the same document).
enum SpaceMover {
    private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    private static let initSelector = NSSelectorFromString("initWithWindows:spaceID:")
    private static let performSelector = NSSelectorFromString("performAsynchronousBridgedWindowManagementOperation:")
    private static let transactionSelector = NSSelectorFromString("performWindowManagementBridgeTransactionUsingBlock:")
    /// How long to wait for the window to arrive after each submission, and how often to look.
    static let wait: TimeInterval = 1
    static let pollInterval: TimeInterval = 0.1
    /// The same for a whole app, which moves within the call: only its other windows are waited for,
    /// and a drawer that cannot follow should not hold its display for a second.
    static let appWait: TimeInterval = 0.4
    /// For a window the owner is waiting to see (an open drawer following its display): the move
    /// itself takes a few milliseconds, and each one waited on top is a desktop shown without it.
    static let eagerPollInterval: TimeInterval = 0.015

    private static var operationClass: NSObject.Type? {
        _ = skyLight
        return NSClassFromString("SLSBridgedMoveWindowsToManagedSpaceOperation") as? NSObject.Type
    }

    private static var bridgeClass: NSObject.Type? {
        _ = skyLight
        return NSClassFromString("SLSWindowManagementFallbackBridge") as? NSObject.Type
    }

    private typealias AssignFunction = @convention(c) (Int32, pid_t, UInt64) -> Int32
    private typealias MoveFunction = @convention(c) (Int32, CFArray, UInt64) -> Int32

    private static func symbol<T>(_ name: String, as type: T.Type) -> T? {
        guard let skyLight, let pointer = dlsym(skyLight, name) else { return nil }
        return unsafeBitCast(pointer, to: type)
    }

    private static let assignProcess = symbol("SLSProcessAssignToSpace", as: AssignFunction.self)
    private static let moveOwnWindows = symbol("SLSMoveWindowsToManagedSpace", as: MoveFunction.self)

    /// The bridged operation is rejected on this macOS: whole apps only.
    static let movesWholeApps = ProcessInfo.processInfo.isOperatingSystemAtLeast(
        OperatingSystemVersion(majorVersion: 27, minorVersion: 3, patchVersion: 0))

    /// Windows asked for and not arrived yet, with their Space: windows of one app that go to the
    /// same desktop go together, whichever was asked for first.
    private static var asked: [UInt32: UInt64] = [:]
    /// The last send was not tried: it would have carried other windows of the app along. That says
    /// nothing about macOS refusing.
    private(set) static var heldBack: Set<UInt32> = []

    /// This macOS has what a send needs.
    static var isPresent: Bool {
        if movesWholeApps { return assignProcess != nil }
        guard let operationClass, let bridgeClass else { return false }
        return class_getInstanceMethod(operationClass, initSelector) != nil
            && class_getInstanceMethod(bridgeClass, performSelector) != nil
            && class_getInstanceMethod(bridgeClass, transactionSelector) != nil
    }

    /// Sends window `id` to Space `sid` (a `ManagedSpaceID`). `completion(true)` once the window is
    /// on that Space only, `completion(false)` when it is not there after two submissions. Main
    /// thread.
    static func send(_ id: UInt32, toSpace sid: UInt64, lookEvery interval: TimeInterval = pollInterval,
                     completion: @escaping (Bool) -> Void) {
        guard isPresent else { return completion(false) }
        heldBack.remove(id)
        if Spaces.spaceIDs(ofWindow: id) == [sid] { return completion(true) }
        if movesWholeApps { return sendWithApp(id, sid, every: interval, completion) }
        submit(id, sid)
        poll(id, sid, every: interval, until: Date().addingTimeInterval(wait)) { arrived in
            if arrived { return completion(true) }
            Log.engine.notice("window \(id) did not reach space \(sid); submitting again")
            submit(id, sid)
            poll(id, sid, every: interval, until: Date().addingTimeInterval(wait), completion)
        }
    }

    private static func sendWithApp(_ id: UInt32, _ sid: UInt64, every interval: TimeInterval,
                                    _ completion: @escaping (Bool) -> Void) {
        // Asked of AppKit: the window list does not have a window made a moment ago.
        if NSApp?.window(withWindowNumber: Int(id)) != nil {
            // Its own windows still go one by one. The call answers an error and moves them.
            guard let connection = Spaces.connection, let moveOwnWindows else { return completion(false) }
            _ = moveOwnWindows(connection, [NSNumber(value: id)] as CFArray, sid)
            return poll(id, sid, every: interval, until: Date().addingTimeInterval(wait), completion)
        }
        guard let pid = owner(of: id) else { return completion(false) }
        asked[id] = sid
        attempt(id, sid, pid, every: interval, until: Date().addingTimeInterval(appWait), tried: false, completion)
    }

    /// Looks again until the deadline: the app's other windows may be asked for a moment later.
    private static func attempt(_ id: UInt32, _ sid: UInt64, _ pid: pid_t, every interval: TimeInterval, until deadline: Date,
                                tried: Bool, _ completion: @escaping (Bool) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (tried ? interval : 0)) {
            // Asked for another desktop since: that request is the one that counts.
            guard asked[id] == sid else { return completion(false) }
            func finish(_ arrived: Bool) {
                asked[id] = nil
                completion(arrived)
            }
            if Spaces.spaceIDs(ofWindow: id) == [sid] { return finish(true) }
            let sending = Set(asked.filter { $0.value == sid }.keys)
            let free = !isBoundInTheDock(pid) && canMoveWholeApp(appWindows(pid), to: sid, sending: sending)
            if Date() >= deadline {
                if !free {
                    heldBack.insert(id)
                    Log.engine.notice("window \(id): not sent, this macOS would take the other windows of its app along")
                }
                return finish(false)
            }
            if free, let assignProcess, let connection = Spaces.connection {
                _ = assignProcess(connection, pid, sid)
                // Released at once: the windows stay there, and the app's next ones open where the owner is.
                _ = assignProcess(connection, pid, 0)
                if Spaces.spaceIDs(ofWindow: id) == [sid] { return finish(true) }
            }
            attempt(id, sid, pid, every: interval, until: deadline, tried: true, completion)
        }
    }

    private static func owner(of id: UInt32) -> pid_t? {
        let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]]
        return (list?.first?[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
    }

    private static func appWindows(_ pid: pid_t) -> [AppWindow] {
        let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.compactMap { window in
            guard (window[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (window[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let id = (window[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
            return AppWindow(id: id, spaces: Spaces.spaceIDs(ofWindow: id), frame: frame,
                             alpha: (window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1)
        }
    }

    /// The owner gave the app a desktop in the Dock (Options > Assign To): the release would undo it.
    private static func isBoundInTheDock(_ pid: pid_t) -> Bool {
        guard let bundleID = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier,
              let bindings = CFPreferencesCopyAppValue("app-bindings" as CFString, "com.apple.spaces" as CFString)
                as? [String: Any] else { return false }
        return bindings[bundleID.lowercased()] != nil
    }

    private static func poll(_ id: UInt32, _ sid: UInt64, every interval: TimeInterval, until deadline: Date,
                             _ done: @escaping (Bool) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + interval) {
            if Spaces.spaceIDs(ofWindow: id) == [sid] { return done(true) }
            if Date() >= deadline { return done(false) }
            poll(id, sid, every: interval, until: deadline, done)
        }
    }

    private static func submit(_ id: UInt32, _ sid: UInt64) {
        guard let operationClass, let bridgeClass,
              let imp = class_getMethodImplementation(operationClass, initSelector) else { return }
        typealias InitFunction = @convention(c) (AnyObject, Selector, NSArray, UInt64) -> AnyObject?
        // As in the spike: alloc, then the init implementation called directly (its arguments are not
        // objects, so `perform` cannot pass them). The operation object is not released (a few bytes
        // per send), which is what ran 43 times without a crash.
        guard let allocated = operationClass.perform(NSSelectorFromString("alloc"))?.takeUnretainedValue(),
              let operation = unsafeBitCast(imp, to: InitFunction.self)(allocated, initSelector,
                                                                        [NSNumber(value: id)] as NSArray, sid) else {
            Log.engine.error("window \(id): the move operation could not be created")
            return
        }
        let bridge = bridgeClass.init()
        let block: @convention(block) () -> Void = { _ = bridge.perform(performSelector, with: operation) }
        _ = bridge.perform(transactionSelector, with: block)
    }
}
