import CoreGraphics

/// AppKit screen coordinates. A display above the main one must not make its
/// whole desktop look like a menu bar merely because its y coordinate is higher.
enum MenuBarPointerRegion {
    /// The status-button content height can be smaller than its window (22
    /// versus 30 points on macOS 27). Cover the entire observed menu bar.
    nonisolated static func frame(screenFrame: CGRect, visibleFrame: CGRect,
                                 nominalHeight: CGFloat, statusWindowFrames: [CGRect]) -> CGRect {
        var height = max(nominalHeight, screenFrame.maxY - visibleFrame.maxY)
        for window in statusWindowFrames where window.maxY == screenFrame.maxY
            && screenFrame.contains(CGPoint(x: window.midX, y: window.midY)) {
            height = max(height, window.height)
        }
        return CGRect(x: screenFrame.minX, y: screenFrame.maxY - height,
                      width: screenFrame.width, height: height)
    }

    nonisolated static func contains(point: CGPoint, screenFrame: CGRect,
                                     menuBarHeight: CGFloat) -> Bool {
        guard point.x.isFinite, point.y.isFinite,
              !screenFrame.isNull, !screenFrame.isInfinite,
              screenFrame.origin.x.isFinite, screenFrame.origin.y.isFinite,
              screenFrame.size.width.isFinite, screenFrame.size.height.isFinite,
              screenFrame.size.width > 0, screenFrame.size.height > 0,
              screenFrame.maxX.isFinite, screenFrame.maxY.isFinite,
              menuBarHeight.isFinite, menuBarHeight > 0,
              menuBarHeight <= screenFrame.height else { return false }
        return point.x >= screenFrame.minX && point.x < screenFrame.maxX
            && point.y >= screenFrame.maxY - menuBarHeight
            && point.y <= screenFrame.maxY
    }
}

/// A shortcut away from the bar waits for the first visit. Pressing the
/// status button already counts as a visit, even between pointer samples.
enum MenuBarAutoCollapse {
    case waitingForVisit
    case visited
    case outside(since: ContinuousClock.Instant)

    mutating func shouldCollapse(inMenuBar: Bool, delay: Double,
                                 now: ContinuousClock.Instant = .now,
                                 interactionActive: @autoclosure () -> Bool) -> Bool {
        if inMenuBar {
            self = .visited
            return false
        }
        if case .waitingForVisit = self { return false }
        // Reading the system's window list is only useful after leaving.
        if interactionActive() {
            self = .visited
            return false
        }
        guard case let .outside(since) = self else {
            self = .outside(since: now)
            return false
        }
        guard delay.isFinite, now - since >= .seconds(delay) else { return false }
        self = .waitingForVisit
        return true
    }
}
