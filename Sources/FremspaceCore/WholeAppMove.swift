import CoreGraphics

/// From macOS 27.3 a single window of another app can no longer be sent to a desktop; an app as a
/// whole can (docs/spikes/2026-11-spaces.md, step 7). So a window goes only when nothing else of its
/// app would be carried along.
public struct AppWindow {
    public let id: UInt32
    /// The Spaces it is on; none when minimized, hidden or ordered out.
    public let spaces: [UInt64]
    public let frame: CGRect
    public let alpha: Double

    public init(id: UInt32, spaces: [UInt64], frame: CGRect, alpha: Double = 1) {
        self.id = id
        self.spaces = spaces
        self.frame = frame
        self.alpha = alpha
    }

    /// Apps keep tiny or transparent windows of their own: nobody misses one that changed desktop.
    var counts: Bool {
        !spaces.isEmpty && alpha > 0 && frame.width >= 100 && frame.height >= 60
    }
}

/// Every window of the app is on `space` already or asked to go there (`sending`).
public func canMoveWholeApp(_ windows: [AppWindow], to space: UInt64, sending: Set<UInt32>) -> Bool {
    windows.allSatisfy { !$0.counts || $0.spaces == [space] || sending.contains($0.id) }
}
