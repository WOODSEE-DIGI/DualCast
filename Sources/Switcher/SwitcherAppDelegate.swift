//
//  SwitcherAppDelegate.swift
//  DualCast Switcher
//
//  Menu-bar status item so the ON AIR state is visible on every display,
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
    private var stopAllMenuItem: NSMenuItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = Self.image(forOnAir: false)
        item.button?.target = self
        item.button?.action = #selector(showApp)
        item.menu = makeMenu()
        statusItem = item
        apply(status: onAirStatus())
        observeOnAir()
    }

    private func makeMenu() -> NSMenu {
        let menu = NSMenu()

        let status = NSMenuItem(title: "Off Air", action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        statusMenuItem = status

        menu.addItem(.separator())

        let stopAll = NSMenuItem(title: "Stop All Streams", action: #selector(stopAllStreams), keyEquivalent: "")
        stopAll.target = self
        stopAll.isEnabled = false
        menu.addItem(stopAll)
        stopAllMenuItem = stopAll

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

    private func onAirStatus() -> (isOnAir: Bool, names: [String]) {
        (SwitcherManager.shared.isOnAir, SwitcherManager.shared.onAirDestinationNames)
    }

    private func observeOnAir() {
        withObservationTracking {
            apply(status: onAirStatus())
        } onChange: { [weak self] in
            Task { @MainActor in self?.observeOnAir() }
        }
    }

    private func apply(status: (isOnAir: Bool, names: [String])) {
        guard let item = statusItem else { return }
        let names = status.names.isEmpty ? "none" : status.names.joined(separator: ", ")

        item.button?.image = Self.image(forOnAir: status.isOnAir)

        if status.isOnAir {
            item.button?.contentTintColor = .systemRed
            item.button?.toolTip = "DualCast Switcher — ON AIR (\(names))"
            statusMenuItem?.title = "ON AIR — \(names)"
            statusMenuItem?.attributedTitle = NSAttributedString(
                string: "ON AIR — \(names)",
                attributes: [.foregroundColor: NSColor.systemRed, .font: NSFont.boldSystemFont(ofSize: 13)]
            )
            stopAllMenuItem?.isEnabled = true
        } else {
            item.button?.contentTintColor = nil
            item.button?.toolTip = "DualCast Switcher — Off Air"
            statusMenuItem?.attributedTitle = nil
            statusMenuItem?.title = "Off Air"
            stopAllMenuItem?.isEnabled = false
        }
    }

    // MARK: - Icons

    /// "broadcast" is not an SF symbol on macOS 14+, so it silently produced
    /// a nil image and an invisible status item. These names are valid.
    private static func image(forOnAir onAir: Bool) -> NSImage? {
        let name = onAir ? "record.circle.fill" : "antenna.radiowaves.left.and.right"
        return NSImage(systemSymbolName: name, accessibilityDescription: "DualCast Switcher")
    }

    // MARK: - Actions

    @objc private func stopAllStreams() {
        Task { await SwitcherManager.shared.streaming.stopAll() }
    }

    @objc private func showApp() {
        NSApp.activate(ignoringOtherApps: true)
        for window in NSApp.windows where !window.isVisible {
            window.makeKeyAndOrderFront(nil)
        }
    }
}
