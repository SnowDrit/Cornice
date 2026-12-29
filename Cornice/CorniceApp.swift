//
//  CorniceApp.swift
//  Cornice
//

import AppKit

/// The status items live in AppDelegate. Load the SwiftUI settings hierarchy
/// only when a user opens the single window owned by SettingsWindowController.
@main
@MainActor
enum CorniceApp {
    static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}
