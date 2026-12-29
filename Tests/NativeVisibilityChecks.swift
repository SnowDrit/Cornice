import AppKit

/// Exercises the production planner with recorded point geometry. These checks
/// never create menu extras, write preferences, or connect to Accessibility.
@main
struct NativeVisibilityChecks {
    typealias Plan = NativeOverflowPlan
    typealias Layout = NativeOverflowLayout
    static let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)

    static func divider(_ right: CGFloat) -> Plan.Baseline {
        .init(requestedLength: 10, windowFrame: CGRect(x: right - 26, y: 0, width: 26, height: 30),
              fittingWidth: 26)
    }

    static func main() throws {
        var count = 0
        func check(_ condition: Bool, _ message: String, line: Int = #line) {
            guard condition else {
                print("FAIL (line \(line)) \(message)")
                exit(1)
            }
            count += 1
        }
        let toggle = CGRect(x: 1168, y: 0, width: 44, height: 30)
        // The helper grew before its origin caught up during a busy Space change.
        let previous = CGRect(x: 870, y: 0, width: 213, height: 30)
        let intermediate = CGRect(x: 870, y: 0, width: 233, height: 30)
        let final = CGRect(x: 850, y: 0, width: 233, height: 30)
        check(Layout.isResizingHelper(from: previous, through: intermediate, to: final),
              "new helper width at the old origin needs one more render pass")
        check(Layout.isResizingHelper(from: final, through: CGRect(x: 850, y: 0, width: 213, height: 30), to: previous),
              "the reverse transition can publish its smaller width first")
        check(!Layout.isResizingHelper(from: nil, through: intermediate, to: final),
              "a second failure cannot reuse the same resize")
        check(!Layout.isResizingHelper(from: previous, through: final, to: final),
              "a settled frame does not delay verification")
        check(!Layout.isResizingHelper(from: previous, through: intermediate.offsetBy(dx: 4, dy: 0), to: final),
              "independent helper movement is not a delayed resize")
        check(!Layout.isResizingHelper(from: previous, through: intermediate, to: final.offsetBy(dx: -8, dy: 0)),
              "a different anchor must still fail validation")
        let title = LeadingMenuGeometry.Measurement(maxX: 411, applicationMenuMaxX: 122)
        let estimate = title.preview(replacing: "ChatGPT", with: "Safari")
        check(estimate?.maxX == 411 && (98...106).contains(estimate?.applicationMenuMaxX ?? 0),
              "bound the first transition to a narrower title without inventing a new full menu")
        check(title.preview(replacing: nil, with: "Safari") == nil, "missing source name")
        check(title.preview(replacing: "x", with: "") == nil, "missing destination name")
        check(title.preview(replacing: "x", with: "A much longer title") == nil, "large changes require a real read")
        let unknown = LeadingMenuGeometry.Measurement(maxX: 411, applicationMenuMaxX: nil)
        check(unknown.preview(replacing: "Mail", with: "Books") == nil, "no estimate without a measured title")
        let badge = CGRect(x: 1028, y: 5, width: 20, height: 20)
        let noCapture = Layout(main: divider(1088), zone: divider(855), toggle: toggle,
                               originalPrivacy: nil, currentPrivacy: nil)
        let capture = Layout(main: divider(1088), zone: divider(855), toggle: toggle,
                             originalPrivacy: nil, currentPrivacy: badge)
        let withBadgeAtLaunch = Layout(main: divider(1088), zone: divider(807), toggle: toggle,
                                       originalPrivacy: badge, currentPrivacy: badge)
        let ended = Layout(main: divider(1088), zone: divider(807), toggle: toggle,
                           originalPrivacy: badge, currentPrivacy: nil)
        check(capture == withBadgeAtLaunch, "starting capture matches launching during capture")
        check(ended == noCapture, "recording end restores revealed geometry without a scan")
        check(capture.leadingSpan == 0 && capture.middleSpan == 48, "count middle badge once")
        let leading = Layout(main: divider(1088), zone: divider(855), toggle: toggle,
                             originalPrivacy: nil, currentPrivacy: badge.offsetBy(dx: -350, dy: 0))
        check(leading.leadingSpan == 48 && leading.middleSpan == 0, "leading badge")
        check(leading.zone == noCapture.zone && leading.main == noCapture.main, "leading badge moves neither anchor")
        let trailing = Layout(main: divider(1088), zone: divider(855), toggle: toggle,
                              originalPrivacy: nil, currentPrivacy: badge.offsetBy(dx: 90, dy: 0))
        check(trailing.main == divider(1040) && trailing.zone == divider(807), "right-side insertion")
        check(trailing.middleSpan == 0 && trailing.leadingSpan == 0, "no double counting of a right-side insertion")

        func plan(_ layout: Layout, _ leading: CGFloat, _ title: CGFloat?,
                  retaining width: CGFloat? = nil, partial: Bool = false,
                  rendererOnly: Bool = false,
                  marker: CGRect? = nil) throws -> Plan.Footprint {
            try Plan.maximal(screenFrame: screen, leadingMenuMaxX: leading,
                mainBaseline: partial ? layout.zone! : layout.main,
                zoneBaseline: partial ? nil : layout.zone, retainedZoneWidth: width,
                scale: 2, isLeftToRight: true, hasDisplayExclusion: false,
                retainedLeadingSpan: layout.leadingSpan, retainedMiddleSpan: partial ? 0 : layout.middleSpan,
                applicationMenuMaxX: title, middleIcons: layout.middleIcons,
                rendererOnly: rendererOnly, observedOverflowButton: marker)
        }
        let live = try plan(capture, 411, 119)
        check(live.main.requestedLength == 704 && live.main.predictedWindowFrame.width == 720,
              "privacy between dividers must not shrink the 720 pt main divider to 585 pt")
        check(live.zone?.predictedWindowFrame.maxX == 320, "middle badge in the adjacent layout")
        check(live.helperWhenMainOverflows?.maxX == 1040, "middle badge when the main divider yields")
        check(try plan(noCapture, 411, 119).helperWhenMainOverflows?.maxX == 1088, "capture ends")
        let ordinary = try plan(capture, 411, 119, partial: true)
        check(ordinary.zone == nil && ordinary.main.predictedWindowFrame.maxX == 807, "ordinary reveal keeps the right edge")
        check(ordinary.main.predictedWindowFrame.width == 720, "ordinary reveal uses a single bounded divider")
        let long = try plan(capture, 637, 123, retaining: live.zone?.predictedWindowFrame.width)
        check(long == live, "reuse the same widths across covered menu changes")
        let short = try plan(noCapture, 285, 123)
        check(short.zone!.predictedWindowFrame.width <= 285 + 20 - 123, "short-menu helper still participates at first fit")
        let icon = CGRect(x: 992, y: 3, width: 36, height: 24)
        let suffix = CGRect(x: 1100, y: 3, width: 40, height: 24)
        let measured = Layout(main: divider(1088), zone: divider(855), toggle: toggle,
                              originalPrivacy: nil, currentPrivacy: nil, revealedIcons: [icon, suffix, .zero])
        let withCapture = Layout(main: divider(1088), zone: divider(807), toggle: toggle,
                                 originalPrivacy: badge, currentPrivacy: nil,
                                 revealedIcons: [icon.offsetBy(dx: -48, dy: 0), badge, suffix])
        check(measured.middleIcons == [34...70], "measured distance ignores icons outside the ordinary group")
        check(measured == withCapture, "recording end keeps the same measured middle icons")
        let compact = try plan(measured, 285, 123)
        let compactLeft = compact.zone!.predictedWindowFrame.minX
        check(compactLeft - (34 - 7) >= 123 - 10 + 1, "the last visible slot must not discard the helper")
        check(compactLeft - 24 - 8 < 123 + 20, "on the short menu the expanded main has no room")
        check(compact.main == short.main, "short menu adaptation keeps the same main divider")
        let gap = Layout(main: divider(1088), zone: divider(855), toggle: toggle,
                         originalPrivacy: nil, currentPrivacy: nil, revealedIcons: [icon.offsetBy(dx: -50, dy: 0)])
        check(try plan(gap, 285, 123) == short, "never widen across an unmeasured gap")
        let plain = try plan(noCapture, 411, 122)
        // On 27.2.1 the screenshot at 23:44 matches a marker at x=861,
        // helper 886...1088 and expanded main 158...878. Own positions
        // looked valid but the native button led to a 202 pt blank slot.
        let recorded = try plan(capture, 411, 122)
        check(plain.main == live.main && plain.zone!.predictedWindowFrame.width == 218,
              "without recording, fill the entire 48 pt formerly reserved by the system")
        check(recorded.zone!.targetLeft <= plain.zone!.targetLeft && recorded.zone!.targetLeft < 144,
              "the retained system control permits a placement that also covers shorter titles")
        let shortWithBadge = try plan(capture, 285, 124, retaining: recorded.zone!.predictedWindowFrame.width)
        let longWithBadge = try plan(capture, 637, 102, retaining: shortWithBadge.zone!.predictedWindowFrame.width)
        check(shortWithBadge == recorded && longWithBadge == recorded,
              "the badge lets the three measured Spaces share both widths")
        check(plain.helperWhenMainOverflows!.minX - 720 - 8 <= 122 + 20,
              "the expanded main must miss the application title clearance")
        check(try plan(noCapture, 411, 122, retaining: 202) == plain,
              "an old helper that allowed the system arrow cannot be reused")
        check(try plan(measured, 411, 122, retaining: compact.zone!.predictedWindowFrame.width) == plain,
              "after leaving a short menu, enforce the expanded layout bound again")
        let reported = CGRect(x: 861, y: 7, width: 16, height: 16)
        let tightened = try plan(noCapture, 411, 122, retaining: 202, marker: reported)
        let tightenedWidth = tightened.zone!.predictedWindowFrame.width
        check(tightened.main == plain.main && tightenedWidth == 222,
              "settled arrow beside the helper tightens only the auxiliary divider")
        check(try plan(noCapture, 411, 122, retaining: tightenedWidth) == tightened,
              "removing the arrow must not undo the repair on the next timer tick")
        check(try plan(noCapture, 411, 122, retaining: tightenedWidth,
                       marker: reported.offsetBy(dx: 202 - tightenedWidth, dy: 0)) == tightened,
              "a persistent button never grows the helper in a loop")
        for marker in [reported.offsetBy(dx: -200, dy: 0), reported.offsetBy(dx: 0, dy: 50),
                       reported.offsetBy(dx: 50, dy: 0), .zero] {
            check(try plan(noCapture, 411, 122, retaining: 202, marker: marker) == plain,
                  "ignore unrelated or stale marker frames")
        }
        // All five styles use the system size in either direction.
        for shape in ["chevron", "chevron.compact", "arrow", "arrowtriangle", "sidebar"] {
            for direction in ["left", "right"] {
                let name = "\(shape).\(direction)" + (shape == "arrowtriangle" ? ".fill" : "")
                let native = NSImage(systemSymbolName: name, accessibilityDescription: nil)
                let image = StatusItemLayout.toggleImage(named: name)
                check(image?.isTemplate == true && image?.size == native?.size, "system size for \(name)")
            }
        }
        let button = NSView()
        let content = NSView()
        content.addSubview(button)
        button.translatesAutoresizingMaskIntoConstraints = false
        let padding = content.widthAnchor.constraint(equalTo: button.widthAnchor, constant: 16)
        padding.isActive = true
        check(StatusItemLayout.horizontalPadding(in: content, around: button) === padding,
              "find the outer width without forcing layout")
        let duplicate = content.widthAnchor.constraint(equalTo: button.widthAnchor, constant: 16)
        duplicate.isActive = true
        check(StatusItemLayout.horizontalPadding(in: content, around: button) == nil,
              "do not change an ambiguous width relation")
        duplicate.isActive = false
        check(StatusItemLayout.toggleLength == 28, "keep the original control width")
        check(StatusItemLayout.updateTogglePadding(padding, paired: true), "update the layout after changing insets")
        check(padding.constant == 24, "place the short-menu reserve outside the button")
        check(!StatusItemLayout.updateTogglePadding(padding, paired: true), "skip layout for unchanged insets")
        check(padding.constant == 24, "padding never accumulates on repeated draws")
        check(StatusItemLayout.updateTogglePadding(padding, paired: false), "restore insets for a single divider")
        check(padding.constant == 16, "a single group uses the normal system insets")
        padding.constant = 20
        check(!StatusItemLayout.updateTogglePadding(padding, paired: true), "skip layout for unexpected insets")
        check(padding.constant == 20, "leave unfamiliar AppKit geometry alone")
        padding.constant = 16
        padding.isActive = false
        check(!StatusItemLayout.updateTogglePadding(padding, paired: true), "skip layout for an inactive constraint")
        check(padding.constant == 16 && !padding.isActive, "ignore inactive constraints")
        padding.isActive = true
        check(StatusItemLayout.updateTogglePadding(padding, paired: true), "reapply after AppKit restores default insets")
        let controlWidth = StatusItemLayout.toggleLength + padding.constant
        // Measured native rows on 27.2.1, with the same six ordinary
        // items and the clock on each side of the date change. The final
        // item does not publish an AX frame. Its neighbour does.
        for originalRight: CGFloat in [1088, 1091] {
            // On the recorded row an unpadded control leaves room for two
            // ordinary icons. Their combined slot is 69 pt; the title ends at 275.
            let right = originalRight - (controlWidth - 44)
            check(right - 720 - 69 < 275 + 20, "force the last two icons out before the helper disappears")
            let control = CGRect(x: right + 80, y: 0, width: controlWidth, height: 30)
            let slot = CGRect(x: right - 26 - 62, y: 3, width: 24, height: 24)
            let row = Layout(main: divider(right), zone: divider(right - 233), toggle: control,
                             originalPrivacy: nil, currentPrivacy: nil, revealedIcons: [slot])
            let normal = try plan(row, 411, 122)
            let incomplete = Layout(main: row.main, zone: row.zone, toggle: control,
                                    originalPrivacy: nil, currentPrivacy: nil)
            let recovered = try plan(incomplete, 285, 124, rendererOnly: true)
            let recoveredWidth = recovered.zone!.predictedWindowFrame.width
            check((145...164).contains(recovered.zone!.targetLeft),
                  "a startup returning only system controls must leave no room for the arrow")
            check(try plan(incomplete, 285, 124, retaining: recoveredWidth, rendererOnly: true) == recovered,
                  "the renderer-only correction is stable across verifications")
            let conservative = try plan(incomplete, 285, 124)
            let oldWidth = conservative.zone!.predictedWindowFrame.width
            let arrow = CGRect(x: right - oldWidth - 25, y: 7, width: 16, height: 16)
            check(try plan(incomplete, 285, 124, retaining: oldWidth, marker: arrow) == recovered,
                  "a settled arrow repairs a missing slot even if other applications responded")
            check(try plan(incomplete, 285, 124, retaining: recoveredWidth) == recovered,
                  "timer verification cannot reintroduce the repaired arrow")
            check(try plan(incomplete, 285, 124, retaining: oldWidth,
                           marker: arrow.offsetBy(dx: -100, dy: 0)) == conservative,
                  "a different button cannot relax a missing slot boundary")
            check(try plan(row, 285, 124, rendererOnly: true) == plan(row, 285, 124),
                  "a measured slot takes precedence over the fallback")
            let safari = try plan(incomplete, 637, 102, retaining: recoveredWidth, rendererOnly: true)
            check(safari.zone!.targetLeft < 144 && safari.main == recovered.main,
                  "renderer-only startup still covers the longer menu")
            check(try plan(incomplete, 285, 124, retaining: safari.zone!.predictedWindowFrame.width,
                           rendererOnly: true) == recovered, "renderer-only quick return")
            check(try plan(incomplete, 240, 124, rendererOnly: true) == plan(incomplete, 240, 124),
                  "a missing row cannot advance first fit beyond one overflow slot")
            let empty = Layout(main: row.main, zone: divider(right - 26), toggle: control,
                               originalPrivacy: nil, currentPrivacy: nil)
            check(try plan(empty, 285, 124, rendererOnly: true) == plan(empty, 285, 124),
                  "adjacent dividers cannot imply a missing ordinary group")
            let small = try plan(row, 285, 124, retaining: normal.zone!.predictedWindowFrame.width)
            let large = try plan(row, 637, 102, retaining: small.zone!.predictedWindowFrame.width)
            let back = try plan(row, 285, 124, retaining: large.zone!.predictedWindowFrame.width)
            check(small == normal, "the two neighbouring menus share both divider widths")
            check([small, large, back].allSatisfy { $0.main == normal.main }, "keep the main divider stationary")
            check((145...164).contains(small.zone!.targetLeft), "short menu hides the final icon and the arrow")
            check(large.zone!.targetLeft < 144, "even a narrow application title has no arrow")
            check((145...164).contains(back.zone!.targetLeft), "never retain a width that leaks the final icon")

            let privacy = CGRect(x: right - 60, y: 5, width: 20, height: 20)
            let liveRow = Layout(main: row.main, zone: row.zone, toggle: control,
                                 originalPrivacy: nil, currentPrivacy: privacy.offsetBy(dx: 26, dy: 0),
                                 revealedIcons: [slot])
            let launchDuringCapture = Layout(main: row.main, zone: divider(right - 281), toggle: control,
                originalPrivacy: privacy, currentPrivacy: privacy, revealedIcons: [slot.offsetBy(dx: -48, dy: 0)])
            check(liveRow == launchDuringCapture, "capture at launch and during use give the same row")
            let afterCapture = Layout(main: row.main, zone: launchDuringCapture.zone, toggle: control,
                originalPrivacy: privacy, currentPrivacy: nil, revealedIcons: [slot.offsetBy(dx: -48, dy: 0)])
            check(afterCapture == row, "recover the short-menu slot when recording ends")
            let withPrivacy = try plan(liveRow, 411, 122, retaining: normal.zone!.predictedWindowFrame.width)
            let nextSpace = try plan(liveRow, 637, 102, retaining: withPrivacy.zone!.predictedWindowFrame.width)
            let endedOnShort = try plan(afterCapture, 285, 124, retaining: nextSpace.zone!.predictedWindowFrame.width)
            check(withPrivacy == nextSpace && withPrivacy.main == normal.main,
                  "no change to either width when switching to the longer menu while recording")
            check(endedOnShort.main == normal.main && (145...164).contains(endedOnShort.zone!.targetLeft),
                  "switching to a short menu while recording ends restores the last hidden slot")
            check(try plan(afterCapture, 285, 124, retaining: endedOnShort.zone!.predictedWindowFrame.width)
                  == endedOnShort, "the next observation keeps the restored widths")
        }
        let adapted = Layout(main: divider(1132), zone: divider(899), toggle: toggle.offsetBy(dx: 44, dy: 0),
                             originalPrivacy: nil, currentPrivacy: nil, rowOffset: -44)
        check(adapted == noCapture, "44 pt change beyond both anchors")
        let helper = CGRect(x: 1062, y: 0, width: 26, height: 30)
        check(adapted.confirmsTranslation(actualToggle: toggle, narrowMain: nil, retainedHelper: helper, mainWidth: 720),
              "surviving helper and control corroborate a common row shift")
        check(!adapted.confirmsTranslation(actualToggle: toggle, narrowMain: nil,
                retainedHelper: helper.offsetBy(dx: 44, dy: 0), mainWidth: 720), "independent toggle movement")
        check(!adapted.confirmsTranslation(actualToggle: toggle, narrowMain: nil,
                retainedHelper: helper.offsetBy(dx: 12, dy: 0), mainWidth: 720), "12 pt mismatch stays rejected")
        check(!adapted.confirmsTranslation(actualToggle: toggle, narrowMain: nil, retainedHelper: nil, mainWidth: 720),
              "a single unknown anchor is insufficient")
        check(adapted.confirmsTranslation(actualToggle: toggle, narrowMain: divider(1088).windowFrame,
                                         retainedHelper: nil, mainWidth: nil), "partial reveal uses the narrow main")
        for (rtl, excluded, scale, middle, title) in [
            (true, false, CGFloat(2), CGFloat(0), CGFloat(90)),
            (false, true, 2, 0, 90), (false, false, 0, 0, 90), (false, false, 2, -1, 90),
            (false, false, 2, .nan, 90), (false, false, 2, 300, 90),
            (false, false, 2, 0, .nan), (false, false, 2, 0, 420)
        ] {
            do {
                _ = try Plan.maximal(screenFrame: screen, leadingMenuMaxX: 411,
                    mainBaseline: divider(1088), zoneBaseline: divider(807), scale: scale,
                    isLeftToRight: !rtl, hasDisplayExclusion: excluded, retainedMiddleSpan: middle,
                    applicationMenuMaxX: title)
                check(false, "unsupported geometry accepted")
            } catch is Plan.Failure { count += 1 }
        }
        let bar = CGRect(x: 0, y: 0, width: 1440, height: 30)
        func window(y: CGFloat, height: CGFloat, layer: Int = 101, owner: Int = 1,
                    alpha: CGFloat = 1) -> [String: Any] {
            let bounds = CGRect(x: 1000, y: y, width: 360, height: height)
            return [kCGWindowBounds as String: bounds.dictionaryRepresentation,
                    kCGWindowOwnerPID as String: NSNumber(value: owner),
                    kCGWindowLayer as String: NSNumber(value: layer),
                    kCGWindowAlpha as String: NSNumber(value: Double(alpha))]
        }
        func observation(_ windows: [[String: Any]]?) -> MenuBarInteraction.Observation {
            MenuBarInteraction.observation(windowInfo: windows, barFrames: [bar],
                                           systemPanelOwnerPIDs: [81], notificationCenterPIDs: [82])
        }
        let dropdown = window(y: 30, height: 360)
        check(observation(nil) == .unavailable, "missing window metadata")
        check(observation([[:]]) == .unavailable, "missing bounds")
        check(observation([[:], dropdown]) == .open, "an identified menu still holds a lock")
        check(observation([dropdown]) == .open, "dropdown")
        check(observation([window(y: 0, height: 30, layer: 25)]) == .closed, "the menu bar itself")
        check(observation([window(y: 42, height: 410, layer: 0, owner: 81)]) == .open, "Control Center")
        check(observation([window(y: 43, height: 410)]) == .closed, "a detached window")
        check(observation([window(y: 0, height: 900, layer: 0, owner: 82)]) == .notificationCenter,
              "Notification Center waiting can be identified without reading its contents")
        check(observation([window(y: 0, height: 900, layer: 0, owner: 82, alpha: 0)]) == .closed,
              "fully transparent system panel does not delay a click")
        check(observation([window(y: 30, height: 380, alpha: 0)]) == .closed, "finished fading out")
        check(observation([window(y: 30, height: 380, alpha: 0.01)]) == .open, "partially visible")
        check(observation([window(y: 0, height: 900, layer: 0)]) == .closed, "ordinary full-height window")
        check(observation([window(y: 30, height: 100, layer: 200)]) == .closed, "help tooltip")

        let clock = CGRect(x: 1300, y: 0, width: 140, height: 30)
        func overClock(_ x: CGFloat, _ y: CGFloat, inBar: Bool = true) -> Bool {
            MenuBarHitTest.containsClock(point: CGPoint(x: x, y: y), frames: [.null, clock], inMenuBar: inBar)
        }
        check(overClock(1300, 0) && overClock(1439.5, 29.5), "clock includes its visible edges")
        check(!overClock(1299.5, 1) && !overClock(1300, 30), "no hover zone beside or below clock")
        check(!overClock(1400, 1, inBar: false), "outside the current menu bar")
        check(!overClock(.nan, 1), "invalid pointer")
        let appKitBar = MenuBarPointerRegion.frame(screenFrame: screen,
            visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 878), nominalHeight: 22,
            statusWindowFrames: [toggle.offsetBy(dx: 0, dy: 870)])
        check(appKitBar.height == 30 && appKitBar.maxY == 900, "use the full status window band")
        check(MenuBarPointerRegion.contains(point: CGPoint(x: 100, y: 900),
            screenFrame: screen, menuBarHeight: appKitBar.height), "the top screen edge is still in the bar")
        check(!MenuBarPointerRegion.contains(point: CGPoint(x: 100, y: 869.5),
            screenFrame: screen, menuBarHeight: appKitBar.height), "leaving the bar starts below the band")

        let start = ContinuousClock.now
        var collapse = MenuBarAutoCollapse.waitingForVisit
        var observations = 0
        func interaction(_ active: Bool) -> Bool {
            observations += 1
            return active
        }
        func sample(_ ms: Int, inside: Bool = false, busy: Bool = false, delay: Double = 3) -> Bool {
            collapse.shouldCollapse(inMenuBar: inside, delay: delay,
                now: start + .milliseconds(ms), interactionActive: interaction(busy))
        }
        check(!sample(0) && !sample(5100), "keyboard reveal waits for a visit")
        check(!sample(5200, inside: true) && observations == 0, "no window reads before leaving")
        check(!sample(5400) && !sample(8399) && sample(8400), "respect the requested delay")
        check(!sample(8500) && !sample(12000), "collapse fires once")
        collapse = .visited
        check(!sample(12100) && sample(15100), "button click counts between samples")
        collapse = .visited
        check(!sample(16000) && !sample(19000, busy: true), "do not collapse under a menu")
        check(!sample(19500) && !sample(22499) && sample(22500), "restart after a menu closes")
        collapse = .visited
        check(!sample(23000) && !sample(25900, inside: true) && !sample(26100) && sample(29100),
              "returning to the bar cancels the previous countdown")
        collapse = .visited
        check(!sample(30000), "start a new countdown")
        collapse = .visited
        check(!sample(33000, delay: 0.2) && sample(33200, delay: 0.2), "fresh reveal and minimum delay")
        collapse = .visited
        check(!sample(34000), "a new reveal can be armed after firing")
        collapse = .waitingForVisit
        let previousReads = observations
        check(!sample(39000) && observations == previousReads, "disabling clears a pending collapse")

        let scope = MenuBarClassificationScope(screenID: 1, screenFrame: screen, menuBarHeight: 22,
            mainWindowFrame: noCapture.main.windowFrame, zoneWindowFrame: noCapture.zone?.windowFrame)
        check(scope?.contains(clock) == true && scope?.contains(badge) == true, "scope includes native controls")
        check(scope?.contains(clock.offsetBy(dx: 1, dy: 0)) == false, "cross-display frame is ambiguous")
        check(MenuBarAccessIssue.detect(accessibilityGranted: false, visibilityAvailable: true)
              == .accessibilityRequired, "macOS 27 missing grant")
        check(MenuBarAccessIssue.detect(accessibilityGranted: true, visibilityAvailable: true)
              == nil, "macOS 27 readiness")

        let pBefore = try plan(noCapture, 411, 122)
        let pDuring = try plan(capture, 411, 122, retaining: pBefore.zone!.predictedWindowFrame.width)
        let pAfter = try plan(ended, 411, 122, retaining: pDuring.zone!.predictedWindowFrame.width)
        check(pDuring.main == pBefore.main && pAfter == pBefore, "recording cycle returns to original widths")
        check(pDuring.helperWhenMainOverflows?.maxX == 1040 && pAfter.helperWhenMainOverflows?.maxX == 1088,
              "only the surviving anchor follows the privacy control")
        let shiftedAgain = Layout(main: divider(1088), zone: divider(855), toggle: toggle,
                                  originalPrivacy: nil, currentPrivacy: nil, rowOffset: 44)
        check(shiftedAgain.main == divider(1132) && shiftedAgain.zone == divider(899),
              "removing a right-side extra advances both anchors")
        let moved = CGRect(x: 1184, y: 4, width: 20, height: 20)
        let insert = Layout(main: divider(1088), zone: divider(855), toggle: toggle,
                            originalPrivacy: nil, currentPrivacy: moved, rowOffset: -48)
        check(insert.main == divider(1040) && insert.zone == divider(807)
              && insert.middleSpan == 0, "indicator beyond the toggle is counted once")
        check(!adapted.confirmsTranslation(actualToggle: toggle.insetBy(dx: 4, dy: 0),
              narrowMain: divider(1088).windowFrame, retainedHelper: nil, mainWidth: nil),
              "a resized toggle is not a row translation")
        check(!adapted.confirmsTranslation(actualToggle: toggle,
              narrowMain: divider(1088).windowFrame.offsetBy(dx: 0, dy: 12),
              retainedHelper: nil, mainWidth: nil), "a different row cannot corroborate an offset")
        check(try plan(capture, 411, 122).main.requestedLength == 704,
              "exact current application title and badge")
        check(try plan(noCapture, 411, 122, partial: true).main.predictedWindowFrame.maxX == 855,
              "partial reveal without recording")
        let crowded = Layout(main: divider(904), zone: divider(623), toggle: toggle,
                             originalPrivacy: badge.offsetBy(dx: -184, dy: 0),
                             currentPrivacy: badge.offsetBy(dx: -184, dy: 0))
        let inside = try plan(crowded, 411, 122, partial: true)
        check(inside.main.predictedWindowFrame == CGRect(x: 0, y: 0, width: 623, height: 30),
              "crowded ordinary group stays on screen")
        check(inside.main.requestedLength == 607 && inside.main.predictedFittingWidth == 623,
              "crowded ordinary group preserves the difference between window and request")
        let nonzeroOrigin = try Plan.maximal(
            screenFrame: CGRect(x: 32, y: 0, width: 1440, height: 900),
            leadingMenuMaxX: 411, mainBaseline: divider(623.25), scale: 2,
            isLeftToRight: true, hasDisplayExclusion: false, applicationMenuMaxX: 122)
        check(nonzeroOrigin.main.predictedWindowFrame.minX == 32.25,
              "round available space down to the physical pixel before widening")
        check(try plan(noCapture, 411, nil).zone!.predictedWindowFrame.width == 26,
              "unknown title uses existing conservative sizing")
        check(try plan(noCapture, 411, 122, retaining: 26).zone!.predictedWindowFrame.width > 26,
              "do not retain an undersized helper when it leaves space for overflow")

        func rendered(_ proposal: Plan, at frame: CGRect? = nil, length: CGFloat? = nil,
                      fitting: CGFloat? = nil) -> Plan.Baseline {
            .init(requestedLength: length ?? proposal.requestedLength,
                  windowFrame: frame ?? proposal.predictedWindowFrame,
                  fittingWidth: fitting ?? proposal.predictedFittingWidth)
        }
        let both = try plan(capture, 411, 122)
        let mainHost = CGRect(x: 1062, y: 0, width: 720, height: 30)
        let mainObserved = rendered(both.main, at: mainHost)
        let helperObserved = rendered(both.zone!, at: both.helperWhenMainOverflows!)
        func valid(_ main: Plan.Baseline, _ helper: Plan.Baseline, control: CGRect? = nil) -> Bool {
            capture.accepts(both, screenWidth: screen.width, actualToggle: control ?? toggle,
                            expanded: [main, helper])
        }
        check(valid(mainObserved, helperObserved), "recorded two-divider layout with a privacy badge")
        check(valid(rendered(both.main), rendered(both.zone!)), "adjacent dividers")
        check(!valid(mainObserved, rendered(both.zone!)), "inconsistent combination of the two layouts")
        check(!valid(mainObserved, helperObserved.offsetBy(12)), "do not mask the old 12 pt discrepancy")
        check(!valid(mainObserved, helperObserved.offsetBy(48)), "privacy is part of the observed anchor")
        check(!valid(mainObserved, helperObserved, control: toggle.offsetBy(dx: 2, dy: 0)), "toggle moved independently")
        check(!valid(rendered(both.main, at: mainHost.offsetBy(dx: 0, dy: 2)), helperObserved),
              "host outside the menu row")
        check(!valid(rendered(both.main, fitting: 718), helperObserved), "fitting width changed")
        check(!valid(rendered(both.main, length: 10), helperObserved), "stale window after length was restored")
        check(!valid(rendered(both.main, at: mainHost.insetBy(dx: -1, dy: 0)), helperObserved),
              "window exceeds half the screen")
        check(!capture.accepts(both, screenWidth: screen.width, actualToggle: toggle, expanded: [mainObserved]),
              "missing helper")
        let partialObserved = rendered(ordinary.main, at: mainHost.offsetBy(dx: -200, dy: 0))
        check(capture.accepts(ordinary, screenWidth: screen.width, actualToggle: toggle,
              expanded: [partialObserved], narrowMain: capture.main), "ordinary reveal, zone in overflow")
        check(!capture.accepts(ordinary, screenWidth: screen.width, actualToggle: toggle,
              expanded: [partialObserved], narrowMain: capture.main.offsetBy(2)), "narrow main moved")
        check(!capture.accepts(ordinary, screenWidth: screen.width, actualToggle: toggle,
              expanded: [partialObserved]), "ordinary reveal needs its narrow anchor")
        let single = Layout(main: noCapture.main, zone: nil, toggle: toggle,
                            originalPrivacy: nil, currentPrivacy: nil)
        let singlePlan = try plan(single, 411, 122)
        check(single.accepts(singlePlan, screenWidth: screen.width, actualToggle: toggle,
              expanded: [mainObserved]), "single divider in overflow")
        check(!single.accepts(singlePlan, screenWidth: screen.width, actualToggle: toggle,
              expanded: []), "missing only divider")
        func item(_ owner: String, _ name: String, _ title: String?) -> MenuBarItem {
            MenuBarItem(ownerBundleID: owner, ownerName: name, index: 0, title: title, frame: nil)
        }
        let system = item("com.apple.MenuBarAgent", "MenuBarAgent", "AirDrop")
        check(system.displayLabel(inputSource: "ABC") == ("AirDrop", nil), "system item name")
        check(system.id == "com.apple.MenuBarAgent-Item-0", "the label does not change item identity")
        check(item("com.apple.Siri", "Siri", "Spotlight").displayLabel(inputSource: "ABC") == ("Spotlight", nil),
              "hosted Spotlight")
        check(item("com.apple.campo", "Siri", "Spotlight").displayLabel(inputSource: "ABC") == ("Spotlight", nil),
              "macOS 27.2.1 Spotlight host")
        check(item("com.apple.TextInputMenuAgent", "TextInputMenuAgent", nil).displayLabel(inputSource: "Источник ввода")
              == ("Источник ввода", nil), "localized input source name")
        check(item("app.example", "Example", " example ").displayLabel(inputSource: "ABC") == ("Example", nil),
              "do not duplicate application names")
        check(item("app.example", "Example", "Paused").displayLabel(inputSource: "ABC") == ("Example", "Paused"),
              "keep distinct item details")
        check(Plan.Failure.insufficientMaximalWidth.dependsOnMenuWidth, "a short menu can be transitional")
        check(Plan.Failure.invalidInitialSplitFrame.dependsOnMenuWidth, "short-menu helper preflight")
        check(Plan.Failure.retainedHelperCannotFit.dependsOnMenuWidth, "a long menu can be transitional")
        check(!Plan.Failure.displayExclusion.dependsOnMenuWidth, "display changes cannot wait for an app")
        check(!Plan.Failure.invalidDividerOrder.dependsOnMenuWidth, "wrong roles need a new measurement")
        check(!Plan.Failure.exceedsHalfDisplayWidth(.window).dependsOnMenuWidth, "invalid dimensions fail immediately")
        print("PASS: \(count) native visibility checks")
    }
}
