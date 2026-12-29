import AppKit

/// AppKit puts the button in a container narrower than its menu bar window.
/// Only use the single width relation between those two views of our own item.
@MainActor
enum StatusItemLayout {
    static let toggleLength: CGFloat = 28
    private static let standardPadding: CGFloat = 16
    private static let pairedPadding: CGFloat = 24

    static func toggleImage(named symbol: String) -> NSImage? {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Cornice")
        image?.isTemplate = true
        return image
    }

    static func horizontalPadding(in content: NSView, around container: NSView) -> NSLayoutConstraint? {
        // Independently implemented from the layout verified by our probe.
        // Related technique in Ice2 (GPL-3.0-or-later), source reference:
        // https://github.com/teddychan/ice-2/blob/1afd4e91ff5826ddc8631e36cc120f4bb41a4067/Ice/MenuBar/ControlItem/ControlItem.swift
        var match: NSLayoutConstraint?
        for constraint in content.constraints where constraint.firstItem === content
            && constraint.secondItem === container && constraint.firstAttribute == .width
            && constraint.secondAttribute == .width && constraint.relation == .equal
            && constraint.multiplier == 1 && constraint.constant.isFinite {
            guard match == nil else { return nil }
            match = constraint
        }
        return match
    }

    // Keep the 28 pt button and its system symbol at their native sizes.
    // On 27.2.1 the two dividers need another 4 pt per side to push the last
    // ordinary slot past the short-menu cutoff. Keep this stable across Spaces.
    static func updateTogglePadding(_ constraint: NSLayoutConstraint, paired: Bool) -> Bool {
        let target = paired ? pairedPadding : standardPadding
        let previous = paired ? standardPadding : pairedPadding
        guard constraint.isActive, constraint.constant == previous else { return false }
        constraint.constant = target
        return true
    }
}

/// Keeps owned divider identities while removing their layout width.
/// Capture anchors before collapse; restored frames require a settled layout.
@MainActor
final class CollapsedStatusItem {
    @MainActor
    private struct Entry {
        let item: NSStatusItem
        let button: NSStatusBarButton
        let container: NSView
        let contentView: NSView
        let window: NSWindow
        let constraint: NSLayoutConstraint
        let wasActive: Bool
        let originalConstant: CGFloat

        var hasSameLayout: Bool {
            item.button === button && button.superview === container &&
                button.window === window && window.contentView === contentView &&
                container.window === window && constraint.firstItem === contentView &&
                constraint.secondItem === container
        }
    }

    private let restoredLength: CGFloat
    private var entries: [ObjectIdentifier: Entry] = [:]

    init(restoredLength: CGFloat = 10) {
        precondition(restoredLength.isFinite && restoredLength > 0)
        self.restoredLength = restoredLength
    }

    var hasCollapsedItems: Bool { !entries.isEmpty }

    func isCollapsed(_ item: NSStatusItem) -> Bool {
        entries[ObjectIdentifier(item)] != nil
    }

    /// True means the verified layout was updated, not that the renderer settled.
    /// On false the caller must keep a visible, inert divider, not a blank slot.
    @discardableResult
    func collapse(_ item: NSStatusItem) -> Bool {
        guard Bundle.main.bundleIdentifier == "io.github.snowdrit.Cornice",
              let name = item.autosaveName,
              ["CorniceBoundary", "CorniceAlwaysHidden"].contains(name) else { return false }
        let identifier = ObjectIdentifier(item)
        let entry: Entry
        if let existing = entries[identifier] {
            guard existing.hasSameLayout else {
                restore(item)
                return false
            }
            if !existing.constraint.isActive, existing.constraint.constant == 0,
               item.length == 0, existing.window.frame.width == 0 {
                return true
            }
            entry = existing
        } else {
            guard let button = item.button,
                  let container = button.superview,
                  let window = button.window,
                  let content = window.contentView,
                  container.window === window,
                  container === content || container.isDescendant(of: content) else { return false }

            guard let constraint = StatusItemLayout.horizontalPadding(in: content, around: container) else { return false }
            entry = Entry(item: item, button: button, container: container,
                          contentView: content, window: window, constraint: constraint,
                          wasActive: constraint.isActive, originalConstant: constraint.constant)
            entries[identifier] = entry
        }
        entry.constraint.isActive = false
        item.length = 0
        // AppKit copies this constant as external padding to its existing replicas.
        // Set it after length, whose layout update restores the normal padding.
        entry.constraint.constant = 0
        entry.window.setContentSize(NSSize(width: 0, height: entry.window.frame.height))
        return true
    }

    /// Restore before reading new anchors, entering arrangement, or using spacers.
    @discardableResult
    func restore(_ item: NSStatusItem) -> Bool {
        guard let entry = entries.removeValue(forKey: ObjectIdentifier(item)) else { return true }
        let sameLayout = entry.hasSameLayout
        if sameLayout { entry.constraint.isActive = entry.wasActive }
        item.length = restoredLength
        // Restore even a detached retained constraint, without reactivating it
        // after a hierarchy change. Length may have reset this constant first.
        entry.constraint.constant = entry.originalConstant
        return sameLayout
    }

    /// Restores and releases retained layout objects before item removal.
    func release(_ item: NSStatusItem) {
        restore(item)
    }

    func restoreAll() {
        for entry in Array(entries.values) { restore(entry.item) }
    }
}
