//
//  SettingsWindowController.swift
//  Cornice
//

import AppKit
import SwiftUI

/// Owns the settings window.
///
/// The accessory app has no Dock icon or menu bar. Both the status menu
/// and reopening Cornice from Finder use this window.
@MainActor
final class SettingsWindowController: NSObject, NSWindowDelegate {

    private var window: NSWindow?
    private var lastFrame: NSRect?

    func show<Content: View>(_ content: Content) {
        if window == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 620, height: 750),
                styleMask: [.titled, .closable, .miniaturizable],
                backing: .buffered,
                defer: false)
            window.title = "Cornice"
            window.delegate = self
            // ARC owns this window until windowWillClose, including its SwiftUI tree.
            window.isReleasedWhenClosed = false
            if let lastFrame, NSScreen.screens.contains(where: { $0.visibleFrame.contains(lastFrame) }) {
                window.setFrame(lastFrame, display: false)
            } else {
                window.center()
            }
            self.window = window
        }
        window?.contentView = NSHostingView(rootView: AnyView(content))

        if NSApp.isHidden { NSApp.unhide(nil) }
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let closed = notification.object as? NSWindow, closed === window else { return }
        lastFrame = closed.frame
        window = nil
        // AppKit may keep a closed window alive. Detach the hosting view
        // after close so its observers and shortcut recorders disappear too.
        Task { @MainActor [weak self] in
            closed.contentView = nil
            // Return keyboard focus to the previous app without choosing
            // or activating a particular application or Space ourselves.
            if self?.window == nil, NSApp.isActive, NSApp.modalWindow == nil {
                NSApp.hide(nil)
            }
        }
    }
}
