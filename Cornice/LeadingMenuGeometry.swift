import AppKit
import ApplicationServices

/// Reads only the geometry of the given application's top-level menu bar.
/// The caller supplies the active app and screen in Accessibility coordinates
/// (the coordinate space returned by CGDisplayBounds).
@MainActor
enum LeadingMenuGeometry {
    struct Measurement: Sendable {
        let maxX: CGFloat
        /// On an LTR Mac, Apple and the application name precede the
        /// application's optional titles. Keep that edge separately. It is
        /// a sizing hint, never a substitute for the complete menu width.
        let applicationMenuMaxX: CGFloat?

        /// A first activation may precede the owner's first AX response.
        /// Estimate only the change in title width from a measured row.
        /// A localized application name may differ from its menu title,
        /// so never apply a change larger than one overflow slot or treat
        /// this as a fresh measurement of the other menu titles.
        @MainActor
        func preview(replacing oldTitle: String?, with newTitle: String?) -> Measurement? {
            guard let applicationMenuMaxX, let oldTitle, !oldTitle.isEmpty,
                  let newTitle, !newTitle.isEmpty else { return nil }
            let font = NSFont.boldSystemFont(ofSize: NSFont.menuBarFont(ofSize: 0).pointSize)
            func width(_ title: String) -> CGFloat {
                (title as NSString).size(withAttributes: [.font: font]).width.rounded()
            }
            let delta = width(newTitle) - width(oldTitle)
            let edge = applicationMenuMaxX + delta
            guard abs(delta) <= 24, edge > 0, edge < maxX else { return nil }
            return Measurement(maxX: maxX, applicationMenuMaxX: edge)
        }
    }

    enum Failure: LocalizedError, Sendable {
        case permissionMissing
        case menuUnavailable(Int32)
        case layoutUnsupported
        case timedOut

        nonisolated var isTransient: Bool {
            switch self {
            case .timedOut: true
            case .menuUnavailable(let code): code == AXError.cannotComplete.rawValue
            case .permissionMissing, .layoutUnsupported: false
            }
        }

        nonisolated var errorDescription: String? {
            switch self {
            case .permissionMissing: "Accessibility permission is missing."
            case .menuUnavailable(let code): "The application menu is unavailable (\(code))."
            case .layoutUnsupported: "The application menu geometry does not match the target screen."
            case .timedOut: "Reading the application menu geometry exceeded its time limit."
            }
        }
    }

    static func capture(processID: pid_t, screenFrame: CGRect) async throws -> Measurement {
        try Task.checkCancellation()
        guard AXIsProcessTrusted() else { throw Failure.permissionMissing }
        guard isFiniteRectangle(screenFrame) else { throw Failure.layoutUnsupported }
        let deadline = ContinuousClock.now.advanced(by: .milliseconds(750))
        let observation = Task.detached(priority: .userInitiated) {
            try Self.read(processID: processID, screenFrame: screenFrame, deadline: deadline)
        }
        return try await withTaskCancellationHandler {
            let frame = try await observation.value
            try Task.checkCancellation()
            return frame
        } onCancel: {
            observation.cancel()
        }
    }

    nonisolated private static func read(processID: pid_t, screenFrame: CGRect,
        deadline: ContinuousClock.Instant) throws -> Measurement {
        let application = AXUIElementCreateApplication(processID)
        let menuValue = try attribute(kAXMenuBarAttribute, of: application, deadline: deadline)
        guard CFGetTypeID(menuValue) == AXUIElementGetTypeID() else {
            throw Failure.layoutUnsupported
        }
        let menu = menuValue as! AXUIElement
        let menuFields = try attributes([kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute],
                                        of: menu, deadline: deadline)
        guard menuFields[0] as? String == kAXMenuBarRole else { throw Failure.layoutUnsupported }
        let menuFrame = try frame(position: menuFields[1], size: menuFields[2])
        // A one-point tolerance accommodates fractional AX coordinates, without
        // translating a menu returned for a different display onto this screen.
        guard screenFrame.insetBy(dx: -1, dy: -1).contains(menuFrame),
              abs(menuFrame.minY - screenFrame.minY) <= 1 else {
            throw Failure.layoutUnsupported
        }
        let childrenValue = try attribute(kAXChildrenAttribute, of: menu, deadline: deadline)
        guard let children = childrenValue as? [AXUIElement] else { throw Failure.layoutUnsupported }
        var result: CGRect?
        var applicationMenuMaxX: CGFloat?
        for (index, child) in children.enumerated() {
            let fields = try attributes([kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute],
                                        of: child, deadline: deadline)
            guard fields[0] as? String == kAXMenuBarItemRole else {
                throw Failure.layoutUnsupported
            }
            // Disabled titles still occupy the bar and must remain clickable
            // through native menu navigation when their state changes.
            let itemFrame = try frame(position: fields[1], size: fields[2])
            guard menuFrame.insetBy(dx: -1, dy: -1).contains(itemFrame),
                  screenFrame.insetBy(dx: -1, dy: -1).contains(itemFrame),
                  abs(itemFrame.minY - screenFrame.minY) <= 1 else {
                throw Failure.layoutUnsupported
            }
            if index == 1, let first = result, itemFrame.minX >= first.maxX - 1 {
                applicationMenuMaxX = itemFrame.maxX
            }
            result = result.map { $0.union(itemFrame) } ?? itemFrame
        }
        try checkBudget(deadline)
        guard let result else { throw Failure.menuUnavailable(AXError.noValue.rawValue) }
        return Measurement(maxX: result.maxX, applicationMenuMaxX: applicationMenuMaxX)
    }

    nonisolated private static func attribute(_ name: String, of element: AXUIElement,
        deadline: ContinuousClock.Instant) throws -> CFTypeRef {
        try prepare(element, deadline: deadline)
        var value: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(element, name as CFString, &value)
        try checkBudget(deadline)
        guard error == .success else { throw Failure.menuUnavailable(error.rawValue) }
        guard let value else { throw Failure.menuUnavailable(AXError.noValue.rawValue) }
        return value
    }

    nonisolated private static func attributes(_ names: [String], of element: AXUIElement,
        deadline: ContinuousClock.Instant) throws -> [AnyObject] {
        try prepare(element, deadline: deadline)
        var values: CFArray?
        let error = AXUIElementCopyMultipleAttributeValues(element, names as CFArray, [], &values)
        try checkBudget(deadline)
        guard error == .success else { throw Failure.menuUnavailable(error.rawValue) }
        guard let fields = values as? [AnyObject], fields.count == names.count else {
            throw Failure.layoutUnsupported
        }
        return fields
    }

    nonisolated private static func prepare(_ element: AXUIElement,
        deadline: ContinuousClock.Instant) throws {
        try checkBudget(deadline)
        let remaining = ContinuousClock.now.duration(to: deadline).components
        let seconds = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
        guard seconds > 0 else { throw Failure.timedOut }
        let error = AXUIElementSetMessagingTimeout(element, Float(min(0.08, seconds)))
        guard error == .success else { throw Failure.menuUnavailable(error.rawValue) }
    }

    nonisolated private static func checkBudget(_ deadline: ContinuousClock.Instant) throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw Failure.timedOut }
    }

    nonisolated private static func frame(position: AnyObject, size: AnyObject) throws -> CGRect {
        guard CFGetTypeID(position) == AXValueGetTypeID(), CFGetTypeID(size) == AXValueGetTypeID() else {
            throw Failure.layoutUnsupported
        }
        var point = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions) else {
            throw Failure.layoutUnsupported
        }
        let result = CGRect(origin: point, size: dimensions)
        guard isFiniteRectangle(result) else { throw Failure.layoutUnsupported }
        return result
    }

    nonisolated private static func isFiniteRectangle(_ frame: CGRect) -> Bool {
        frame.origin.x.isFinite && frame.origin.y.isFinite
            && frame.size.width.isFinite && frame.size.height.isFinite
            && frame.maxX.isFinite && frame.maxY.isFinite
            && frame.size.width > 0 && frame.size.height > 0
    }
}
