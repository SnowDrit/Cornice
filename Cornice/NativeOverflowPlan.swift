import CoreGraphics

/// A bounded width proposal for one existing status item on an LTR, unnotched
/// menu bar. This predicts geometry; it does not claim that macOS removed the
/// intended neighbors or kept their saved positions.
struct NativeOverflowPlan: Equatable, Sendable {
    enum WidthMetric: String, Equatable, Sendable {
        case requestedLength, window, fitting
    }

    enum Failure: Error, Equatable, Sendable {
        case unsupportedLayoutDirection
        case displayExclusion
        case invalidScreen
        case invalidScale
        case invalidLeadingMenuBoundary
        case invalidBaselineRequestedLength
        case invalidBaselineWindow
        case invalidBaselineFittingWidth
        case invalidAlignmentInset
        case invalidRetainedLeadingSpan
        case noPositiveExpansion
        case nonfiniteDerivedGeometry
        case exceedsHalfDisplayWidth(WidthMetric)
        case exceedsAppKitLengthLimit
        case splitNotNeeded
        case unsupportedSplitInsets
        case invalidDividerOrder
        case insufficientSplitCapacity
        case invalidInitialSplitFrame
        case invalidRetainedZoneWidth
        case insufficientMaximalWidth
        case retainedHelperCannotFit

        /// A menu owner can publish an intermediate width during a Space
        /// transition. Only these failures can clear with a new menu reading
        /// while keeping the same saved anchors and display.
        var dependsOnMenuWidth: Bool {
            switch self {
            case .invalidInitialSplitFrame, .insufficientMaximalWidth, .retainedHelperCannotFit:
                true
            default:
                false
            }
        }
    }

    struct Baseline: Equatable, Sendable {
        let requestedLength: CGFloat
        let windowFrame: CGRect
        let fittingWidth: CGFloat

        func offsetBy(_ dx: CGFloat) -> Self {
            Self(requestedLength: requestedLength, windowFrame: windowFrame.offsetBy(dx: dx, dy: 0),
                 fittingWidth: fittingWidth)
        }
    }

    struct Split: Equatable, Sendable {
        let main: NativeOverflowPlan
        let zone: NativeOverflowPlan
        let baselineMiddleSpan: CGFloat
        /// Before any ordinary items between the two dividers have been removed.
        /// This is not a claim that the server's filtered-leading boundary admits it.
        let initialZoneFrame: CGRect
    }

    /// A constant-width footprint for an ordinary, removable main boundary.
    /// If present, only the auxiliary zone is protected from optional removal.
    /// Bounds apply to leadingMenuMaxX + retainedLeadingSpan. They describe the
    /// positive-frame extent model, not the server's independent nil-frame rule.
    struct Footprint: Equatable, Sendable {
        let main: NativeOverflowPlan
        let zone: NativeOverflowPlan?
        let effectiveLeadingRange: ClosedRange<CGFloat>
        let helperWhenMainOverflows: CGRect?
        let initialZoneFrame: CGRect?
    }

    let targetLeft: CGFloat
    let overflowReserve: CGFloat
    let delta: CGFloat
    let requestedLength: CGFloat
    let predictedWindowFrame: CGRect
    let predictedFittingWidth: CGFloat

    private init(targetLeft: CGFloat, overflowReserve: CGFloat, delta: CGFloat,
                 requestedLength: CGFloat, predictedWindowFrame: CGRect,
                 predictedFittingWidth: CGFloat) {
        self.targetLeft = targetLeft
        self.overflowReserve = overflowReserve
        self.delta = delta
        self.requestedLength = requestedLength
        self.predictedWindowFrame = predictedWindowFrame
        self.predictedFittingWidth = predictedFittingWidth
    }

    /// Uses the main item's maximum bounded width. A retained helper width is
    /// reused while the current effective leading edge stays in its footprint.
    /// Pass the zone's revealed baseline as mainBaseline and zoneBaseline:nil
    /// for ordinary reveal; that maximum single boundary remains removable.
    ///
    /// A privacy control before both dividers consumes leading space. Between
    /// them it also changes the helper's right edge in BOTH possible layouts.
    /// Keeping those two cases separate lets the main divider stay at maximum
    /// width when a recording starts. The actual surviving anchor must agree.
    static func maximal(screenFrame: CGRect, leadingMenuMaxX: CGFloat,
                        mainBaseline: Baseline, zoneBaseline: Baseline? = nil,
                        retainedZoneWidth: CGFloat? = nil, scale: CGFloat,
                        isLeftToRight: Bool, hasDisplayExclusion: Bool,
                        retainedLeadingSpan: CGFloat = 0, retainedMiddleSpan: CGFloat = 0,
                        applicationMenuMaxX: CGFloat? = nil,
                        middleIcons: [ClosedRange<CGFloat>] = [],
                        rendererOnly: Bool = false,
                        observedOverflowButton: CGRect? = nil) throws -> Footprint {
        guard isLeftToRight else { throw Failure.unsupportedLayoutDirection }
        guard !hasDisplayExclusion else { throw Failure.displayExclusion }
        guard Self.valid(screenFrame) else { throw Failure.invalidScreen }
        guard scale.isFinite, scale > 0,
              (screenFrame.width * scale).isFinite else { throw Failure.invalidScale }
        guard leadingMenuMaxX.isFinite, leadingMenuMaxX >= screenFrame.minX,
              leadingMenuMaxX <= screenFrame.maxX else { throw Failure.invalidLeadingMenuBoundary }
        guard retainedLeadingSpan.isFinite, retainedLeadingSpan >= 0,
              retainedMiddleSpan.isFinite, retainedMiddleSpan >= 0,
              retainedMiddleSpan == 0 || zoneBaseline != nil else {
            throw Failure.invalidRetainedLeadingSpan
        }
        let effectiveLeading = leadingMenuMaxX + retainedLeadingSpan + retainedMiddleSpan
        guard effectiveLeading.isFinite else { throw Failure.nonfiniteDerivedGeometry }
        if let applicationMenuMaxX, !applicationMenuMaxX.isFinite
            || applicationMenuMaxX < screenFrame.minX || applicationMenuMaxX > leadingMenuMaxX {
            throw Failure.invalidLeadingMenuBoundary
        }

        let halfDisplayPixels = floor(screenFrame.width * scale / 2)
        let metricLimit = min(screenFrame.width / 2, halfDisplayPixels / scale)
        func maximumGrowth(_ baseline: Baseline) throws -> CGFloat {
            guard baseline.requestedLength.isFinite, baseline.requestedLength > 0,
                  baseline.requestedLength <= 5000 else { throw Failure.invalidBaselineRequestedLength }
            guard Self.valid(baseline.windowFrame), screenFrame.contains(baseline.windowFrame),
                  baseline.windowFrame.minY == screenFrame.minY else { throw Failure.invalidBaselineWindow }
            guard baseline.fittingWidth.isFinite, baseline.fittingWidth > 0 else {
                throw Failure.invalidBaselineFittingWidth
            }
            for (metric, width) in [(WidthMetric.requestedLength, baseline.requestedLength),
                                    (.window, baseline.windowFrame.width), (.fitting, baseline.fittingWidth)] {
                guard width <= metricLimit else { throw Failure.exceedsHalfDisplayWidth(metric) }
            }
            let capacity = min(metricLimit - baseline.requestedLength,
                metricLimit - baseline.windowFrame.width, metricLimit - baseline.fittingWidth,
                5000 - baseline.requestedLength)
            return floor(capacity * scale) / scale
        }
        func proposal(_ baseline: Baseline, growth: CGFloat, right: CGFloat,
                      reserve: CGFloat) throws -> Self {
            let requested = baseline.requestedLength + growth
            let fitting = baseline.fittingWidth + growth
            let frame = CGRect(x: right - baseline.windowFrame.width - growth,
                               y: screenFrame.minY, width: baseline.windowFrame.width + growth,
                               height: baseline.windowFrame.height)
            guard growth.isFinite, growth >= 0, Self.valid(frame), screenFrame.contains(frame) else {
                throw Failure.nonfiniteDerivedGeometry
            }
            for (metric, width) in [(WidthMetric.requestedLength, requested),
                                    (.window, frame.width), (.fitting, fitting)] {
                guard width.isFinite, (width * scale).isFinite else {
                    throw Failure.nonfiniteDerivedGeometry
                }
                guard width <= screenFrame.width / 2, ceil(width * scale) <= halfDisplayPixels else {
                    throw Failure.exceedsHalfDisplayWidth(metric)
                }
            }
            guard requested <= 5000 else { throw Failure.exceedsAppKitLengthLimit }
            return Self(targetLeft: frame.minX, overflowReserve: reserve, delta: growth,
                        requestedLength: requested, predictedWindowFrame: frame,
                        predictedFittingWidth: fitting)
        }

        let reserve: CGFloat = 24
        let clearance: CGFloat = 20 + reserve
        var mainGrowth = try maximumGrowth(mainBaseline)
        if zoneBaseline == nil {
            // During an ordinary reveal the left divider can already be in
            // the left half of a crowded bar. Its largest on-screen width is
            // then smaller than half the display. Align to a whole pixel.
            let available = mainBaseline.windowFrame.minX - screenFrame.minX
            mainGrowth = min(mainGrowth, floor(available * scale) / scale)
            guard mainGrowth > 0 else { throw Failure.noPositiveExpansion }
        }
        let mainWidth = mainBaseline.windowFrame.width + mainGrowth
        let right = mainBaseline.windowFrame.maxX
        guard let zoneBaseline else {
            guard retainedZoneWidth == nil else { throw Failure.invalidRetainedZoneWidth }
            let range = (right - clearance - mainWidth)...(right - clearance)
            guard effectiveLeading >= range.lowerBound else { throw Failure.insufficientMaximalWidth }
            guard effectiveLeading <= range.upperBound else { throw Failure.retainedHelperCannotFit }
            return Footprint(main: try proposal(mainBaseline, growth: mainGrowth,
                                               right: right, reserve: reserve),
                             zone: nil, effectiveLeadingRange: range,
                             helperWhenMainOverflows: nil, initialZoneFrame: nil)
        }
        let zoneCapacity = try maximumGrowth(zoneBaseline)
        guard zoneBaseline.windowFrame.maxX <= mainBaseline.windowFrame.minX,
              zoneBaseline.windowFrame.height == mainBaseline.windowFrame.height else {
            throw Failure.invalidDividerOrder
        }
        guard retainedMiddleSpan <= mainBaseline.windowFrame.minX - zoneBaseline.windowFrame.maxX else {
            throw Failure.invalidRetainedLeadingSpan
        }
        let baselineZoneWidth = zoneBaseline.windowFrame.width
        let helperRight = right - retainedMiddleSpan
        let leftWithoutHelper = helperRight - mainWidth
        let minimum = max(baselineZoneWidth, right - clearance - effectiveLeading - mainWidth)
        let maximum = min(baselineZoneWidth + zoneCapacity, right - clearance - effectiveLeading)
        guard maximum >= minimum else { throw Failure.retainedHelperCannotFit }
        if let retainedZoneWidth {
            guard retainedZoneWidth.isFinite, retainedZoneWidth >= baselineZoneWidth,
                  retainedZoneWidth - baselineZoneWidth <= zoneCapacity else {
                throw Failure.invalidRetainedZoneWidth
            }
        }
        // Only a settled overflow button immediately beside our helper is
        // evidence for tightening its width. Ignore buttons on other rows.
        let adjacentButton: Bool
        if let marker = observedOverflowButton, let oldWidth = retainedZoneWidth,
           Self.valid(marker), marker.midY >= mainBaseline.windowFrame.minY,
           marker.midY <= mainBaseline.windowFrame.maxY {
            let edge = helperRight - oldWidth
            adjacentButton = marker.maxX <= edge + 1 && marker.minX >= edge - reserve - 8
        } else {
            adjacentButton = false
        }
        var target = minimum
        var firstFit = leadingMenuMaxX + 20
        if leftWithoutHelper >= firstFit {
            // The renderer removes whole icons. A cut through a measured
            // icon advances to its trailing slot. On 27.2.1 the AX bounds
            // exclude its 7 pt margin, and the title's text ends 10 pt
            // before its AX edge. Keep one point of rounding tolerance.
            let distance = leftWithoutHelper - firstFit
            let middleWidth = mainBaseline.windowFrame.minX - zoneBaseline.windowFrame.maxX - retainedMiddleSpan
            for icon in middleIcons where icon.lowerBound >= 0 && icon.upperBound <= middleWidth
                && icon.lowerBound < distance && distance < icon.upperBound {
                let trailingSlot = leftWithoutHelper - icon.lowerBound + 7
                firstFit = max(firstFit, min(leftWithoutHelper, trailingSlot + 10 - 1))
            }
            // If AX missed the slot, the first-fit limit can leave room
            // for the expanded host. Move just inside its boundary, by at
            // most one overflow slot (20 clearance + 24 button + 8 gap
            // - 10 title margin - 2 rounding). Never override a measured
            // cut. Preserve an exact repair after the button goes away.
            let expandedLimit = clearance + 8 - 10 - 2
            if firstFit == leadingMenuMaxX + 20, let appEdge = applicationMenuMaxX,
               retainedLeadingSpan == 0, retainedMiddleSpan == 0, distance < middleWidth,
               distance > expandedLimit, distance <= expandedLimit + reserve {
                let width = leftWithoutHelper - expandedLimit - appEdge
                let aligned = baselineZoneWidth + ceil((width - baselineZoneWidth) * scale) / scale
                if rendererOnly || adjacentButton || retainedZoneWidth == aligned {
                    firstFit = leftWithoutHelper - expandedLimit
                }
            }
        }
        if let appEdge = applicationMenuMaxX {
            // When the main divider enters overflow, the system tries to lay
            // it out again to the left of the overflow button. Leave no room
            // for that duplicate row beyond the non-collapsible menu titles.
            // With short menus a helper too far left can itself lose its frame
            // before the last middle icon has been removed. Limit its width by
            // the space from the app title to the first possible fit.
            let base = leftWithoutHelper - retainedLeadingSpan - appEdge
            let upper = leftWithoutHelper >= firstFit ? min(maximum, firstFit - appEdge) : maximum
            // The expanded host uses an 8 pt gap instead of reserving
            // another 24 pt overflow button. Reuse a nearby width within
            // this interval, including across adjacent short/long menus.
            // A retained control already displaces at least one ordinary
            // slot. The helper can then reach farther left without losing
            // the final icon. Share that placement across more menu titles.
            let displaced = retainedMiddleSpan >= clearance
            let preferred: CGFloat = displaced ? 18 : 20 + 8
            let tightest: CGFloat = displaced ? 0 : reserve
            let reuseLimit: CGFloat = displaced ? 40 : preferred
            let clearanceBeforeTitle = adjacentButton ? tightest : preferred
            let desired = max(minimum, min(base - clearanceBeforeTitle, upper))
            let reusable = clearanceBeforeTitle == preferred ? max(minimum, min(base - reuseLimit, upper)) : desired
            if let retainedZoneWidth, retainedZoneWidth >= reusable,
               retainedZoneWidth <= upper, retainedZoneWidth <= ceil((base - tightest) * scale) / scale {
                target = retainedZoneWidth
            } else {
                target = desired
            }
        } else if let retainedZoneWidth, (minimum...maximum).contains(retainedZoneWidth) {
            target = retainedZoneWidth
        }
        let zoneGrowth = ceil((target - baselineZoneWidth) * scale) / scale
        guard zoneGrowth.isFinite, zoneGrowth <= zoneCapacity else { throw Failure.insufficientSplitCapacity }
        let zoneWidth = baselineZoneWidth + zoneGrowth
        let range = (right - clearance - mainWidth - zoneWidth)...(right - clearance - zoneWidth)
        guard effectiveLeading >= range.lowerBound else { throw Failure.insufficientMaximalWidth }
        guard effectiveLeading <= range.upperBound else { throw Failure.retainedHelperCannotFit }
        let initialZoneFrame = CGRect(x: zoneBaseline.windowFrame.minX - mainGrowth - zoneGrowth,
                                     y: screenFrame.minY, width: zoneWidth,
                                     height: zoneBaseline.windowFrame.height)
        // The intermediate, pre-removal rectangle can extend off screen. Only
        // accept that case when the main divider or a surviving helper still
        // forces overflow at the first possible fit. Both final positions
        // below must lie completely on the display.
        if !Self.valid(initialZoneFrame) || initialZoneFrame.minX <= screenFrame.minX {
            guard let appEdge = applicationMenuMaxX,
                  Self.valid(initialZoneFrame),
                  leftWithoutHelper < firstFit || zoneWidth <= firstFit - appEdge
            else { throw Failure.invalidInitialSplitFrame }
        }
        let main = try proposal(mainBaseline, growth: mainGrowth, right: right, reserve: 0)
        let zone = try proposal(zoneBaseline, growth: zoneGrowth,
                                right: leftWithoutHelper, reserve: reserve)
        let helperWhenMainOverflows = CGRect(x: helperRight - zoneWidth, y: screenFrame.minY,
                                            width: zoneWidth, height: zoneBaseline.windowFrame.height)
        return Footprint(main: main, zone: zone, effectiveLeadingRange: range,
                         helperWhenMainOverflows: helperWhenMainOverflows,
                         initialZoneFrame: initialZoneFrame)
    }

    /// Shares an otherwise oversized main-divider proposal across the two
    /// existing ordinary dividers. No width or target from the single plan is
    /// silently clamped: their combined occupied width must reach the same target.
    ///
    /// The caller must establish that every item between these dividers is
    /// removable. A retained privacy span applies only to items LEFT of the zone.
    /// Both final frames must be verified after applying both lengths; a correct
    /// main frame alone cannot establish that the zone survived or middle items
    /// disappeared. The server's independent filtered-leading threshold K is not
    /// inferred from the all-menu boundary supplied here.
    static func split(screenFrame: CGRect, leadingMenuMaxX: CGFloat,
                      mainBaseline: Baseline, zoneBaseline: Baseline,
                      leftAlignmentInset: CGFloat, scale: CGFloat,
                      isLeftToRight: Bool, hasDisplayExclusion: Bool,
                      retainedLeadingSpan: CGFloat = 0) throws -> Split {
        do {
            _ = try Self(screenFrame: screenFrame, leadingMenuMaxX: leadingMenuMaxX,
                baselineRequestedLength: mainBaseline.requestedLength,
                baselineWindowFrame: mainBaseline.windowFrame,
                baselineFittingWidth: mainBaseline.fittingWidth,
                leftAlignmentInset: leftAlignmentInset, scale: scale,
                isLeftToRight: isLeftToRight, hasDisplayExclusion: hasDisplayExclusion,
                retainedLeadingSpan: retainedLeadingSpan)
            throw Failure.splitNotNeeded
        } catch let failure as Failure {
            guard case .exceedsHalfDisplayWidth = failure else { throw failure }
        }

        // The inspected ordinary scene-client path has 8-point insets on each
        // side, hence max(0, 16 - 8 - 8) == 0 between the surviving dividers.
        guard leftAlignmentInset == 8 else { throw Failure.unsupportedSplitInsets }
        guard zoneBaseline.requestedLength.isFinite, zoneBaseline.requestedLength > 0,
              zoneBaseline.requestedLength <= 5000 else { throw Failure.invalidBaselineRequestedLength }
        guard Self.valid(zoneBaseline.windowFrame), screenFrame.contains(zoneBaseline.windowFrame),
              zoneBaseline.windowFrame.minY == screenFrame.minY,
              zoneBaseline.windowFrame.height == mainBaseline.windowFrame.height else {
            throw Failure.invalidBaselineWindow
        }
        guard zoneBaseline.fittingWidth.isFinite, zoneBaseline.fittingWidth > 0 else {
            throw Failure.invalidBaselineFittingWidth
        }
        guard zoneBaseline.windowFrame.maxX <= mainBaseline.windowFrame.minX else {
            throw Failure.invalidDividerOrder
        }

        let reserve: CGFloat = 24
        let target = leadingMenuMaxX + 20 + reserve + retainedLeadingSpan
        let middle = mainBaseline.windowFrame.minX - zoneBaseline.windowFrame.maxX
        let combinedWidth = mainBaseline.windowFrame.maxX - target
        let totalGrowth = combinedWidth - mainBaseline.windowFrame.width - zoneBaseline.windowFrame.width
        guard target.isFinite, middle.isFinite, combinedWidth.isFinite, totalGrowth.isFinite else {
            throw Failure.nonfiniteDerivedGeometry
        }
        guard totalGrowth > 0 else { throw Failure.noPositiveExpansion }

        let halfDisplayPixels = floor(screenFrame.width * scale / 2)
        let metricLimit = min(screenFrame.width / 2, halfDisplayPixels / scale)
        func capacity(_ baseline: Baseline) -> CGFloat {
            min(metricLimit - baseline.requestedLength,
                metricLimit - baseline.windowFrame.width,
                metricLimit - baseline.fittingWidth,
                5000 - baseline.requestedLength)
        }
        let mainCapacity = capacity(mainBaseline)
        let zoneCapacity = capacity(zoneBaseline)
        guard mainCapacity.isFinite, zoneCapacity.isFinite,
              mainCapacity >= 0, zoneCapacity >= 0 else { throw Failure.insufficientSplitCapacity }
        let mainGrowth = min(totalGrowth, mainCapacity)
        let zoneGrowth = totalGrowth - mainGrowth
        guard zoneGrowth <= zoneCapacity else { throw Failure.insufficientSplitCapacity }

        let mainWidth = mainBaseline.windowFrame.width + mainGrowth
        let zoneWidth = zoneBaseline.windowFrame.width + zoneGrowth
        let mainFrame = CGRect(x: mainBaseline.windowFrame.maxX - mainWidth,
                               y: screenFrame.minY, width: mainWidth,
                               height: mainBaseline.windowFrame.height)
        let zoneFrame = CGRect(x: mainFrame.minX - zoneWidth, y: screenFrame.minY,
                               width: zoneWidth, height: zoneBaseline.windowFrame.height)
        let initialZoneFrame = CGRect(x: zoneBaseline.windowFrame.minX - totalGrowth,
            y: screenFrame.minY, width: zoneWidth, height: zoneBaseline.windowFrame.height)
        // A positive on-screen raw frame is necessary, not sufficient: K can be
        // farther right. Reject a real nil/different frame after application.
        guard Self.valid(initialZoneFrame), screenFrame.contains(initialZoneFrame),
              initialZoneFrame.minX > screenFrame.minX else { throw Failure.invalidInitialSplitFrame }

        func proposal(_ baseline: Baseline, growth: CGFloat, frame: CGRect,
                      overflowReserve: CGFloat) throws -> Self {
            let requested = baseline.requestedLength + growth
            let fitting = baseline.fittingWidth + growth
            guard Self.valid(frame), screenFrame.contains(frame) else { throw Failure.nonfiniteDerivedGeometry }
            for (metric, width) in [(WidthMetric.requestedLength, requested),
                                    (.window, frame.width), (.fitting, fitting)] {
                guard width.isFinite, (width * scale).isFinite else { throw Failure.nonfiniteDerivedGeometry }
                guard width <= screenFrame.width / 2,
                      ceil(width * scale) <= halfDisplayPixels else {
                    throw Failure.exceedsHalfDisplayWidth(metric)
                }
            }
            guard requested <= 5000 else { throw Failure.exceedsAppKitLengthLimit }
            return Self(targetLeft: frame.minX, overflowReserve: overflowReserve,
                        delta: growth, requestedLength: requested,
                        predictedWindowFrame: frame, predictedFittingWidth: fitting)
        }
        return Split(main: try proposal(mainBaseline, growth: mainGrowth, frame: mainFrame, overflowReserve: 0),
                     zone: try proposal(zoneBaseline, growth: zoneGrowth, frame: zoneFrame, overflowReserve: reserve),
                     baselineMiddleSpan: middle, initialZoneFrame: initialZoneFrame)
    }

    /// Coordinates are global AX points. The caller supplies a revealed, stable
    /// own-window baseline and a current leading-menu boundary on the same screen.
    /// `leftAlignmentInset` is the MenuBarAgent layout inset; the similarly named
    /// NSView property is not a verified source for that server value.
    /// `retainedLeadingSpan` is measured space for known retained items to this
    /// divider's left, including their spacing. Zero preserves the ordinary plan.
    ///
    /// The 20-point clearance, 16-point ordinary overflow entry and 16-point fresh
    /// trailing spacing come from the independently inspected local layout code.
    /// Their applicability, including adjacent overflow insertion and a stable
    /// right edge, still needs validation after applying the one proposed width.
    init(screenFrame: CGRect, leadingMenuMaxX: CGFloat,
         baselineRequestedLength: CGFloat, baselineWindowFrame: CGRect,
         baselineFittingWidth: CGFloat, leftAlignmentInset: CGFloat,
         scale: CGFloat, isLeftToRight: Bool, hasDisplayExclusion: Bool,
         retainedLeadingSpan: CGFloat = 0) throws {
        guard isLeftToRight else { throw Failure.unsupportedLayoutDirection }
        guard !hasDisplayExclusion else { throw Failure.displayExclusion }
        guard Self.valid(screenFrame) else { throw Failure.invalidScreen }
        guard scale.isFinite, scale > 0,
              (screenFrame.width * scale).isFinite else { throw Failure.invalidScale }
        guard leadingMenuMaxX.isFinite,
              leadingMenuMaxX >= screenFrame.minX,
              leadingMenuMaxX <= screenFrame.maxX else { throw Failure.invalidLeadingMenuBoundary }
        // AppKit's positive fixed-length branch caps at 5000; a larger value
        // would not describe the baseline or apply the proposed affine delta.
        guard baselineRequestedLength.isFinite, baselineRequestedLength > 0,
              baselineRequestedLength <= 5000 else { throw Failure.invalidBaselineRequestedLength }
        guard Self.valid(baselineWindowFrame), screenFrame.contains(baselineWindowFrame),
              baselineWindowFrame.minY == screenFrame.minY else { throw Failure.invalidBaselineWindow }
        guard baselineFittingWidth.isFinite, baselineFittingWidth > 0 else {
            throw Failure.invalidBaselineFittingWidth
        }
        guard leftAlignmentInset.isFinite, leftAlignmentInset >= 0 else {
            throw Failure.invalidAlignmentInset
        }
        guard retainedLeadingSpan.isFinite, retainedLeadingSpan >= 0 else {
            throw Failure.invalidRetainedLeadingSpan
        }

        let reserve = 16 + max(0, 16 - leftAlignmentInset)
        let left = leadingMenuMaxX + 20 + reserve + retainedLeadingSpan
        let growth = baselineWindowFrame.minX - left
        guard left.isFinite, growth.isFinite else { throw Failure.nonfiniteDerivedGeometry }
        guard growth > 0 else { throw Failure.noPositiveExpansion }
        let requested = baselineRequestedLength + growth
        let windowWidth = baselineWindowFrame.width + growth
        let fittingWidth = baselineFittingWidth + growth

        // Check all three metrics independently. In particular, length 704 can
        // occupy 720 points with the baseline's 16 points of external padding.
        // Pixel rounding is used only to reject a width that cannot fit; it never
        // clamps or changes the derived target left edge.
        let halfDisplayPixels = floor(screenFrame.width * scale / 2)
        for (metric, width) in [(WidthMetric.requestedLength, requested),
                                (.window, windowWidth), (.fitting, fittingWidth)] {
            guard width.isFinite, (width * scale).isFinite else {
                throw Failure.nonfiniteDerivedGeometry
            }
            guard width <= screenFrame.width / 2,
                  ceil(width * scale) <= halfDisplayPixels else {
                throw Failure.exceedsHalfDisplayWidth(metric)
            }
        }
        guard requested <= 5000 else { throw Failure.exceedsAppKitLengthLimit }

        targetLeft = left
        overflowReserve = reserve
        delta = growth
        requestedLength = requested
        predictedWindowFrame = CGRect(x: left, y: baselineWindowFrame.minY,
                                      width: windowWidth, height: baselineWindowFrame.height)
        predictedFittingWidth = fittingWidth
    }

    private static func valid(_ frame: CGRect) -> Bool {
        !frame.isNull && !frame.isInfinite
            && frame.origin.x.isFinite && frame.origin.y.isFinite
            && frame.size.width.isFinite && frame.size.height.isFinite
            && frame.size.width > 0 && frame.size.height > 0
            && frame.maxX.isFinite && frame.maxY.isFinite
    }
}
