//
//  SeparatorController.swift
//  Cornice
//

import AppKit
import OSLog
import QuartzCore

/// The dividers mark groups; the separate toggle controls their visibility.
/// Positions belong to the user and are never rewritten by this controller.
/// The leftmost of two dividers always marks the always-hidden group.
///
/// macOS 26 uses expanded status items to displace their neighbours. macOS 27
/// uses bounded native overflow. Clock clicks go directly to macOS.
@MainActor
final class SeparatorController: NSObject {

    private static let dividerWidth: CGFloat = 10

    /// How far past the left edge of the screen a widened divider carries its own right
    /// edge.
    private static let overshoot: CGFloat = 40

    /// How long the bar takes to put everything back after a width changes, before its
    /// frames mean anything again.
    private static let settleTime: TimeInterval = 0.5

    /// The divider retained when the optional zone is disabled. Its native
    /// autosave identity stays with the item when the user swaps divider roles.
    private var boundary: NSStatusItem

    private enum DividerSlot: String {
        case original = "CorniceBoundary"
        case secondary = "CorniceAlwaysHidden"

        var other: DividerSlot { self == .original ? .secondary : .original }
    }

    static let retainedDividerIdentityKey = "retainedDividerAutosaveName"

    /// Only single-divider mode needs a durable object identity. Its remaining
    /// divider can be dragged beyond the inactive slot's old saved position.
    /// With two dividers, roles always follow actual frames and ignore this key.
    /// Older versions always retained CorniceBoundary, so missing data uses it.
    static func initialMainAutosaveName(alwaysHiddenEnabled: Bool,
                                        persistentDomain: [String: Any]) -> String {
        guard !alwaysHiddenEnabled,
              let name = persistentDomain[retainedDividerIdentityKey] as? String,
              let slot = DividerSlot(rawValue: name) else { return DividerSlot.original.rawValue }
        return slot.rawValue
    }

    /// The second divider, present only while the always hidden zone is switched on.
    /// A third permanent item costs a slot in the menu bar, which is the exact resource
    /// this application exists to save, so it is not created until it is asked for.
    private var extraDivider: NSStatusItem?

    /// A divider remains reusable until its delayed removal actually happens.
    /// Otherwise a rapid off/on creates two owners of the same autosave name.
    private var retiringDivider: NSStatusItem?
    /// macOS 27 removes autosaved positions asynchronously when uninstalling an
    /// item. Keep the disabled optional slot at zero width until it is reused.
    /// It is outside group ordering and consumes no window or button width.
    private var dormantDivider: NSStatusItem?
    private var dividerLifecycleTask: Task<Void, Never>?
    private var dividerLifecycleGeneration = 0
    private var isChangingDividers: Bool { dividerLifecycleTask != nil }
    private let collapsedDividers = CollapsedStatusItem(restoredLength: dividerWidth)

    /// The dividers, left to right. Jobs follow this order, see the note above.
    private var ordered: [NSStatusItem] = []

    /// Right edge of each divider, kept from the last time it could be read.
    private var anchors: [ObjectIdentifier: CGFloat] = [:]

    /// The chevron. Never resized, so it draws like any other status icon.
    private var toggle: NSStatusItem

    private let onToggle: (_ hiding: Bool, _ fromButton: Bool) -> Void
    private var pinTimer: Timer?
    private var lastPinnedAt = Date.distantPast
    private var lastWidthChange = Date.distantPast
    private var expectedToggleX: CGFloat?

    private struct AppearancePreferences: Equatable {
        let alwaysHiddenEnabled: Bool
        let dividerThickness: Double
        let dividerHeight: Double
        let toggleSymbol: Preferences.ToggleSymbol

        init() {
            let preferences = Preferences.shared
            alwaysHiddenEnabled = preferences.alwaysHiddenEnabled
            dividerThickness = preferences.dividerThickness
            dividerHeight = preferences.dividerHeight
            toggleSymbol = preferences.toggleSymbol
        }
    }
    private var lastAppearancePreferences: AppearancePreferences?
    // Both divider roles and the two directions of the current toggle are
    // reused across visibility changes, including the deferred verification.
    private var dividerImages: [Bool: NSImage] = [:]
    private var toggleImages: [String: NSImage] = [:]

    // macOS 27 stops laying out oversized spacers. Measure only with
    // every item revealed, then retain group membership while the bar collapses.
    private var nativeRecords: [MacOS27MenuBarSnapshot.Record]?
    private var rendererOnlySnapshot = false
    private var nativeClassificationScope: MenuBarClassificationScope?
    private var nativeScanTask: Task<Void, Never>?
    private var nativeScanGeneration = 0
    private var nativeLayoutNeedsRefresh = false
    private(set) var isRearranging = false {
        didSet { if isRearranging != oldValue { onPointerTrackingChange?() } }
    }
    private var isFinishingRearrangement = false
    private var nativeClockFrames: [CGRect] = []
    private var clockLastVisited: Date?
    private var isShuttingDown = false
    private var lastAccessibilityGranted = AccessibilityPermission.isGranted
    private var clockMouseMonitor: Any?
    private var localMouseMonitor: Any?
    private typealias OverflowBaseline = NativeOverflowPlan.Baseline
    private var overflowBaselines: [ObjectIdentifier: OverflowBaseline] = [:]
    private var overflowToggleBaseline: CGRect?
    private var retainedOverflowHelperWidth: CGFloat?
    private var helperFrameBeforeResize: CGRect?
    private var originalBehaviors: [ObjectIdentifier: NSStatusItem.Behavior] = [:]
    private var passiveDividerWindows: [ObjectIdentifier: NSWindow] = [:]
    private var overflowTask: Task<Void, Never>?
    private var overflowGeneration = 0
    private struct OverflowIdentity: Equatable {
        let item: ObjectIdentifier
        let plan: NativeOverflowPlan
    }
    /// Only confirmed rows. A Space can become visible before
    /// its menu owner starts answering accessibility requests again.
    private var recentMenus: [(owner: NSRunningApplication, menu: LeadingMenuGeometry.Measurement)] = []
    private var settledRow: NativeOverflowLayout?
    private var rowOffset: CGFloat = 0
    private var rejectedOverflowPlan: (items: [OverflowIdentity], leadingMaxX: CGFloat)?
    private var appliedOverflowPlan: [OverflowIdentity]?
    private var overflowVerificationTask: Task<Void, Never>?
    private var verificationOwner: pid_t?
    private var menuOwnerObservation: NSKeyValueObservation?
    private var leadingReadFailure: String?
    private var transientReadRetries = 0
    private var lastLoggedOverflowPosition: [DividerPosition] = []
    private var visibilityRequestedAt: ContinuousClock.Instant?
    private var waitingForInteraction: (reason: MenuBarInteraction.Blocker, since: ContinuousClock.Instant)?
    private var nativeApplyDeferred = false {
        didSet { if nativeApplyDeferred != oldValue { onPointerTrackingChange?() } }
    }
    private var refreshDeferred = false
    private var menuObservation = MenuBarInteraction.Observation.closed
    private var menuObservedAt: ContinuousClock.Instant?
    private var ownTrackingMenus: Set<ObjectIdentifier> = []
    private var lastMenuInteraction: ContinuousClock.Instant?
    private var lastMenuReading: ContinuousClock.Instant?
    var onPointerTrackingChange: (() -> Void)?

    var needsPointerTracking: Bool {
        guard #available(macOS 27, *), !isShuttingDown else { return false }
        return isRearranging || nativeApplyDeferred || Preferences.shared.revealOnClockHover
    }

    /// Use the same full status-window band for hover and automatic collapse.
    private var menuBarFrames: [CGRect] {
        NSScreen.screens.map { screen in
            let height = clockMenuBarHeight(on: screen)
            return CGRect(x: screen.frame.minX, y: screen.frame.maxY - height,
                          width: screen.frame.width, height: height)
        }
    }

    func isInMenuBar(_ point: CGPoint) -> Bool {
        NSScreen.screens.contains { screen in
            MenuBarPointerRegion.contains(point: point, screenFrame: screen.frame,
                                          menuBarHeight: clockMenuBarHeight(on: screen))
        }
    }

    /// Native menus belong to other processes; our run loop keeps ticking while
    /// they track. Never resize their anchor or auto-collapse underneath them.
    var isMenuBarInteractionActive: Bool { interactionBlocker != nil }

    private var interactionBlocker: MenuBarInteraction.Blocker? {
        let now = ContinuousClock.now
        if !ownTrackingMenus.isEmpty || NSEvent.pressedMouseButtons != 0 {
            lastMenuInteraction = now
            return ownTrackingMenus.isEmpty ? .mouseButton : .ownMenu
        }
        if menuObservedAt.map({ now - $0 >= .milliseconds(200) }) ?? true {
            menuObservation = MenuBarInteraction.hasOpenMenu(barFrames: menuBarFrames.map(ScreenGeometry.toAX))
            menuObservedAt = now
        }
        if menuObservation != .closed { lastMenuInteraction = now }
        switch menuObservation {
        case .open: return .menuOrPanel
        case .notificationCenter: return .notificationCenter
        case .unavailable: return .windowMetadata
        case .closed:
            if let lastMenuInteraction, now - lastMenuInteraction < .milliseconds(300) { return .cooldown }
            return nil
        }
    }

    /// Delay a change to the row while a menu is using it. Record transitions,
    /// never window titles or contents, nor a message on every pointer tick.
    private func deferForInteraction(refreshLayout: Bool = false) -> Bool {
        guard let reason = interactionBlocker else {
            if let wait = waitingForInteraction {
                logVisibility("menu interaction ended after \(ContinuousClock.now - wait.since)")
                waitingForInteraction = nil
            }
            return false
        }
        if waitingForInteraction?.reason != reason {
            logVisibility("visibility waiting for \(reason.rawValue)")
            waitingForInteraction = (reason, waitingForInteraction?.since ?? .now)
        }
        nativeApplyDeferred = true
        refreshDeferred = refreshDeferred || refreshLayout
        return true
    }

    private func finishVisibilityRequest(_ result: String) {
        guard let start = visibilityRequestedAt else { return }
        visibilityRequestedAt = nil
        logVisibility("request to \(result): \(ContinuousClock.now - start)")
    }

    private var visibilityMode = "spacing"

    /// Where the toggle starts out on a first run, measured from the right-hand end of
    /// the bar. Zero asks for the rightmost slot macOS will give a third-party item.
    /// After that it is the user's to move, like any other status icon.
    private static let togglePosition = 0.0
    private static let togglePositionKey = "NSStatusItem Preferred Position CorniceToggle"

    private(set) var isHiding = false

    /// Whether the always hidden zone is currently open, meaning its divider is narrow.
    private(set) var isZoneOpen = false

    /// Shown on right-click. An agent with no Dock icon has no other way to reach its
    /// settings or to quit.
    var contextMenu: NSMenu?

    /// Only explicit clicks and shortcuts report access problems. Automatic
    /// hiding and recovery keep using the non-interactive state setters.
    var onAccessIssue: ((MenuBarAccessIssue) -> Void)?

    private var accessIssue: MenuBarAccessIssue? {
        guard #available(macOS 27, *) else { return nil }
        return .detect(accessibilityGranted: AccessibilityPermission.isGranted,
                       visibilityAvailable: true)
    }

    init(onToggle: @escaping (Bool, Bool) -> Void = { _, _ in }) {
        self.onToggle = onToggle

        // Pick a default only on first launch. A dragged position belongs to the user.
        if UserDefaults.standard.object(forKey: Self.togglePositionKey) == nil {
            UserDefaults.standard.set(Self.togglePosition, forKey: Self.togglePositionKey)
        }
        toggle = NSStatusBar.system.statusItem(withLength: StatusItemLayout.toggleLength)
        boundary = NSStatusBar.system.statusItem(withLength: Self.dividerWidth)
        super.init()
        lastWidthChange = Date()

        toggle.autosaveName = "CorniceToggle"
        let domain = Bundle.main.bundleIdentifier ?? "io.github.snowdrit.Cornice"
        boundary.autosaveName = Self.initialMainAutosaveName(
            alwaysHiddenEnabled: Preferences.shared.alwaysHiddenEnabled,
            persistentDomain: UserDefaults.standard.persistentDomain(forName: domain) ?? [:])
        ordered = [boundary]

        // Nothing to press: a divider is a landmark, not a control.
        boundary.button?.isEnabled = false

        // Restored, not forced. A launch puts the zone back the way it was left, which is
        // the opposite of switching the feature on, where the zone has to start open.
        isZoneOpen = Preferences.shared.zoneOpen
        if Preferences.shared.alwaysHiddenEnabled { addExtraDivider(openingZone: false) }
        drawDividers()

        guard let button = toggle.button else {
            log.error("status item has no button; menu bar may be full")
            return
        }
        button.target = self
        button.action = #selector(buttonClicked)
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])

        updateIcon()
        lastAppearancePreferences = AppearancePreferences()

        // Once the bar has laid out: learn where the dividers are and put the always
        // hidden zone back the way it was left. Both need real frames, and a frame read
        // too early is a number that looks fine and is wrong.
        Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) }
            catch { return }
            guard let self, !isShuttingDown, !isChangingDividers else { return }
            updateOrder()
            apply()
        }

        // Watch for the toggle being dragged, and put it back.
        //
        // Detection compares the item's *observed* position against where it was last
        // seen sitting correctly, not the value in defaults. macOS writes an item's
        // real position back to that key as it lays out, so comparing against the key
        // sees a difference immediately after writing one, rebuilds, and never stops.
        // That loop is how the chevron disappeared entirely, twice.
        Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .seconds(2)) }
            catch { return }
            guard let self, !isShuttingDown else { return }
            expectedToggleX = controlFrame?.minX
            pinTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.remeasure()
                    self?.pinToggle()
                }
            }
            pinTimer?.tolerance = 0.15
        }

        NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshAppearance()
                    self?.checkClockHover()
                }
            }

        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.screenConfigurationChanged()
                }
            }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.activeSpaceChanged() }
            }

        if #available(macOS 27, *) {
            // didActivate can run while menuBarOwningApplication still points
            // at the previous Space. Observe the actual owner so that a fast
            // return uses its measured menu on the first layout pass.
            menuOwnerObservation = NSWorkspace.shared.observe(\.menuBarOwningApplication, options: .new) {
                [weak self] _, change in
                guard let owner = change.newValue ?? nil else { return }
                Task { @MainActor [weak self] in
                    guard let self, !self.isShuttingDown,
                          NSWorkspace.shared.menuBarOwningApplication == owner else { return }
                    self.cancelOverflowWork()
                    if self.appliedOverflowPlan != nil { self.visibilityMode = "overflow-pending" }
                    self.commitNativeVisibility(activating: true)
                }
            }
        }

        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor [weak self] in
                        guard let self, #available(macOS 27, *) else { return }
                        // New or removed apps can change the revealed layout. Keep
                        // the current grouping until it is safe to measure again.
                        self.nativeLayoutNeedsRefresh = true
                        self.applyNativeVisibility()
                    }
                }
        }
        for name in [NSMenu.didBeginTrackingNotification, NSMenu.didEndTrackingNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, let menu = note.object as? NSMenu else { return }
                    if name == NSMenu.didBeginTrackingNotification {
                        self.ownTrackingMenus.insert(ObjectIdentifier(menu))
                    } else {
                        self.ownTrackingMenus.remove(ObjectIdentifier(menu))
                    }
                    self.lastMenuInteraction = .now
                    self.menuObservedAt = nil
                }
            }
        }
        if #available(macOS 27, *) {
            // The clock or a system control can change the row without an
            // app switch. Check the surviving anchor as soon as it moves.
            NotificationCenter.default.addObserver(
                forName: NSWindow.didMoveNotification, object: nil, queue: .main
            ) { [weak self] notification in
                MainActor.assumeIsolated {
                    guard let self, let window = notification.object as? NSWindow,
                          self.visibilityMode == "overflow",
                          window === self.toggle.button?.window || window === self.zoneDivider?.button?.window
                    else { return }
                    self.checkAnchorAfterMove()
                }
            }
            // Pointer hover is already sampled by AppDelegate. Avoid scheduling
            // a main-actor task for every high-frequency mouse-move event.
            let observe: (NSEvent) -> Void = { [weak self] event in
                // AppKit delivers event monitors on the main thread. Decide at
                // mouse-down so later pointer or visibility changes cannot retarget it.
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if (event.type == .leftMouseDown || event.type == .rightMouseDown),
                       let point = event.cgEvent?.location,
                       self.menuBarFrames.contains(where: { ScreenGeometry.toAX($0).contains(point) }) {
                        // Cover the interval before the native menu window appears.
                        self.lastMenuInteraction = .now
                        self.menuObservedAt = nil
                        if event.type == .leftMouseDown, event.modifierFlags.contains(.command) {
                            self.updateRearrangement(commandDown: true, mouseButtons: 1,
                                                     inMenuBar: true, leftMouseDownBegan: true)
                        }
                    }
                    self.checkClockHover()
                }
            }
            clockMouseMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp], handler: observe)
            localMouseMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp]) { event in
                observe(event)
                return event
            }
        }

        log.info("separator installed")
    }

    deinit {
        dividerLifecycleTask?.cancel()
        pinTimer?.invalidate()
        if let clockMouseMonitor { NSEvent.removeMonitor(clockMouseMonitor) }
        if let localMouseMonitor { NSEvent.removeMonitor(localMouseMonitor) }
    }

    private func checkAnchorAfterMove() {
        guard !isShuttingDown, !isRearranging, !isChangingDividers, nativeScanTask == nil,
              overflowTask == nil, overflowVerificationTask == nil, !nativeApplyDeferred,
              ownedPositionsChanged() else { return }
        commitNativeVisibility()
    }

    /// Catch missed host movement and permission changes. On macOS 26
    /// this timer also keeps divider order up to date during a drag.
    private func remeasure() {
        guard !isShuttingDown, !isChangingDividers else { return }
        if #available(macOS 27, *) {
            let granted = AccessibilityPermission.isGranted
            if granted != lastAccessibilityGranted {
                lastAccessibilityGranted = granted
                screenConfigurationChanged()
            } else if granted, nativeScanTask == nil, !nativeApplyDeferred, !isRearranging,
                      overflowTask == nil, overflowVerificationTask == nil {
                // Changes of app, Space, access or display have their own
                // notifications. On a settled bar the only recurring work
                // is checking our own windows. Fall back to a slow read for
                // same-application menu changes with no window movement.
                let moved = ownedPositionsChanged()
                if visibilityMode == "revealed", !nativeLayoutNeedsRefresh { return }
                if visibilityMode == "overflow" || visibilityMode == "overflow-marker",
                   !moved, leadingReadFailure == nil,
                   let lastMenuReading, .now - lastMenuReading < .seconds(12) { return }
                if nativeLayoutNeedsRefresh,
                   visibilityMode == "unavailable" || visibilityMode == "revealed" {
                    // A rejected geometry already restored the narrow bar. Refresh
                    // once there; never reveal a hidden group merely to poll it.
                    applyNativeVisibility(refreshLayout: true)
                } else {
                    commitNativeVisibility()
                }
            }
            return
        }
        guard settled else { return }

        let before = ordered
        updateOrder()
        applyLengths()

        guard !zip(ordered, before).allSatisfy({ $0 === $1 }) else { return }
        // They changed places, so the bars they draw have to change with them.
        drawDividers()
        log.info("dividers swapped places; the leftmost is now the always hidden one")
    }

    private func pinToggle() {
        guard !isShuttingDown, !isChangingDividers else { return }
        // On macOS 27 overflow changes the reported position without a user drag.
        // Recreating the control in response can put it inside the overflow menu.
        if #available(macOS 27, *) { return }
        guard !isHiding,
              let expected = expectedToggleX,
              let current = controlFrame?.minX
        else { return }

        guard abs(current - expected) > 10 else { return }
        guard Date().timeIntervalSince(lastPinnedAt) > 3 else { return }
        lastPinnedAt = Date()

        log.info("""
            toggle moved from \(Int(expected), privacy: .public) \
            to \(Int(current), privacy: .public); putting it back
            """)

        // Remove before creating: two items sharing an autosave name fight over one
        // stored position and the newcomer can end up with none at all.
        NSStatusBar.system.removeStatusItem(toggle)
        UserDefaults.standard.set(Self.togglePosition, forKey: Self.togglePositionKey)

        let replacement = NSStatusBar.system.statusItem(withLength: StatusItemLayout.toggleLength)
        replacement.autosaveName = "CorniceToggle"
        replacement.button?.target = self
        replacement.button?.action = #selector(buttonClicked)
        replacement.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        toggle = replacement
        updateIcon()

        // Learn where it actually landed, so the next comparison is against reality
        // rather than against the number that was asked for.
        Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(400)) }
            catch { return }
            guard let self, !isShuttingDown else { return }
            expectedToggleX = controlFrame?.minX
        }
    }

    // MARK: - Which divider is which

    /// The divider the toggle widens: the rightmost one.
    private var mainDivider: NSStatusItem { ordered.last ?? boundary }

    /// The divider that stays wide: the leftmost one, and only when there are two.
    private var zoneDivider: NSStatusItem? { ordered.count > 1 ? ordered.first : nil }

    /// Whether the bar can be believed about where things are.
    ///
    /// Two conditions, and the first one cost a run of the check to find. A wide divider
    /// pushes its neighbour past the left edge and the neighbour's frame goes with it, so
    /// nothing can be read while the main divider is wide. But the frames do not snap back
    /// the instant a width is set either: measured in the same tick as the narrowing, the
    /// always hidden divider still read `x=-309` from where it had just been shoved, and
    /// that number got remembered as its home. So: nothing wide, and nothing resized in
    /// the last half second.
    ///
    /// Note this asks what the bar looks like *now*, not what it is about to look like.
    /// Testing the state being moved to is what produced the wrong answer.
    private var settled: Bool {
        !collapsedDividers.isCollapsed(boundary)
            && !(extraDivider.map { collapsedDividers.isCollapsed($0) } ?? false)
            && mainDivider.length <= Self.dividerWidth
            && Date().timeIntervalSince(lastWidthChange) > Self.settleTime
    }

    /// Sorts the dividers by where they actually are, and remembers their anchors.
    ///
    /// Call only when `settled` says so.
    private func updateOrder() {
        // Collapsed slots and newly restored frames cannot establish physical order.
        guard settled else { return }
        // Overflowed items on macOS 27 retain visible-looking, overlapping frames.
        // Their coordinates cannot establish divider order until both are narrow.
        if #available(macOS 27, *),
           boundary.length > Self.dividerWidth
            || (extraDivider?.length ?? 0) > Self.dividerWidth {
            return
        }
        guard let extraDivider else {
            ordered = [boundary]
            if let anchor = anchor(reading: boundary) {
                anchors[ObjectIdentifier(boundary)] = anchor
            }
            return
        }

        let measured = [boundary, extraDivider].compactMap { item -> (NSStatusItem, CGFloat)? in
            guard let anchor = anchor(reading: item) else { return nil }
            return (item, anchor)
        }
        // Keep the last good order rather than guessing from half the picture.
        guard measured.count == 2 else { return }

        for (item, anchor) in measured { anchors[ObjectIdentifier(item)] = anchor }
        ordered = measured.sorted { $0.1 < $1.1 }.map(\.0)
    }

    private func anchor(reading item: NSStatusItem) -> CGFloat? {
        guard !collapsedDividers.isCollapsed(item),
              let frame = item.button?.window?.frame, frame.width > 0 else { return nil }
        if #available(macOS 27, *) { return frame.midX }
        return frame.maxX
    }

    private func anchor(of item: NSStatusItem) -> CGFloat? {
        anchors[ObjectIdentifier(item)]
    }

    /// Right edge of the divider the toggle widens, or `nil` before layout.
    ///
    /// Read from the items' own windows rather than through the accessibility API. Asking
    /// AX about an element in one's *own* process returns coordinates in a different
    /// space from the ones it reports for other applications, this item described
    /// itself as `x=7 y=888` while genuinely sitting near x=935.
    var mainDividerAnchor: CGFloat? { anchor(of: mainDivider) }

    /// Right edge of the always hidden divider, or `nil` when there is not one.
    var zoneDividerAnchor: CGFloat? { zoneDivider.flatMap { anchor(of: $0) } }

    var nativeArrangement: SettingsView.Arrangement? {
        guard #available(macOS 27, *), let records = nativeRecords,
              let main = mainDividerAnchor else { return nil }
        return NativeMenuBarArrangement.make(
            records: records, mainAnchor: main, zoneAnchor: zoneDividerAnchor,
            classificationScope: nativeClassificationScope)
    }

    var controlFrame: CGRect? {
        toggle.button?.window?.frame
    }

    // MARK: - State

    func toggleHiding(fromButton: Bool = false) {
        guard !isShuttingDown else { return }
        if let issue = accessIssue {
            // Revealing must stay possible if permission is revoked. A blocked
            // hide never claims success or rewrites the saved intent.
            if isHiding { setHiding(false, fromButton: fromButton) }
            onAccessIssue?(issue)
            return
        }
        setHiding(!isHiding, fromButton: fromButton)
    }

    func setHiding(_ hiding: Bool, fromButton: Bool = false) {
        guard hiding != isHiding else { return }
        visibilityRequestedAt = .now
        transientReadRetries = 0
        cancelOverflowWork()
        rejectedOverflowPlan = nil
        isHiding = hiding

        // Putting the icons away puts the always hidden zone away too. Leaving it open
        // behind a wide divider means the next reveal shows more than the user put there,
        // and they would not have asked for a zone if they wanted to see into it.
        if hiding, isZoneOpen {
            isZoneOpen = false
            Preferences.shared.zoneOpen = false
        }

        apply()
        log.info("separator now \(hiding ? "hiding" : "revealing", privacy: .public)")
        onToggle(hiding, fromButton)
    }

    func toggleZone(fromButton: Bool = false) {
        guard !isShuttingDown, extraDivider != nil else { return }
        if let issue = accessIssue {
            if !isZoneOpen { setZoneOpen(true, fromButton: fromButton) }
            onAccessIssue?(issue)
            return
        }
        setZoneOpen(!isZoneOpen, fromButton: fromButton)
    }

    /// Opens or closes the always hidden zone, which is the second divider narrowing.
    ///
    /// Opening reveals first. Narrowing the second divider while the main one is wide
    /// would change nothing anyone can see: everything to the left of the main divider is
    /// off the screen either way, so the zone would appear to open and do nothing.
    private func setZoneOpen(_ open: Bool, fromButton: Bool = false) {
        guard !isShuttingDown, extraDivider != nil, open != isZoneOpen else { return }
        visibilityRequestedAt = .now
        transientReadRetries = 0
        cancelOverflowWork()
        rejectedOverflowPlan = nil
        if open { isHiding = false }
        isZoneOpen = open
        Preferences.shared.zoneOpen = open
        apply()
        // A newly opened zone is a new reveal interaction even when the ordinary
        // group was already open. Reset its previous auto-collapse countdown.
        if open { onToggle(false, fromButton) }
        log.info("always hidden zone \(open ? "open" : "closed", privacy: .public)")
    }

    func revealAll() {
        if extraDivider != nil { setZoneOpen(true) }
        else { setHiding(false) }
    }

    private func apply() {
        guard !isShuttingDown else { return }
        guard !isChangingDividers else {
            updateIcon()
            drawDividers()
            return
        }
        if #available(macOS 27, *) {
            // A visibility action changes widths, not group membership. Refreshing
            // here would open the closed zone just to measure it. A fully revealed
            // bar and explicit layout recovery still refresh in their own paths.
            applyNativeVisibility()
            updateIcon()
            drawDividers()
            return
        }
        if settled { updateOrder() }
        applyLengths()
        updateIcon()
        drawDividers()
    }

    // MARK: - macOS 27 visibility

    private func cancelOverflowWork() {
        overflowGeneration += 1
        overflowTask?.cancel()
        overflowTask = nil
        overflowVerificationTask?.cancel()
        overflowVerificationTask = nil
        verificationOwner = nil
    }

    private func releaseNativeVisibility() {
        cancelOverflowWork()
        appliedOverflowPlan = nil
        retainedOverflowHelperWidth = nil
        helperFrameBeforeResize = nil
        for item in [boundary, extraDivider, retiringDivider, dormantDivider].compactMap({ $0 }) {
            if let behavior = originalBehaviors.removeValue(forKey: ObjectIdentifier(item)) {
                item.behavior = behavior
            }
        }
    }

    private func restoreDivider(_ item: NSStatusItem) {
        setDividerPassive(item, false)
        let wasCollapsed = collapsedDividers.isCollapsed(item)
        collapsedDividers.restore(item)
        if wasCollapsed { lastWidthChange = Date() }
        setLength(item, Self.dividerWidth)
    }

    private func narrowDividers() {
        restoreDivider(boundary)
        if let extraDivider { restoreDivider(extraDivider) }
        if let retiringDivider { restoreDivider(retiringDivider) }
    }

    private func applyNativeVisibility(refreshLayout: Bool = false) {
        guard !isShuttingDown, !isRearranging, !isChangingDividers else { return }
        guard !deferForInteraction(refreshLayout: refreshLayout) else { return }
        // A pending refresh from an earlier reveal must never open both
        // groups after the user has already requested a partial reveal.
        let recover = (refreshLayout || refreshDeferred) && visibilityMode == "unavailable"
        nativeApplyDeferred = false
        refreshDeferred = false
        let fullyRevealed = !isHiding && (isZoneOpen || extraDivider == nil)
        if fullyRevealed {
            releaseNativeVisibility()
            narrowDividers()
            visibilityMode = "revealed"
            toggle.button?.toolTip = "Cornice"
            finishVisibilityRequest("reveal")
        }

        if let issue = accessIssue {
            nativeScanTask?.cancel()
            nativeScanTask = nil
            releaseNativeVisibility()
            narrowDividers()
            visibilityMode = "unavailable"
            toggle.button?.toolTip = L.t(issue.title)
            finishVisibilityRequest("missing access")
            return
        }
        // Ordinary toggles do not change group membership. Reuse the snapshot so
        // a reveal followed by a hide never waits for another AX scan.
        if (fullyRevealed || recover) && nativeLayoutNeedsRefresh {
            nativeRecords = nil
            nativeClassificationScope = nil
        }
        if nativeRecords == nil || nativeClassificationScope == nil {
            guard nativeScanTask == nil else { return }
            releaseNativeVisibility()
            narrowDividers()
            // Creation and divider lifecycle changes have their own settling
            // delay. Only a just-restored width needs another layout pass.
            scanNativeLayout(after: settled ? .zero : .milliseconds(600))
            return
        }
        commitNativeVisibility()
    }

    private func measureDivider(_ item: NSStatusItem) -> OverflowBaseline? {
        guard let window = item.button?.window, let content = window.contentView else { return nil }
        return OverflowBaseline(requestedLength: item.length, windowFrame: ScreenGeometry.toAX(window.frame),
                                fittingWidth: content.fittingSize.width)
    }

    private func captureOverflowBaselines() -> Bool {
        var baselines: [ObjectIdentifier: OverflowBaseline] = [:]
        for item in [mainDivider, zoneDivider].compactMap({ $0 }) {
            guard let baseline = measureDivider(item), baseline.requestedLength == Self.dividerWidth,
                  baseline.windowFrame.width > 0, baseline.fittingWidth > 0 else { return false }
            baselines[ObjectIdentifier(item)] = baseline
        }
        guard let toggleFrame = toggle.button?.window?.frame else { return false }
        overflowToggleBaseline = ScreenGeometry.toAX(toggleFrame)
        settledRow = nil
        recentMenus.removeAll(keepingCapacity: true)
        rowOffset = 0
        overflowBaselines = baselines
        retainedOverflowHelperWidth = nil
        // An automatic recovery scan must not retry the same rejected geometry.
        // Explicit visibility actions clear the latch before requesting a scan.
        return true
    }

    private func overflowFootprint(for menu: LeadingMenuGeometry.Measurement, layout: NativeOverflowLayout,
                                   screen: CGRect, scale: CGFloat, marker: CGRect? = nil) throws
        -> NativeOverflowPlan.Footprint {
        let pair = isHiding && zoneDivider != nil
        guard let baseline = isHiding ? layout.main : layout.zone else {
            throw NativeOverflowPlan.Failure.invalidDividerOrder
        }
        return try NativeOverflowPlan.maximal(
            screenFrame: screen, leadingMenuMaxX: menu.maxX,
            mainBaseline: baseline, zoneBaseline: pair ? layout.zone : nil,
            retainedZoneWidth: pair ? retainedOverflowHelperWidth : nil,
            scale: scale, isLeftToRight: true, hasDisplayExclusion: false,
            retainedLeadingSpan: layout.leadingSpan, retainedMiddleSpan: pair ? layout.middleSpan : 0,
            applicationMenuMaxX: menu.applicationMenuMaxX, middleIcons: layout.middleIcons,
            rendererOnly: rendererOnlySnapshot,
            observedOverflowButton: marker)
    }

    /// A direct toggle can reuse the same owner's measured menu. During
    /// activation only the invisible helper may change. In both paths the
    /// surviving anchors must agree and a fresh AX check always follows.
    private func reuseSettledRow(_ application: NSRunningApplication, activating: Bool,
                                 screen: CGRect, scale: CGFloat) -> Bool {
        guard let zone = zoneDivider, rejectedOverflowPlan == nil, let appliedOverflowPlan,
              let layout = settledRow, let last = recentMenus.first, let controlFrame,
              NativeOverflowLayout.matches(ScreenGeometry.toAX(controlFrame), layout.toggle) else { return false }
        guard let helper = appliedOverflowPlan.last, helper.item == ObjectIdentifier(zone),
              let current = zone.button?.window?.frame,
              abs(current.width - helper.plan.predictedWindowFrame.width) <= 1 else { return false }
        if appliedOverflowPlan.count == 2 {
            guard abs(current.maxX - (layout.main.windowFrame.maxX - layout.middleSpan)) <= 1 else { return false }
        } else {
            guard let narrow = mainDivider.button?.window?.frame,
                  NativeOverflowLayout.matches(ScreenGeometry.toAX(narrow), layout.main.windowFrame) else { return false }
        }
        if activating {
            guard isHiding, appliedOverflowPlan.count == 2 else { return false }
        } else {
            // A second click can arrive before the first one's delayed check.
            // Reuse only the last confirmed menu and the matching live anchors.
            // The new proposal schedules its own independent confirmation.
            guard visibilityRequestedAt != nil, visibilityMode == "overflow" || visibilityMode == "overflow-pending",
                  last.owner == application, isHiding == (appliedOverflowPlan.count == 1) else { return false }
        }
        let cached = recentMenus.first { $0.owner == application }?.menu
        guard let menu = cached ?? last.menu.preview(replacing: last.owner.localizedName,
                                                     with: application.localizedName),
              let footprint = try? overflowFootprint(for: menu, layout: layout, screen: screen, scale: scale) else { return false }
        if activating, appliedOverflowPlan.first?.plan != footprint.main { return false }
        if cached == nil {
            // No reason to delay a real read when the estimate changes nothing.
            guard let helper = footprint.zone, abs(helper.requestedLength - zone.length) > 1,
                  abs(helper.requestedLength - zone.length) <= 24 else { return false }
        }
        var plans = [(isHiding ? mainDivider : zone, footprint.main)]
        if let helper = footprint.zone { plans.append((zone, helper)) }
        applyOverflow(plans, screen: screen, leadingMaxX: menu.maxX,
                      processID: application.processIdentifier, footprint: footprint, layout: layout,
                      cachedActivation: activating && cached != nil)
        return true
    }

    /// Read the current menu geometry asynchronously; never intercept a click
    /// or change another application's status items.
    private func commitNativeVisibility(verifyRenderedPlan: Bool = false, activating: Bool = false) {
        guard #available(macOS 27, *), !isShuttingDown, !isRearranging,
              !isChangingDividers, nativeScanTask == nil else { return }
        if nativeApplyDeferred {
            applyNativeVisibility(refreshLayout: refreshDeferred)
            return
        }
        guard !deferForInteraction() else { return }
        let hoverRevealed = Preferences.shared.revealOnClockHover
            && clockLastVisited.map { Date().timeIntervalSince($0) < 0.6 } == true
        guard !hoverRevealed, isHiding || (!isZoneOpen && zoneDivider != nil) else {
            let mode = hoverRevealed ? "clock" : "revealed"
            if visibilityMode != mode || appliedOverflowPlan != nil {
                releaseNativeVisibility()
                narrowDividers()
                visibilityMode = mode
                drawDividers()
            }
            if !hoverRevealed { finishVisibilityRequest("reveal") }
            return
        }
        guard overflowTask == nil, overflowVerificationTask == nil, let scope = nativeClassificationScope,
              let screen = mainDivider.button?.window?.screen,
              let item = isHiding ? mainDivider : zoneDivider,
              overflowBaselines[ObjectIdentifier(item)] != nil,
              let application = NSWorkspace.shared.menuBarOwningApplication else { return }
        guard scope.screenID == CGMainDisplayID(), NSScreen.screens.count == 1,
              scope.screenFrame == ScreenGeometry.toAX(screen.frame),
              screen.safeAreaInsets.top == 0,
              NSApp.userInterfaceLayoutDirection == .leftToRight else {
            overflowUnavailable("Native overflow requires the measured primary display layout.")
            return
        }
        let pid = application.processIdentifier
        if !verifyRenderedPlan, activating || visibilityRequestedAt != nil,
           reuseSettledRow(application, activating: activating,
                           screen: scope.screenFrame, scale: screen.backingScaleFactor) { return }
        let generation = overflowGeneration
        overflowTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let observationStarted = ContinuousClock.now
            do {
                async let menuRead = LeadingMenuGeometry.capture(processID: pid, screenFrame: scope.screenFrame)
                async let rendererRead = MacOS27MenuBarSnapshot.captureRendererLayout(in: scope)
                let (menu, renderer) = try await (menuRead, rendererRead)
                if observationStarted.duration(to: .now) > .milliseconds(200) {
                    self.logVisibility("slow menu observation: \(observationStarted.duration(to: .now))")
                }
                try Task.checkCancellation()
                guard generation == self.overflowGeneration else { return }
                guard NSWorkspace.shared.menuBarOwningApplication?.processIdentifier == pid else {
                    self.overflowTask = nil
                    self.nativeApplyDeferred = true
                    return
                }
                self.nativeClockFrames = [renderer.clock]
                self.lastMenuReading = .now
                let layout = try self.currentOverflowLayout(privacy: renderer.privacy, scope: scope)
                let footprint = try self.overflowFootprint(for: menu, layout: layout, screen: scope.screenFrame,
                    scale: screen.backingScaleFactor, marker: verifyRenderedPlan ? renderer.overflowButton : nil)
                var plans = [(item: item, plan: footprint.main)]
                if let zone = self.zoneDivider, let helper = footprint.zone {
                    plans.append((zone, helper))
                }
                self.overflowTask = nil
                guard !self.deferForInteraction() else { return }
                self.leadingReadFailure = nil
                self.transientReadRetries = 0
                if verifyRenderedPlan {
                    self.logVisibility("verification: menuPID=\(pid), leading=\(menu.maxX), appEdge=\(menu.applicationMenuMaxX ?? -1), privacy=\(renderer.privacy?.minX ?? -1), middle=\(layout.middleSpan), marker=\(renderer.overflowButton?.minX ?? -1), rowOffset=\(self.rowOffset)")
                }
                self.applyOverflow(plans, screen: scope.screenFrame, leadingMaxX: menu.maxX,
                    processID: pid, verifyRenderedPlan: verifyRenderedPlan, footprint: footprint, layout: layout,
                    overflowButton: renderer.overflowButton)
                if self.visibilityMode == "overflow", layout.zone != nil {
                    self.settledRow = layout
                    self.recentMenus.removeAll { $0.owner == application || $0.owner.isTerminated }
                    if self.recentMenus.count >= 8 { self.recentMenus.removeLast() }
                    self.recentMenus.insert((application, menu), at: 0)
                }
            } catch is CancellationError {
                // The invalidating transition owns cleanup and any newer task.
            } catch {
                guard generation == self.overflowGeneration else { return }
                self.overflowTask = nil
                guard !self.deferForInteraction() else { return }
                if self.deferOverflowObservation(error) { return }
                // A Space can expose a partial menu before the destination
                // app finishes laying out its titles. Give that menu the
                // same single settling pass as a displaced divider. A new
                // request, missing permission or unsupported screen must
                // never inherit an unrelated set of closed groups.
                if !verifyRenderedPlan, let failure = error as? NativeOverflowPlan.Failure,
                   failure.dependsOnMenuWidth,
                   self.appliedOverflowPlan?.first?.item == ObjectIdentifier(item) {
                    self.visibilityMode = "overflow-pending"
                    self.logVisibility("rechecking menu width after layout: \(failure)")
                    self.scheduleOverflowVerification()
                    return
                }
                self.overflowUnavailable(String(describing: error))
            }
        }
    }

    private func currentOverflowLayout(privacy: CGRect?, scope: MenuBarClassificationScope) throws -> NativeOverflowLayout {
        guard let main = overflowBaselines[ObjectIdentifier(mainDivider)],
              let savedToggle = overflowToggleBaseline,
              let toggleWindow = toggle.button?.window else {
            throw NativeOverflowPlan.Failure.invalidBaselineWindow
        }
        let zone = zoneDivider.flatMap { overflowBaselines[ObjectIdentifier($0)] }
        guard zoneDivider == nil || zone != nil else { throw NativeOverflowPlan.Failure.invalidDividerOrder }
        let original = nativeRecords?.first {
            $0.identifier == "com.apple.menuextra.audiovideo" && scope.contains($0.frame)
        }?.frame
        // Opening an unrelated application does not invalidate the measured
        // slot between the dividers. Retain the sizing hint until the next
        // revealed scan, just as we retain the narrow window baselines.
        let icons = (nativeRecords ?? []).compactMap { record -> CGRect? in
            guard scope.contains(record.frame), record.ownerBundleID != Bundle.main.bundleIdentifier,
                  record.identifier != "menu-bar-overflow-indicator" else { return nil }
            return record.frame
        }
        func layout(offset: CGFloat) -> NativeOverflowLayout {
            NativeOverflowLayout(main: main, zone: zone, toggle: savedToggle,
                                 originalPrivacy: original, currentPrivacy: privacy, rowOffset: offset,
                                 revealedIcons: icons)
        }
        let actualToggle = ScreenGeometry.toAX(toggleWindow.frame)
        let dx = actualToggle.minX - savedToggle.minX
        if abs(dx - rowOffset) > 1 {
            let shifted = layout(offset: dx)
            let narrow = mainDivider.length == Self.dividerWidth
            let mainWindow = mainDivider.button?.window.map { ScreenGeometry.toAX($0.frame) }
            let helper = zoneDivider?.button?.window.map { ScreenGeometry.toAX($0.frame) }
            if shifted.confirmsTranslation(actualToggle: actualToggle, narrowMain: narrow ? mainWindow : nil,
                                           retainedHelper: helper, mainWidth: mainWindow?.width) {
                rowOffset = dx
                logVisibility("confirmed common row translation: dx=\(dx)")
            }
        }
        return layout(offset: rowOffset)
    }

    private func deferOverflowObservation(_ error: Error) -> Bool {
        let transient: Bool
        switch error {
        case LeadingMenuGeometry.Failure.permissionMissing,
             MacOS27MenuBarSnapshot.PrivacyReadFailure.permissionMissing:
            return false
        case let failure as LeadingMenuGeometry.Failure:
            transient = failure.isTransient
        case let failure as MacOS27MenuBarSnapshot.PrivacyReadFailure:
            transient = failure.isTransient
        default:
            return false
        }
        // The destination may be unresponsive for the first few frames.
        // Retry twice without making a click wait for a pointer timer.
        // A new activation or visibility request cancels this delay too.
        if transient, transientReadRetries < 2 {
            transientReadRetries += 1
            let delay: Duration = transientReadRetries == 1 ? .milliseconds(32) : .milliseconds(96)
            let generation = overflowGeneration
            overflowTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(for: delay) }
                catch { return }
                guard let self, generation == self.overflowGeneration else { return }
                self.overflowTask = nil
                self.commitNativeVisibility()
            }
        } else if appliedOverflowPlan == nil {
            return false
        }
        let reason = String(describing: error)
        if leadingReadFailure != reason {
            leadingReadFailure = reason
            logVisibility("menu observation deferred; keeping divider widths: \(reason)")
        }
        return true
    }

    private func overflowUnavailable(_ reason: String) {
        let changed = visibilityMode != "unavailable"
        releaseNativeVisibility()
        narrowDividers()
        visibilityMode = "unavailable"
        toggle.button?.toolTip = L.t("Icons could not be hidden in the current menu bar layout.")
        drawDividers()
        updateIcon()
        finishVisibilityRequest("unavailable")
        if changed { logVisibility(reason) }
    }

    private func applyOverflow(_ applications: [(item: NSStatusItem, plan: NativeOverflowPlan)],
                               screen: CGRect, leadingMaxX: CGFloat, processID: pid_t,
                               verifyRenderedPlan: Bool = false,
                               footprint: NativeOverflowPlan.Footprint, layout: NativeOverflowLayout,
                               overflowButton: CGRect? = nil, cachedActivation: Bool = false) {
        guard !isShuttingDown else { return }
        let identity = applications.map { OverflowIdentity(item: ObjectIdentifier($0.item), plan: $0.plan) }
        if let rejected = rejectedOverflowPlan, rejected.items == identity, rejected.leadingMaxX == leadingMaxX {
            overflowUnavailable("This divider geometry was already rejected.")
            return
        }
        if appliedOverflowPlan == identity {
            verificationOwner = processID
            if !verifyRenderedPlan, visibilityMode == "overflow-pending"
                || (overflowButton != nil && visibilityMode == "overflow") {
                // Changing the active app cancels old work, not the widths.
                // Confirm a newly visible system button after animation too.
                visibilityMode = "overflow-pending"
                scheduleOverflowVerification(cachedActivation: cachedActivation)
                finishVisibilityRequest("unchanged widths")
                return
            }
            // This plan was just reconstructed from the current menu and privacy
            // control. Only that fresh identity can validate or reject the frame;
            // the application menu can change even while its PID stays the same.
            // A pending plan still needs its render delay if a Space change
            // cancelled verification before the frame was ready.
            guard maximalOverflowGeometryMatches(footprint, applications: applications, screen: screen, layout: layout) else {
                if !verifyRenderedPlan || NativeOverflowLayout.isResizingHelper(
                    from: helperFrameBeforeResize, through: zoneDivider?.button?.window.map { ScreenGeometry.toAX($0.frame) },
                    to: footprint.helperWhenMainOverflows) {
                    // The renderer and our NSWindows can observe a new row
                    // in different ticks. Confirm once after the render delay.
                    if verifyRenderedPlan { helperFrameBeforeResize = nil }
                    visibilityMode = "overflow-pending"
                    scheduleOverflowVerification()
                    return
                }
                for (item, plan) in applications {
                    let actual = item.button?.window.map { ScreenGeometry.toAX($0.frame) }
                    logVisibility("maximum footprint mismatch: item=\(item.autosaveName ?? "unknown"), actual=\(String(describing: actual)), expected=\(plan.predictedWindowFrame), helperAtRight=\(String(describing: footprint.helperWhenMainOverflows))")
                }
                rejectedOverflowPlan = (identity, leadingMaxX)
                nativeLayoutNeedsRefresh = true
                overflowUnavailable("Maximum divider footprint did not preserve the visible group.")
                return
            }
            helperFrameBeforeResize = nil
            if let overflowButton {
                // Matching window frames do not certify a clean rendered row.
                // Keep the intended groups hidden if no safe adjustment fits.
                if visibilityMode != "overflow-marker" {
                    visibilityMode = "overflow-marker"
                    logVisibility("system overflow button still present at x=\(overflowButton.minX)")
                }
            } else if visibilityMode != "overflow" {
                visibilityMode = "overflow"
                let passive = applications.allSatisfy {
                    $0.item.button?.isEnabled == false && $0.item.button?.window?.ignoresMouseEvents == true
                }
                logVisibility("own geometry accepted: dividers=\(applications.count), passiveWindows=\(passive)")
            }
            finishVisibilityRequest("unchanged widths")
            return
        }
        let sameGroup = appliedOverflowPlan?.map(\.item) == identity.map(\.item)
        helperFrameBeforeResize = sameGroup && footprint.zone != nil
            ? zoneDivider?.button?.window.map { ScreenGeometry.toAX($0.frame) } : nil
        cancelOverflowWork()
        verificationOwner = processID
        // The main boundary must yield before visible items. A formerly wide
        // ordinary zone must shrink BEFORE gaining protection, otherwise its old
        // width can temporarily evict visible icons during a partial-to-full hide.
        for (item, _) in applications {
            if originalBehaviors[ObjectIdentifier(item)] == nil {
                originalBehaviors[ObjectIdentifier(item)] = item.behavior
            }
        }
        if let first = applications.first, let original = originalBehaviors[ObjectIdentifier(first.item)],
           first.item.behavior != original {
            first.item.behavior = original
        }
        for (item, plan) in applications where plan.requestedLength >= item.length {
            setLength(item, plan.requestedLength)
        }
        for (item, plan) in applications where plan.requestedLength < item.length {
            setLength(item, plan.requestedLength)
        }
        if appliedOverflowPlan?.count == 1 && applications.count == 2 {
            // AppKit sends item geometry and behavior separately. Submit the
            // narrower window before protecting it or the old full-width
            // helper can briefly push the visible controls across the bar.
            CATransaction.flush()
        }
        for (item, _) in applications.dropFirst() {
            let retained = NSStatusItem.Behavior(rawValue: 0x40)
            if !item.behavior.contains(retained) { item.behavior.insert(retained) }
        }
        for other in [mainDivider, zoneDivider].compactMap({ $0 })
            where !applications.contains(where: { $0.item === other }) {
            restoreDivider(other)
            if let behavior = originalBehaviors.removeValue(forKey: ObjectIdentifier(other)) {
                other.behavior = behavior
            }
        }
        appliedOverflowPlan = identity
        if let helper = footprint.zone { retainedOverflowHelperWidth = helper.predictedWindowFrame.width }
        visibilityMode = "overflow-pending"
        if !sameGroup {
            updateIcon()
            toggle.button?.toolTip = "Cornice"
            drawDividers()
        }
        finishVisibilityRequest("proposal")
        for (item, plan) in applications {
            logVisibility("proposal item=\(item.autosaveName ?? "unknown"), menuPID=\(processID), leading=\(leadingMaxX), requested=\(plan.requestedLength), window=\(plan.predictedWindowFrame), fitting=\(plan.predictedFittingWidth)")
        }
        scheduleOverflowVerification(cachedActivation: cachedActivation)
    }

    private func scheduleOverflowVerification(cachedActivation: Bool = false) {
        guard overflowVerificationTask == nil else { return }
        let generation = overflowGeneration
        // The width is already applied. Coalesce only the AX confirmation
        // for known owners during quick switches. A first visit, explicit
        // click or correction still gets the shorter render delay.
        let delay: Duration = cachedActivation ? .seconds(1) : .milliseconds(600)
        overflowVerificationTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: delay) }
            catch { return }
            guard let self, !self.isShuttingDown, generation == self.overflowGeneration else { return }
            while self.isMenuBarInteractionActive {
                do { try await Task.sleep(for: .milliseconds(200)) }
                catch { return }
                guard !self.isShuttingDown, generation == self.overflowGeneration else { return }
            }
            self.overflowVerificationTask = nil
            // Reconstruct the plan after the render delay. Comparing against the
            // old observation here turned menu changes during Space animations
            // into false geometry failures and unnecessarily revealed the icons.
            self.commitNativeVisibility(verifyRenderedPlan: true)
        }
    }

    private func maximalOverflowGeometryMatches(_ footprint: NativeOverflowPlan.Footprint,
        applications: [(item: NSStatusItem, plan: NativeOverflowPlan)], screen: CGRect,
        layout: NativeOverflowLayout) -> Bool {
        guard let toggleWindow = toggle.button?.window else { return false }
        let partial = applications.first?.item === zoneDivider
        let actual = applications.compactMap { measureDivider($0.item) }
        guard actual.count == applications.count else { return false }
        return layout.accepts(footprint, screenWidth: screen.width,
                              actualToggle: ScreenGeometry.toAX(toggleWindow.frame), expanded: actual,
                              narrowMain: partial ? measureDivider(mainDivider) : nil)
    }

    private struct DividerPosition: Equatable {
        let name: String
        let length: CGFloat
        let frame: CGRect?
    }

    private func ownedPositionsChanged() -> Bool {
        guard appliedOverflowPlan != nil else {
            lastLoggedOverflowPosition = []
            return false
        }
        let position = [mainDivider, zoneDivider, toggle].compactMap { $0 }.map { item in
            DividerPosition(name: item.autosaveName ?? "unnamed", length: item.length,
                            frame: item.button?.window.map { ScreenGeometry.toAX($0.frame) })
        }
        guard position != lastLoggedOverflowPosition else { return false }
        lastLoggedOverflowPosition = position
        let summary = position.map { point in
            let frame = point.frame.map { String(describing: $0) } ?? "no-window"
            return "\(point.name) length=\(point.length) frame=\(frame)"
        }.joined(separator: "; ")
        logVisibility("owned positions: \(summary)")
        return true
    }

    /// Use the full status window and visible work-area inset, not button thickness.
    private func clockMenuBarHeight(on screen: NSScreen) -> CGFloat {
        MenuBarPointerRegion.frame(screenFrame: screen.frame, visibleFrame: screen.visibleFrame,
            nominalHeight: max(NSStatusBar.system.thickness, screen.safeAreaInsets.top),
            statusWindowFrames: [controlFrame].compactMap { $0 }).height
    }

    /// Hover changes only divider widths. With the option off the clock is
    /// untouched: no mask, capture, AXPress, event tap or visibility assessment.
    func checkClockHover() {
        guard #available(macOS 27, *), !isShuttingDown else { return }
        if isRearranging {
            updateRearrangement(commandDown: false, mouseButtons: NSEvent.pressedMouseButtons, inMenuBar: false)
            return
        }
        if nativeApplyDeferred {
            guard !isMenuBarInteractionActive else { return }
            applyNativeVisibility(refreshLayout: refreshDeferred)
        }
        guard Preferences.shared.revealOnClockHover else {
            if clockLastVisited != nil {
                clockLastVisited = nil
                commitNativeVisibility()
            }
            return
        }
        let pointer = NSEvent.mouseLocation
        let overClock = MenuBarHitTest.containsClock(point: ScreenGeometry.toAX(pointer),
            frames: nativeClockFrames, inMenuBar: isInMenuBar(pointer))
        guard overClock || clockLastVisited != nil, !isMenuBarInteractionActive else { return }
        if overClock {
            clockLastVisited = Date()
            if visibilityMode != "clock" { commitNativeVisibility() }
        } else if let visited = clockLastVisited, Date().timeIntervalSince(visited) >= 0.6 {
            clockLastVisited = nil
            commitNativeVisibility()
        }
    }

    private func activeSpaceChanged() {
        if #available(macOS 27, *) {
            // Spaces share status-item positions. Keep the measured groups and
            // divider widths; only the new application's leading menu changes.
            logVisibility("active Space changed; retaining menu-bar layout")
            // Activation and the following Space notification usually
            // describe the same transition. The pending read already checks
            // the owner and both anchors after the animation.
            if overflowVerificationTask != nil, let verificationOwner,
               verificationOwner == NSWorkspace.shared.menuBarOwningApplication?.processIdentifier {
                return
            }
            cancelOverflowWork()
            if appliedOverflowPlan != nil { visibilityMode = "overflow-pending" }
            applyNativeVisibility()
        } else {
            screenConfigurationChanged()
        }
    }

    private func screenConfigurationChanged() {
        logVisibility("display or permission configuration changed; resetting measured layout")
        nativeScanGeneration += 1
        nativeScanTask?.cancel()
        nativeScanTask = nil
        isFinishingRearrangement = false
        isRearranging = false
        nativeRecords = nil
        nativeClassificationScope = nil
        nativeClockFrames = []
        overflowBaselines = [:]
        releaseNativeVisibility()
        narrowDividers()
        apply()
    }

    /// Only a new Command mouse-down inside the bar starts editing. Polling and
    /// mouse-up can finish an edit, but never reveal a group themselves.
    func updateRearrangement(commandDown: Bool, mouseButtons: Int, inMenuBar: Bool,
                             leftMouseDownBegan: Bool = false) {
        guard #available(macOS 27, *), !isShuttingDown, !isChangingDividers else { return }
        let leftMouseDown = mouseButtons & 1 != 0
        if leftMouseDownBegan && commandDown && leftMouseDown && inMenuBar
            && (!isRearranging || isFinishingRearrangement) {
            nativeScanGeneration += 1
            nativeScanTask?.cancel()
            nativeScanTask = nil
            nativeRecords = nil
            nativeClassificationScope = nil
            overflowBaselines = [:]
            isRearranging = true
            isFinishingRearrangement = false
            clockLastVisited = nil
            releaseNativeVisibility()
            narrowDividers()
            visibilityMode = "arranging"
            drawDividers()
        } else if isRearranging && !isFinishingRearrangement && !leftMouseDown {
            isFinishingRearrangement = true
            scanNativeLayout(after: .milliseconds(600))
        }
    }

    /// Capture only while the owned dividers are restored for measurement.
    /// Collapsed windows deliberately have zero width; ordinary toggles reuse
    /// this scope together with their saved anchors and snapshot.
    private func captureClassificationScope() -> MenuBarClassificationScope? {
        guard let mainWindow = mainDivider.button?.window, let screen = mainWindow.screen,
              let screenNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        var zoneFrame: CGRect?
        if let zoneDivider {
            guard let zoneWindow = zoneDivider.button?.window,
                  let zoneScreen = zoneWindow.screen,
                  let zoneNumber = zoneScreen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  zoneNumber == screenNumber else { return nil }
            zoneFrame = ScreenGeometry.toAX(zoneWindow.frame)
        }
        return MenuBarClassificationScope(
            screenID: screenNumber.uint32Value, screenFrame: ScreenGeometry.toAX(screen.frame),
            menuBarHeight: clockMenuBarHeight(on: screen),
            mainWindowFrame: ScreenGeometry.toAX(mainWindow.frame), zoneWindowFrame: zoneFrame)
    }

    private func scanNativeLayout(after delay: Duration, attempt: Int = 0) {
        guard !isShuttingDown, !isChangingDividers else { return }
        nativeScanTask?.cancel()
        nativeScanGeneration += 1
        let generation = nativeScanGeneration
        nativeScanTask = Task { @MainActor [weak self] in
            do {
                try Task.checkCancellation()
                guard let self, !self.isShuttingDown,
                      !self.isChangingDividers, generation == self.nativeScanGeneration else { return }
                while self.isMenuBarInteractionActive {
                    try await Task.sleep(for: .milliseconds(200))
                    guard !self.isShuttingDown, !self.isChangingDividers,
                          generation == self.nativeScanGeneration else { return }
                }
                self.narrowDividers()
                try await Task.sleep(for: delay)
            }
            catch { return }
            guard let self, !self.isShuttingDown, !self.isChangingDividers,
                  generation == self.nativeScanGeneration else { return }
            if self.isMenuBarInteractionActive {
                self.scanNativeLayout(after: .milliseconds(600), attempt: attempt)
                return
            }
            self.updateOrder()
            let main = self.mainDividerAnchor
            let zone = self.zoneDividerAnchor
            let scope = self.captureClassificationScope()
            self.nativeLayoutNeedsRefresh = false
            let records = await MacOS27MenuBarSnapshot.capture()
            guard !Task.isCancelled, !self.isShuttingDown,
                  !self.isChangingDividers, generation == self.nativeScanGeneration else { return }
            if self.isMenuBarInteractionActive {
                // The menu may have opened during the AX read. Wait for it to
                // close and measure again instead of accepting that snapshot.
                self.scanNativeLayout(after: .milliseconds(600), attempt: attempt)
                return
            }
            self.updateOrder()
            let hasClock = records.contains {
                $0.identifier == "com.apple.menuextra.clock" && scope?.contains($0.frame) == true
            }
            // At launch the renderer can respond before any app, even
            // Cornice itself. Do not cache that partial row for the whole
            // session. Retry once while the dividers are still narrow.
            let rendererOnly = records.allSatisfy { $0.ownerBundleID == "com.apple.MenuBarAgent" }
            if attempt == 0, hasClock, zone != nil, rendererOnly {
                self.logVisibility("renderer-only snapshot, retrying revealed row")
                self.scanNativeLayout(after: .milliseconds(200), attempt: attempt + 1)
                return
            }
            if self.nativeLayoutNeedsRefresh
                || !hasClock || scope == nil || scope != self.captureClassificationScope()
                || main != self.mainDividerAnchor || zone != self.zoneDividerAnchor {
                if attempt < 3 {
                    self.scanNativeLayout(after: .milliseconds(600), attempt: attempt + 1)
                    return
                }
                self.nativeScanTask = nil
                self.nativeLayoutNeedsRefresh = false
                self.isRearranging = false
                self.isFinishingRearrangement = false
                self.overflowUnavailable(hasClock ? "The menu bar did not settle." : "No usable menu-bar snapshot.")
                return
            }
            self.nativeScanTask = nil
            self.isRearranging = false
            self.isFinishingRearrangement = false
            guard main != nil, let scope else {
                self.overflowUnavailable("Missing the main divider or display.")
                return
            }
            guard self.captureOverflowBaselines() else {
                self.overflowUnavailable("No stable divider baseline.")
                return
            }
            self.nativeRecords = records
            self.rendererOnlySnapshot = rendererOnly
            self.nativeClassificationScope = scope
            NotificationCenter.default.post(name: NativeMenuBarArrangement.didRefresh, object: nil)
            self.nativeClockFrames = records.compactMap {
                $0.identifier == "com.apple.menuextra.clock" ? $0.frame : nil
            }
            let screens = NSScreen.screens
            let displaysWithClock = screens.filter { screen in
                let height = self.clockMenuBarHeight(on: screen)
                let region = CGRect(x: screen.frame.minX, y: screen.frame.maxY - height,
                                    width: screen.frame.width, height: height)
                let band = ScreenGeometry.toAX(region)
                return self.nativeClockFrames.contains { band.contains(CGPoint(x: $0.midX, y: $0.midY)) }
            }.count
            let inScope = records.filter { scope.contains($0.frame) }.count
            self.logVisibility("layout snapshot accepted: generation=\(generation), records=\(records.count), clocks=\(self.nativeClockFrames.count), inScope=\(inScope), displays=\(screens.count), displaysWithClock=\(displaysWithClock)")
            self.commitNativeVisibility()
            self.drawDividers()
        }
    }

    private func logVisibility(_ message: String) {
        log.info("menu visibility \(self.visibilityMode, privacy: .public): \(message, privacy: .public)")
    }

    func shutdown() {
        isShuttingDown = true
        menuOwnerObservation = nil
        cancelDividerLifecycle()
        nativeScanTask?.cancel()
        nativeScanTask = nil
        releaseNativeVisibility()
        narrowDividers()
        if let dormantDivider {
            restoreDivider(dormantDivider)
            dormantDivider.button?.image = dividerImage(doubled: true)
        }
        drawDividers()
        pinTimer?.invalidate()
        if let clockMouseMonitor {
            NSEvent.removeMonitor(clockMouseMonitor)
            self.clockMouseMonitor = nil
        }
        if let localMouseMonitor {
            NSEvent.removeMonitor(localMouseMonitor)
            self.localMouseMonitor = nil
        }
    }

    /// Sets both dividers to the width the current state asks for, from the remembered
    /// anchors. Never measures: measuring belongs to `updateOrder`, which has to wait for
    /// the bar to hold still, and this runs the instant the user clicks.
    private func applyLengths() {
        if #available(macOS 27, *) {
            applyNativeVisibility()
            return
        }
        if let zoneDivider {
            setLength(zoneDivider, isZoneOpen ? Self.dividerWidth : widened(zoneDivider))
        }
        setLength(mainDivider, isHiding ? widened(mainDivider) : Self.dividerWidth)
    }

    /// Enough to carry the item's own right edge past the left of the screen, which is
    /// exactly what it takes to sweep that side away. Asking for more is not free: an item
    /// too wide for the bar stops being drawn, and while that does not matter for a
    /// divider, an absurd width makes the frames unreadable when something goes wrong.
    private func widened(_ item: NSStatusItem) -> CGFloat {
        guard let right = anchor(of: item), right > 0 else { return Self.dividerWidth }
        return right + Self.overshoot
    }

    private func setLength(_ item: NSStatusItem, _ length: CGFloat) {
        guard item.length != length else { return }
        item.length = length
        lastWidthChange = Date()
    }

    private func updateIcon() {
        // Points towards where the hidden items are: left when they are off-screen and a
        // click would bring them back, right when they are visible and a click puts them
        // away again.
        let symbol = Preferences.shared.toggleSymbol.symbolName(hiding: isHiding && visibilityMode != "unavailable")
        guard let button = toggle.button else { return }
        guard let image = toggleImages[symbol] ?? StatusItemLayout.toggleImage(named: symbol) else { return }
        if button.image !== image {
            toggleImages[symbol] = image
            button.image = image
        }

        // Assigning an image also resets AppKit's outer padding. Apply it
        // synchronously, including when switching back to a cached symbol.
        if #available(macOS 27, *), let content = button.window?.contentView,
           let container = button.superview, container.isDescendant(of: content),
           let padding = StatusItemLayout.horizontalPadding(in: content, around: container),
           StatusItemLayout.updateTogglePadding(padding, paired: extraDivider != nil) {
            content.layoutSubtreeIfNeeded()
        }
    }

    /// Redraws everything from the current preferences, and creates or removes the second
    /// divider to match the switch.
    ///
    /// Driven by `UserDefaults.didChangeNotification` rather than by the settings window
    /// calling back, so appearance follows the stored value however it was changed:
    /// including from the command line, which is how it gets tested.
    func refreshAppearance() {
        guard !isShuttingDown else { return }
        let appearance = AppearancePreferences()
        guard appearance != lastAppearancePreferences
                || appearance.alwaysHiddenEnabled != (extraDivider != nil) else { return }
        dividerImages.removeAll(keepingCapacity: true)
        toggleImages.removeAll(keepingCapacity: true)
        lastAppearancePreferences = appearance
        // This filters only defaults notifications. Visibility, ordering and
        // recreated controls still draw directly from their state transitions.
        if appearance.alwaysHiddenEnabled {
            addExtraDivider(openingZone: true)
        } else {
            removeExtraDivider()
        }
        drawDividers()
        updateIcon()
    }

    /// Only touch our divider windows. Restore hit testing when they become
    /// narrow again, including before Command-drag. The remote menu-bar host
    /// can have its own hit region, independent of this AppKit window.
    private func setDividerPassive(_ item: NSStatusItem, _ passive: Bool) {
        let key = ObjectIdentifier(item)
        let window = item.button?.window
        if let previous = passiveDividerWindows[key], !passive || previous !== window {
            previous.ignoresMouseEvents = false
            passiveDividerWindows.removeValue(forKey: key)
        }
        guard passive, let window, window !== toggle.button?.window, !window.ignoresMouseEvents else { return }
        passiveDividerWindows[key] = window
        window.ignoresMouseEvents = true
    }

    /// Dormant dividers collapse completely. Active dividers keep their layout
    /// metrics, including when a closed group suppresses the divider artwork.
    private func drawDividers() {
        var dividers: [(NSStatusItem, Bool)] = [(mainDivider, false)]
        if let zoneDivider { dividers.append((zoneDivider, true)) }
        // An added or retiring item is temporarily outside the last measured order.
        // Keep it visible while lifecycle changes restore and settle the whole bar.
        for item in [extraDivider, retiringDivider].compactMap({ $0 }) {
            if !dividers.contains(where: { $0.0 === item }) { dividers.append((item, true)) }
        }
        if let dormantDivider, !isShuttingDown {
            // Feature-off slots stay outside scans and arrangement. Revalidate
            // their existing layout without reopening them on ordinary toggles.
            dormantDivider.button?.image = nil
            if !collapsedDividers.collapse(dormantDivider) {
                restoreDivider(dormantDivider)
                dormantDivider.button?.image = dividerImage(doubled: true)
            }
        }
        for (item, doubled) in dividers {
            let requestedClosed = item !== retiringDivider && (isHiding || (doubled && !isZoneOpen))
            if #available(macOS 27, *) {
                // Preserve the image's layout metrics. Alpha changes drawing only;
                // replacing it with nil would invalidate the width baseline.
                let image = dividerImage(doubled: doubled)
                if item.button?.image !== image { item.button?.image = image }
                let hiddenDrawing = item.length > Self.dividerWidth || (requestedClosed
                    && (visibilityMode == "overflow" || visibilityMode == "overflow-pending"
                        || visibilityMode == "overflow-marker"))
                let passive = hiddenDrawing && !isShuttingDown
                let alpha: CGFloat = passive ? 0 : 1
                if item.button?.alphaValue != alpha { item.button?.alphaValue = alpha }
                setDividerPassive(item, passive)
            } else if !isRearranging && requestedClosed {
                item.button?.image = nil
            } else {
                item.button?.image = dividerImage(doubled: doubled)
            }
        }
    }

    // MARK: - The second divider

    private func cancelDividerLifecycle() {
        dividerLifecycleGeneration += 1
        dividerLifecycleTask?.cancel()
        dividerLifecycleTask = nil
    }

    private func beginDividerLifecycle() -> Int {
        cancelDividerLifecycle()
        nativeScanGeneration += 1
        nativeScanTask?.cancel()
        nativeScanTask = nil
        isRearranging = false
        isFinishingRearrangement = false
        nativeRecords = nil
        nativeClassificationScope = nil
        nativeClockFrames = []
        nativeLayoutNeedsRefresh = true
        overflowBaselines = [:]
        releaseNativeVisibility()
        narrowDividers()
        return dividerLifecycleGeneration
    }

    private func addExtraDivider(openingZone: Bool) {
        guard !isShuttingDown, extraDivider == nil else { return }
        let generation = beginDividerLifecycle()
        if UserDefaults.standard.object(forKey: Self.retainedDividerIdentityKey) != nil {
            UserDefaults.standard.removeObject(forKey: Self.retainedDividerIdentityKey)
        }

        let item: NSStatusItem
        if let retiringDivider {
            // The pending removal has not happened. Reuse the exact same item,
            // retaining its native position and one owner of its autosave name.
            item = retiringDivider
            self.retiringDivider = nil
        } else if let dormantDivider {
            item = dormantDivider
            self.dormantDivider = nil
            restoreDivider(item)
        } else {
            item = NSStatusBar.system.statusItem(withLength: Self.dividerWidth)
            let retainedSlot = boundary.autosaveName.flatMap(DividerSlot.init(rawValue:)) ?? .original
            item.autosaveName = retainedSlot.other.rawValue
            item.button?.isEnabled = false
        }
        extraDivider = item

        // Switched on, the zone starts open. Where a new status item lands is macOS's
        // decision, and if it landed to the left of things the user meant to keep, they
        // would disappear at the moment of turning the switch on with no way to see what
        // went. Open, nothing moves, and the divider can be dragged into place first.
        if openingZone {
            isHiding = false
            isZoneOpen = true
            Preferences.shared.zoneOpen = true
            onToggle(false, false)
        }

        dividerLifecycleTask = Task { @MainActor [weak self, weak item] in
            do { try await Task.sleep(for: .milliseconds(600)) }
            catch { return }
            guard let self, let item, !self.isShuttingDown,
                  generation == self.dividerLifecycleGeneration,
                  self.extraDivider === item else { return }
            self.dividerLifecycleTask = nil
            self.updateOrder()
            self.apply()
        }
        log.info("always hidden divider added")
    }

    private func removeExtraDivider() {
        guard !isShuttingDown, let extraDivider else { return }
        let generation = beginDividerLifecycle()
        // Roles follow the last fully revealed geometry, not creation order.
        // Keep the rightmost item with its own name and retire the leftmost one.
        let item: NSStatusItem
        if ordered.count == 2, let main = ordered.last, let zone = ordered.first {
            boundary = main
            item = zone
        } else {
            item = extraDivider
        }
        retiringDivider = item
        self.extraDivider = nil
        ordered = [boundary]
        persistSingleDividerIdentity()
        isZoneOpen = false
        Preferences.shared.zoneOpen = false

        // Reveal both before deciding which native object is on the left. On
        // macOS 27 that object becomes a zero-width dormant slot; uninstalling it
        // can asynchronously delete its autosaved position after a local restore.
        setLength(item, Self.dividerWidth)
        setLength(boundary, Self.dividerWidth)

        dividerLifecycleTask = Task { @MainActor [weak self, weak item] in
            do { try await Task.sleep(for: .milliseconds(600)) }
            catch { return }
            guard let self, let item, !self.isShuttingDown,
                  generation == self.dividerLifecycleGeneration,
                  self.retiringDivider === item else { return }
            // A setting can change before the previous Command-drag scan has
            // settled. Both items have now been narrow and revealed for 600ms.
            let retired = self.resolveRetiringDividerOrder() ?? item
            if #available(macOS 27, *) {
                // Even an unknown future layout must retain the native object:
                // uninstalling it is known to delete its saved position later.
                self.dormantDivider = retired
                retired.button?.image = nil
                if self.collapsedDividers.collapse(retired) {
                    self.lastWidthChange = Date()
                } else {
                    self.restoreDivider(retired)
                    retired.button?.image = dividerImage(doubled: true)
                }
            } else {
                self.removeDividerPreservingPosition(retired)
            }
            self.retiringDivider = nil
            self.anchors.removeValue(forKey: ObjectIdentifier(retired))
            do { try await Task.sleep(for: .milliseconds(600)) }
            catch { return }
            guard !self.isShuttingDown, generation == self.dividerLifecycleGeneration else { return }
            self.dividerLifecycleTask = nil
            self.updateOrder()
            self.apply()
        }
        log.info("always hidden divider disabled")
    }

    private func resolveRetiringDividerOrder() -> NSStatusItem? {
        guard let retiringDivider else { return nil }
        if let kept = boundary.button?.window?.frame,
           let removed = retiringDivider.button?.window?.frame,
           kept.width >= Self.dividerWidth, removed.width >= Self.dividerWidth,
           kept.midX.isFinite, removed.midX.isFinite,
           kept.midX < removed.midX {
            let previous = boundary
            boundary = retiringDivider
            self.retiringDivider = previous
        }
        ordered = [boundary]
        persistSingleDividerIdentity()
        return self.retiringDivider
    }

    private func persistSingleDividerIdentity() {
        guard !Preferences.shared.alwaysHiddenEnabled,
              let name = boundary.autosaveName, DividerSlot(rawValue: name) != nil,
              UserDefaults.standard.string(forKey: Self.retainedDividerIdentityKey) != name else { return }
        UserDefaults.standard.set(name, forKey: Self.retainedDividerIdentityKey)
    }

    private func removeDividerPreservingPosition(_ item: NSStatusItem) {
        collapsedDividers.release(item)
        guard let autosaveName = item.autosaveName, !autosaveName.isEmpty else {
            NSStatusBar.system.removeStatusItem(item)
            return
        }
        let defaults = UserDefaults.standard
        let domain = Bundle.main.bundleIdentifier ?? "io.github.snowdrit.Cornice"
        let key = "NSStatusItem Preferred Position \(autosaveName)"
        // Read immediately before removal, so a user's latest drag wins. Do not
        // read registered defaults or reset autosaveName: nil clears saved data.
        let saved = defaults.persistentDomain(forName: domain)?[key]
        NSStatusBar.system.removeStatusItem(item)
        // AppKit can delete its position when removing the item. Restore only
        // that deletion, never a concurrently written replacement (zero is valid).
        if let saved, defaults.persistentDomain(forName: domain)?[key] == nil {
            defaults.set(saved, forKey: key)
        }
    }

    /// A thin vertical bar, drawn rather than taken from SF Symbols so its weight does
    /// not change with the system's symbol styling. Doubled, it is the always hidden one.
    private func dividerImage(doubled: Bool) -> NSImage {
        if let image = dividerImages[doubled] { return image }
        let height = CGFloat(Preferences.shared.dividerHeight)
        let asked = CGFloat(Preferences.shared.dividerThickness)
        let gap: CGFloat = 2
        // Two bars have to share the width of one divider, so at the thickest setting
        // they thin out rather than the item growing. A divider that changed width with
        // its weight would shift every icon left of it.
        let thickness = doubled ? min(asked, (Self.dividerWidth - gap) / 2) : asked
        let total = doubled ? thickness * 2 + gap : thickness

        let size = NSSize(width: Self.dividerWidth, height: height)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor.black.setFill()
        var x = (size.width - total) / 2
        for _ in 0..<(doubled ? 2 : 1) {
            NSBezierPath(
                roundedRect: NSRect(x: x, y: 0, width: thickness, height: height),
                xRadius: thickness / 2, yRadius: thickness / 2).fill()
            x += thickness + gap
        }
        image.unlockFocus()
        image.isTemplate = true
        dividerImages[doubled] = image
        return image
    }

    @objc private func buttonClicked() {
        // Right-click opens the menu, left-click toggles. Attaching the menu to the item
        // permanently would swallow the left click too, which is the one that matters.
        //
        // Shown directly rather than by assigning `menu` and calling `performClick`:
        // that re-enters this same handler, and the menu never appeared.
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp, let contextMenu, let button = toggle.button {
            contextMenu.popUp(
                positioning: nil,
                at: NSPoint(x: 0, y: button.bounds.minY - 4),
                in: button)
            return
        }

        if #available(macOS 27, *), NSEvent.pressedMouseButtons == 0, ownTrackingMenus.isEmpty {
            // This button action has finished; its mouse-down cooldown must not
            // delay the requested visibility change. The normal interaction
            // guard still reads current menu/panel state before changing widths.
            lastMenuInteraction = nil
            menuObservedAt = nil
        }

        // ⌥-click reaches the always hidden zone. It goes on the toggle because the
        // divider itself cannot be clicked: widened, it is an invisible strip most of the
        // width of the screen, and anything clickable that size eats other people's
        // clicks. There is a keyboard shortcut for the same action.
        if event?.modifierFlags.contains(.option) == true, extraDivider != nil {
            toggleZone(fromButton: true)
            return
        }
        toggleHiding(fromButton: true)
    }
}
