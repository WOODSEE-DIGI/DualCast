//
//  SwitcherAppDelegate.swift
//  DualCast Switcher
//
//  Menu-bar status item so relay state is visible on every display,
//  independent of which window is frontmost. Mirrors the same observable
//  state the SwiftUI UI uses, so there is a single source of truth.
//

import AppKit
import Observation
import SwiftUI

@MainActor
final class SwitcherAppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem?
    private var statusMenuItem: NSMenuItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = Self.image(forActive: false)
        item.button?.target = self
        item.button?.action = #selector(showApp)
        item.menu = makeMenu()
        statusItem = item
        apply(isRunning: relayStatus())
        observeRelay()
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()

        let status = NSMenuItem(title: "Relay Stopped", action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        statusMenuItem = status

        menu.addItem(.separator())

        let show = NSMenuItem(title: "Show DualCast Switcher", action: #selector(showApp), keyEquivalent: "")
        show.target = self
        menu.addItem(show)
        menu.addItem(NSMenuItem(
            title: "Quit DualCast Switcher",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        ))
        return menu
    }

    // MARK: - State mirroring

    private func relayStatus() -> Bool {
        SwitcherManager.shared.isRunning
    }

    private func observeRelay() {
        withObservationTracking {
            apply(isRunning: relayStatus())
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeRelay() }
        }
    }

    private func apply(isRunning: Bool) {
        guard let item = statusItem else { return }
        item.button?.image = Self.image(forActive: isRunning)
        item.button?.contentTintColor = isRunning ? .systemGreen : nil
        item.button?.toolTip = isRunning
            ? "DualCast Switcher — Relaying active slot"
            : "DualCast Switcher — Relay stopped"
        statusMenuItem?.title = isRunning ? "Relay Active" : "Relay Stopped"
    }

    // MARK: - Icons

    /// "broadcast" is not an SF symbol on macOS 14+, so it silently produced
    /// a nil image and an invisible status item. These names are valid.
    private static func image(forActive active: Bool) -> NSImage? {
        let name = active ? "antenna.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash"
        return NSImage(systemSymbolName: name, accessibilityDescription: "DualCast Switcher")
    }

    // MARK: - Actions

    @objc private func showApp() {
        NSApp.activate(ignoringOtherApps: true)
        for window in NSApp.windows where !window.isVisible {
            window.makeKeyAndOrderFront(nil)
        }
    }
}
