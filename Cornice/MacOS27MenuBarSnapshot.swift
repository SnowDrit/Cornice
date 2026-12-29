//
//  MacOS27MenuBarSnapshot.swift
//  Cornice
//

import AppKit
import ApplicationServices
import OSLog

/// Reads only status-item accessibility trees. It never opens menus, requests
/// permission, or examines application windows.
@MainActor
enum MacOS27MenuBarSnapshot {
    struct Record: Sendable {
        let ownerBundleID: String
        let identifier: String?
        /// Accessibility coordinates: origin at the top-left of the primary screen.
        let frame: CGRect
        let title: String?
        let description: String?
    }

    private struct Application: Sendable {
        let pid: pid_t
        let bundleID: String
    }

    /// Counts existing reads and observed traversal stops, never item content.
    private struct ScanDiagnostics: Sendable {
        var extrasRoots = 0
        var fallbackRoots = 0
        var readFailures = 0
        var cannotComplete = 0
        var deadline = 0
        var nodeBudget = 0
        var cancelled = 0

        nonisolated init() {}

        mutating func add(_ other: Self) {
            extrasRoots += other.extrasRoots
            fallbackRoots += other.fallbackRoots
            readFailures += other.readFailures
            cannotComplete += other.cannotComplete
            deadline += other.deadline
            nodeBudget += other.nodeBudget
            cancelled += other.cancelled
        }

        var summary: String {
            "extras=\(extrasRoots) fallback=\(fallbackRoots) readFailures=\(readFailures)"
                + " cannotComplete=\(cannotComplete) deadline=\(deadline)"
                + " nodeBudget=\(nodeBudget) cancelled=\(cancelled)"
        }
    }

    private struct ScanResult: Sendable {
        let records: [Record]
        let isRenderer: Bool
        let diagnostics: ScanDiagnostics
        var privacyGeometryUnavailable = false
    }

    enum PrivacyReadFailure: Error {
        case permissionMissing
        case unavailable(Int32)
        case layoutUnavailable

        var isTransient: Bool {
            if case .unavailable(let code) = self { return code == AXError.cannotComplete.rawValue }
            return false
        }
    }

    struct RendererLayout: Sendable {
        let privacy: CGRect?
        let clock: CGRect
        /// A positive observation only. Some system builds omit the button
        /// from AXExtrasMenuBar even when it is on another Space.
        let overflowButton: CGRect?
    }

    /// Read live controls separately from the revealed group snapshot. Absence
    /// of the privacy control requires a complete read of the renderer.
    static func captureRendererLayout(in scope: MenuBarClassificationScope) async throws -> RendererLayout {
        try Task.checkCancellation()
        guard AXIsProcessTrusted() else { throw PrivacyReadFailure.permissionMissing }
        let renderers = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent")
        guard renderers.count == 1 else { throw PrivacyReadFailure.layoutUnavailable }
        let app = Application(pid: renderers[0].processIdentifier, bundleID: "com.apple.MenuBarAgent")
        let observation = Task.detached(priority: .userInitiated) { Self.scan(app, systemItemsOnly: true) }
        return try await withTaskCancellationHandler {
            let result = await observation.value
            try Task.checkCancellation()
            let diagnostics = result.diagnostics
            guard diagnostics.cancelled == 0 else { throw CancellationError() }
            guard diagnostics.cannotComplete == 0, diagnostics.deadline == 0 else {
                throw PrivacyReadFailure.unavailable(AXError.cannotComplete.rawValue)
            }
            guard diagnostics.readFailures == 0, diagnostics.nodeBudget == 0,
                  diagnostics.extrasRoots + diagnostics.fallbackRoots > 0,
                  !result.privacyGeometryUnavailable,
                  let clock = result.records.first(where: {
                      $0.identifier == "com.apple.menuextra.clock" && scope.contains($0.frame)
                  }) else { throw PrivacyReadFailure.layoutUnavailable }
            let indicators = result.records.filter {
                $0.identifier == "com.apple.menuextra.audiovideo"
            }
            guard indicators.count <= 1, indicators.allSatisfy({ scope.contains($0.frame) }) else {
                throw PrivacyReadFailure.layoutUnavailable
            }
            let overflow = result.records.first {
                $0.identifier == "menu-bar-overflow-indicator" && scope.contains($0.frame)
            }
            return RendererLayout(privacy: indicators.first?.frame, clock: clock.frame,
                                  overflowButton: overflow?.frame)
        } onCancel: {
            observation.cancel()
        }
    }

    /// A missing permission, nonresponsive process, or unlaid-out item contributes
    /// no records. Callers must retain previous classification for missing items.
    static func capture() async -> [Record] {
        guard AXIsProcessTrusted() else {
            log.info("menu snapshot capture: trusted=false apps=0 records=0 rendererApps=0 rendererRecords=0 rendererClocks=0")
            return []
        }
        var seen = Set<pid_t>()
        // Explicit lookup also covers the agent if Workspace omits it from its
        // ordinary application list on a later system build.
        let running = NSWorkspace.shared.runningApplications
            + NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.MenuBarAgent")
        let applications = running.compactMap { app -> Application? in
            guard let bundleID = app.bundleIdentifier,
                  seen.insert(app.processIdentifier).inserted else { return nil }
            return Application(pid: app.processIdentifier, bundleID: bundleID)
        }
        return await withTaskGroup(of: ScanResult.self, returning: [Record].self) { group in
            for application in applications {
                group.addTask { Self.scan(application) }
            }
            var records: [Record] = []
            var diagnostics = ScanDiagnostics()
            var rendererDiagnostics = ScanDiagnostics()
            var rendererApps = 0
            var rendererRecords = 0
            var rendererClocks = 0
            for await result in group {
                records.append(contentsOf: result.records)
                diagnostics.add(result.diagnostics)
                if result.isRenderer {
                    rendererApps += 1
                    rendererRecords += result.records.count
                    rendererClocks += result.records.filter { $0.identifier == "com.apple.menuextra.clock" }.count
                    rendererDiagnostics.add(result.diagnostics)
                }
            }
            log.info("menu snapshot capture: trusted=true apps=\(applications.count, privacy: .public) records=\(records.count, privacy: .public) rendererApps=\(rendererApps, privacy: .public) rendererRecords=\(rendererRecords, privacy: .public) rendererClocks=\(rendererClocks, privacy: .public) all={\(diagnostics.summary, privacy: .public)} renderer={\(rendererDiagnostics.summary, privacy: .public)}")
            return records.sorted {
                if $0.frame.minX != $1.frame.minX { return $0.frame.minX < $1.frame.minX }
                return $0.ownerBundleID < $1.ownerBundleID
            }
        }
    }

    /// Native raw values on 26A428 (MIT source):
    /// https://raw.githubusercontent.com/happy666End/MenuBarHider/main/MenuBarHider/Services/SystemItems.swift
    /// AX identifier strings verified in the same build's executable at
    /// /System/Library/CoreServices/ControlCenter.app/Contents/MacOS/ControlCenter.
    /// In particular, native "volume" uses "sound", and "screenMirroring"
    /// uses "screen-mirroring"; legacy menu-extra names are not aliases here.
    nonisolated static func systemItemIdentifier(for accessibilityIdentifier: String?) -> Int? {
        switch accessibilityIdentifier {
        case "com.apple.menuextra.battery": return 0
        case "com.apple.menuextra.bluetooth": return 1
        case "com.apple.menuextra.clock": return 2
        case "com.apple.menuextra.display": return 3
        case "com.apple.menuextra.keyboard-brightness": return 4
        case "com.apple.menuextra.sound": return 5
        case "com.apple.menuextra.wifi": return 6
        case "com.apple.menuextra.screen-mirroring": return 7
        case "com.apple.menuextra.controlcenter": return 8
        default: return nil
        }
    }

    /// These extras were observed to disappear under an assertion even with
    /// every system identifier and their owning bundle allowed on 26A428.
    /// An unknown extra must not be assumed to have the same behavior.
    nonisolated static func isImplicitlyHiddenSystemItem(_ accessibilityIdentifier: String?) -> Bool {
        switch accessibilityIdentifier {
        case "com.apple.menuextra.airdrop", "com.apple.menuextra.user",
             "com.apple.menuextra.audiovideo": return true
        default: return false
        }
    }

    nonisolated private static func scan(_ app: Application, systemItemsOnly: Bool = false) -> ScanResult {
        let isMenuBarAgent = app.bundleID == "com.apple.MenuBarAgent"
        var diagnostics = ScanDiagnostics()
        guard !Task.isCancelled else {
            diagnostics.cancelled = 1
            return ScanResult(records: [], isRenderer: isMenuBarAgent, diagnostics: diagnostics)
        }
        let application = AXUIElementCreateApplication(app.pid)
        AXUIElementSetMessagingTimeout(application, 0.08)
        var extrasValue: CFTypeRef?
        let extrasError = AXUIElementCopyAttributeValue(application, "AXExtrasMenuBar" as CFString,
                                                        &extrasValue)
        if extrasError != .success { diagnostics.readFailures += 1 }
        if extrasError == .cannotComplete { diagnostics.cannotComplete = 1 }
        let extras: AXUIElement?
        if extrasError == .success, let extrasValue, CFGetTypeID(extrasValue) == AXUIElementGetTypeID() {
            extras = (extrasValue as! AXUIElement)
        } else {
            extras = nil
        }
        // Only the renderer gets an application-root fallback. Ordinary apps
        // must have AXExtrasMenuBar, otherwise their application menus/windows
        // would be mistaken for status items.
        guard extras != nil || (isMenuBarAgent && extrasError != .cannotComplete) else {
            return ScanResult(records: [], isRenderer: isMenuBarAgent, diagnostics: diagnostics)
        }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(500))
        var stopped = false
        var visited = 0
        var records: [Record] = []
        var privacyGeometryUnavailable = false

        func canRead() -> Bool {
            guard !stopped else { return false }
            guard !Task.isCancelled else { diagnostics.cancelled = 1; return false }
            guard visited < 128 else { diagnostics.nodeBudget = 1; return false }
            guard ContinuousClock.now < deadline else { diagnostics.deadline = 1; return false }
            return true
        }

        func children(_ element: AXUIElement) -> [AXUIElement] {
            guard canRead() else { return [] }
            AXUIElementSetMessagingTimeout(element, 0.08)
            var value: CFTypeRef?
            let error = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value)
            if error != .success { diagnostics.readFailures += 1 }
            if error == .cannotComplete { stopped = true; diagnostics.cannotComplete = 1 }
            guard error == .success else { return [] }
            guard let children = value as? [AXUIElement] else {
                diagnostics.readFailures += 1
                return []
            }
            return children
        }

        func visit(_ element: AXUIElement, depth: Int, systemIdentifiersOnly: Bool = false) {
            guard depth <= 3, canRead() else { return }
            visited += 1
            AXUIElementSetMessagingTimeout(element, 0.08)
            let attributes = systemItemsOnly
                ? [kAXRoleAttribute, kAXIdentifierAttribute, kAXPositionAttribute, kAXSizeAttribute]
                : [kAXRoleAttribute, kAXIdentifierAttribute, kAXPositionAttribute,
                   kAXSizeAttribute, kAXTitleAttribute, kAXDescriptionAttribute]
            var values: CFArray?
            let error = AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &values)
            if error != .success { diagnostics.readFailures += 1 }
            if error == .cannotComplete { stopped = true; diagnostics.cannotComplete = 1 }
            guard error == .success else { return }
            guard let values, CFArrayGetCount(values) == attributes.count else {
                diagnostics.readFailures += 1
                return
            }
            let fields = values as [AnyObject]
            // A successful batch can still contain an error for an individual
            // attribute. An unread identifier cannot prove privacy absence.
            for (index, value) in fields.prefix(2).enumerated() {
                guard CFGetTypeID(value) == AXValueGetTypeID() else { continue }
                var attributeError = AXError.success
                guard AXValueGetValue(value as! AXValue, .axError, &attributeError) else { continue }
                if index == 1 && (attributeError == .noValue || attributeError == .attributeUnsupported) {
                    continue
                }
                diagnostics.readFailures += 1
                if attributeError == .cannotComplete { stopped = true; diagnostics.cannotComplete = 1 }
                return
            }
            guard let role = fields[0] as? String else {
                diagnostics.readFailures += 1
                return
            }
            let identifier = fields[1] as? String
            let isSystemItem = identifier?.hasPrefix("com.apple.menuextra.") == true
                || (systemItemsOnly && identifier == "menu-bar-overflow-indicator")
            let isItem = isSystemItem || (!systemIdentifiersOnly && role == kAXMenuBarItemRole)
            if isItem {
                guard let frame = frame(position: fields[2], size: fields[3]) else {
                    if identifier == "com.apple.menuextra.audiovideo" {
                        privacyGeometryUnavailable = true
                    }
                    return
                }
                records.append(Record(ownerBundleID: app.bundleID, identifier: identifier, frame: frame,
                                      title: systemItemsOnly ? nil : fields[4] as? String,
                                      description: systemItemsOnly ? nil : fields[5] as? String))
                return
            }
            // MenuBarAgent wraps system items in hosting groups, unlike ordinary
            // app extras. Bounded traversal covers both without reading submenus.
            guard role != kAXMenuRole, role != kAXMenuBarItemRole,
                  !systemItemsOnly || (role != kAXApplicationRole && role != kAXButtonRole),
                  depth < 3 || systemItemsOnly else { return }
            let descendants = children(element)
            guard depth < 3 else {
                if systemItemsOnly && !descendants.isEmpty { diagnostics.nodeBudget = 1 }
                return
            }
            for child in descendants {
                visit(child, depth: depth + 1, systemIdentifiersOnly: systemIdentifiersOnly)
            }
        }

        if let extras {
            diagnostics.extrasRoots = 1
            for child in children(extras) { visit(child, depth: 1, systemIdentifiersOnly: systemItemsOnly) }
        }
        if isMenuBarAgent && records.isEmpty && canRead() {
            // Some macOS 27 builds expose the renderer's hosting groups only
            // through AXChildren. This reads no AXWindows or application menu.
            diagnostics.fallbackRoots = 1
            for child in children(application) { visit(child, depth: 1, systemIdentifiersOnly: true) }
        }
        return ScanResult(records: records, isRenderer: isMenuBarAgent, diagnostics: diagnostics,
                          privacyGeometryUnavailable: privacyGeometryUnavailable)
    }

    nonisolated private static func frame(position: AnyObject, size: AnyObject) -> CGRect? {
        guard CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else {
            return nil
        }
        var point = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions),
              point.x.isFinite, point.y.isFinite, dimensions.width.isFinite, dimensions.height.isFinite,
              dimensions.width > 0, dimensions.height > 0 else { return nil }
        return CGRect(origin: point, size: dimensions)
    }
}
