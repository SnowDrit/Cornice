import CoreGraphics

/// The saved, fully revealed row and the currently visible system controls.
/// These calculations never touch status-item positions in UserDefaults.
struct NativeOverflowLayout: Equatable, Sendable {
    typealias Baseline = NativeOverflowPlan.Baseline

    let main: Baseline
    let zone: Baseline?
    let toggle: CGRect
    let leadingSpan: CGFloat
    let middleSpan: CGFloat
    /// Occupied intervals measured leftwards from the narrow main divider.
    /// No item names, guessed padding or assumed number of icons are needed.
    let middleIcons: [ClosedRange<CGFloat>]

    /// A 20 pt audio/video control has 14 pt gaps on both sides. Account for
    /// these once, at its actual position among the two separators.
    private static func span(_ frame: CGRect?) -> CGFloat {
        frame.map { $0.width + 28 } ?? 0
    }

    init(main: Baseline, zone: Baseline?, toggle: CGRect,
         originalPrivacy: CGRect?, currentPrivacy: CGRect?, rowOffset: CGFloat = 0,
         revealedIcons: [CGRect] = []) {
        let span = Self.span(currentPrivacy)
        let change = Self.span(originalPrivacy) - span
        let reference = originalPrivacy ?? currentPrivacy?.offsetBy(dx: -rowOffset, dy: 0)
        var mainOffset = rowOffset
        var zoneOffset = rowOffset
        var leading: CGFloat = 0
        var middle: CGFloat = 0
        if let reference {
            // A newly arrived control can now be sitting where the main
            // divider used to be. An overflowed item's host frame is not its
            // on-bar position. Compare with the right edge of the saved slot.
            if reference.midX >= main.windowFrame.maxX {
                if reference.midX < toggle.minX {
                    mainOffset += change
                    zoneOffset += change
                }
            } else if let zone, reference.midX >= zone.windowFrame.maxX + min(0, change) {
                middle = span
                zoneOffset += change
            } else {
                leading = span
            }
        }
        self.main = main.offsetBy(mainOffset)
        self.zone = zone?.offsetBy(zoneOffset)
        self.toggle = toggle.offsetBy(dx: rowOffset, dy: 0)
        self.leadingSpan = leading
        self.middleSpan = middle
        let edge = main.windowFrame.minX
        self.middleIcons = revealedIcons.compactMap { frame in
            guard let zone, frame.minX >= zone.windowFrame.maxX, frame.maxX <= edge,
                  frame.width > 0, frame.height > 0,
                  frame.midY >= main.windowFrame.minY, frame.midY <= main.windowFrame.maxY else { return nil }
            // A retained control still takes up its own space after the
            // ordinary icons have gone. Normalize it away exactly once.
            var right = edge
            if let originalPrivacy, originalPrivacy.minX >= zone.windowFrame.maxX,
               originalPrivacy.maxX <= edge {
                if frame.intersects(originalPrivacy) { return nil }
                if frame.maxX <= originalPrivacy.minX { right -= Self.span(originalPrivacy) }
            }
            guard frame.maxX <= right else { return nil }
            return (right - frame.maxX)...(right - frame.minX)
        }
    }

    static func matches(_ frame: CGRect, _ expected: CGRect) -> Bool {
        abs(frame.minX - expected.minX) <= 1 && abs(frame.maxX - expected.maxX) <= 1
            && abs(frame.minY - expected.minY) <= 1 && abs(frame.height - expected.height) <= 1
    }

    /// AppKit can publish the new width before it moves the left edge.
    /// Only this intermediate frame warrants another check after a resize.
    static func isResizingHelper(from previous: CGRect?, through current: CGRect?, to target: CGRect?) -> Bool {
        guard let previous, let current, let target,
              abs(previous.maxX - target.maxX) <= 1, abs(previous.width - target.width) > 1 else { return false }
        return matches(current, target.offsetBy(dx: previous.minX - target.minX, dy: 0))
    }

    /// Validate the renderer after the width changes have settled. The system
    /// can move one removable boundary to an overflow host. Its x position is
    /// then meaningless, but its size and all surviving anchors still matter.
    func accepts(_ footprint: NativeOverflowPlan.Footprint, screenWidth: CGFloat,
                 actualToggle: CGRect, expanded: [Baseline], narrowMain: Baseline? = nil) -> Bool {
        let plans = [footprint.main, footprint.zone].compactMap { $0 }
        guard Self.matches(actualToggle, toggle), plans.count == expanded.count else { return false }
        for (plan, actual) in zip(plans, expanded) {
            let frame = actual.windowFrame
            let expected = plan.predictedWindowFrame
            guard actual.requestedLength == plan.requestedLength, frame.minX.isFinite,
                  frame.width > 0, frame.width <= screenWidth / 2,
                  actual.fittingWidth > 0, actual.fittingWidth <= screenWidth / 2,
                  abs(frame.minY - expected.minY) <= 1, abs(frame.height - expected.height) <= 1,
                  abs(frame.width - expected.width) <= 1,
                  abs(actual.fittingWidth - plan.predictedFittingWidth) <= 1 else { return false }
        }
        if let helper = footprint.zone {
            guard let atRight = footprint.helperWhenMainOverflows, zone != nil else { return false }
            return Self.matches(expanded[1].windowFrame, atRight)
                || (Self.matches(expanded[1].windowFrame, helper.predictedWindowFrame)
                    && Self.matches(expanded[0].windowFrame, footprint.main.predictedWindowFrame))
        }
        // Ordinary reveal keeps the right divider at its narrow baseline.
        // A single-divider installation has only the toggle for corroboration.
        if zone == nil { return narrowMain == nil }
        guard let narrowMain else { return false }
        return narrowMain.requestedLength == main.requestedLength
            && Self.matches(narrowMain.windowFrame, main.windowFrame)
            && abs(narrowMain.fittingWidth - main.fittingWidth) <= 1
    }

    /// The clock and apps to the right of Cornice can change width. A common
    /// translation is safe only when a second, visible anchor corroborates it.
    /// A moved toggle on its own must still fail validation.
    func confirmsTranslation(actualToggle: CGRect, narrowMain: CGRect?,
                             retainedHelper: CGRect?, mainWidth: CGFloat?) -> Bool {
        guard Self.matches(actualToggle, toggle) else { return false }
        if let narrowMain { return Self.matches(narrowMain, main.windowFrame) }
        guard let retainedHelper, let mainWidth, mainWidth > 0, retainedHelper.width > 0,
              abs(retainedHelper.minY - main.windowFrame.minY) <= 1,
              abs(retainedHelper.height - main.windowFrame.height) <= 1 else { return false }
        let right = main.windowFrame.maxX - middleSpan
        return abs(retainedHelper.maxX - right) <= 1
            || abs(retainedHelper.maxX - (right - mainWidth)) <= 1
    }
}
