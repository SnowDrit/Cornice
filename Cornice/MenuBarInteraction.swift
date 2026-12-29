import AppKit
import CoreGraphics

/// A metadata-only indication that a menu-bar interaction may still be open.
/// Window levels and the 12-point attachment gap are a heuristic, not proof of
/// menu tracking. Physical checks must cover the installed system's popovers.
@MainActor
enum MenuBarInteraction {
    enum Observation: Equatable, Sendable {
        case open
        case notificationCenter
        case closed
        case unavailable
    }

    enum Blocker: String {
        case ownMenu, mouseButton, menuOrPanel, notificationCenter, windowMetadata, cooldown
    }

    static func hasOpenMenu(barFrames: [CGRect]) -> Observation {
        let controlCenter = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.controlcenter")
        let notifications = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui")
        let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        return observation(windowInfo: windows, barFrames: barFrames,
                           systemPanelOwnerPIDs: Set(controlCenter.map(\.processIdentifier)),
                           notificationCenterPIDs: Set(notifications.map(\.processIdentifier)))
    }

    /// Separate decoding from observation so unavailable metadata is testable
    /// without querying windows or launching an application.
    nonisolated static func observation(windowInfo: [[String: Any]]?, barFrames: [CGRect],
                                        systemPanelOwnerPIDs: Set<pid_t>,
                                        notificationCenterPIDs: Set<pid_t> = []) -> Observation {
        guard !barFrames.isEmpty, barFrames.allSatisfy(valid), let windowInfo else { return .unavailable }
        var result = Observation.closed
        for window in windowInfo {
            // A dismissed panel can remain in the on-screen list after its
            // fade has finished. Do not let that transparent window hold a
            // pending action. Keep protecting partially visible menus.
            if (window[kCGWindowAlpha as String] as? NSNumber)?.doubleValue == 0 { continue }
            guard let layer = window[kCGWindowLayer as String] as? NSNumber,
                  let owner = window[kCGWindowOwnerPID as String] as? NSNumber,
                  let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary), finite(frame) else {
                result = .unavailable
                continue
            }
            let notification = notificationCenterPIDs.contains(owner.int32Value)
            if isMenuWindow(frame: frame, layer: layer.intValue, barFramesAX: barFrames,
                            isSystemPanelOwner: notification || systemPanelOwnerPIDs.contains(owner.int32Value)) {
                return notification ? .notificationCenter : .open
            }
        }
        return result
    }

    nonisolated static func isMenuWindow(frame: CGRect, layer: Int, barFramesAX: [CGRect],
                                         isSystemPanelOwner: Bool = false) -> Bool {
        guard valid(frame) else { return false }
        // Exact NC/Control Center owners may present panels below status-bar
        // level. Other windows need a menu/status level; help-level tooltips
        // and higher overlays are not evidence of a menu interaction.
        let eligibleLevel = isSystemPanelOwner
            ? layer >= 0
            : layer >= NSWindow.Level.mainMenu.rawValue && layer < Int(CGWindowLevelForKey(.helpWindow))
        guard eligibleLevel else { return false }
        return barFramesAX.contains { bar in
            valid(bar) && frame.minX < bar.maxX && frame.maxX > bar.minX
                && frame.minY >= bar.minY && frame.minY <= bar.maxY + 12
                && frame.maxY > bar.maxY + 1
        }
    }

    nonisolated private static func valid(_ frame: CGRect) -> Bool {
        finite(frame) && frame.width > 0 && frame.height > 0
    }

    nonisolated private static func finite(_ frame: CGRect) -> Bool {
        !frame.isNull && !frame.isInfinite
            && frame.minX.isFinite && frame.minY.isFinite
            && frame.width.isFinite && frame.height.isFinite
            && frame.maxX.isFinite && frame.maxY.isFinite
    }
}
