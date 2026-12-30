//
//  OnAirTitlebarAccessor.swift
//  DualCast Switcher
//
//  Installs a large ON AIR pill in the centre of the native title bar. The
//  pill lives in the window's title-bar view (found via the standard close
//  button) so it tracks window resizes and does not disturb traffic lights.
//

import AppKit
import SwiftUI

/// Real (non-zero-sized) backing view so SwiftUI actually creates it and it
/// receives a window. `updateNSView` alone can run before SwiftUI attaches
/// the view to a window, which silently skipped the pill installation.
final class TitlebarAccessorNSView: NSView {
    var onWindowAttached: ((NSWindow) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window { onWindowAttached?(window) }
    }
}

struct OnAirTitlebarAccessor: NSViewRepresentable {
    let onAir: Bool

    func makeNSView(context: Context) -> TitlebarAccessorNSView {
        let view = TitlebarAccessorNSView(frame: .zero)
        view.onWindowAttached = { [weak coordinator = context.coordinator] window in
            coordinator?.install(in: window)
        }
        return view
    }

    func updateNSView(_ nsView: TitlebarAccessorNSView, context: Context) {
        if let window = nsView.window {
            context.coordinator.install(in: window)
        }
        context.coordinator.setOnAir(onAir)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator {
        private weak var installedWindow: NSWindow?
        private var pill: NSHostingView<OnAirTitlePill>?

        func install(in window: NSWindow) {
            guard installedWindow !== window else { return }
            guard let container = Self.titlebarContainer(in: window) else {
                NSLog("[Switcher] ON AIR pill: title bar container not found")
                return
            }

            let host = NSHostingView(rootView: OnAirTitlePill())
            host.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(host)
            NSLayoutConstraint.activate([
                host.centerXAnchor.constraint(equalTo: container.centerXAnchor),
                host.topAnchor.constraint(equalTo: container.topAnchor, constant: 1),
                host.widthAnchor.constraint(equalToConstant: OnAirTitlePill.width),
                host.heightAnchor.constraint(equalToConstant: OnAirTitlePill.height),
            ])
            installedWindow = window
            pill = host
            // Drive visibility from the observed manager directly. SwiftUI's
            // updateNSView is not guaranteed on every state transition here.
            observeOnAir()
        }

        private func observeOnAir() {
            let onAir = withObservationTracking {
                SwitcherManager.shared.isOnAir
            } onChange: { [weak self] in
                Task { @MainActor in self?.observeOnAir() }
            }
            pill?.isHidden = !onAir
        }

        func setOnAir(_ onAir: Bool) {
            pill?.isHidden = !onAir
        }

        /// Walks up from the public close-button accessor to the widest
        /// ancestor, which is the title-bar container. Uses only public API.
        private static func titlebarContainer(in window: NSWindow) -> NSView? {
            guard let button = window.standardWindowButton(.closeButton) else { return nil }
            var candidate: NSView? = button.superview
            var best: NSView?
            while let view = candidate {
                if view === window.contentView { break }
                if view.frame.width >= window.frame.width * 0.75 { best = view }
                candidate = view.superview
            }
            return best
        }
    }
}

struct OnAirTitlePill: View {
    static let width: CGFloat = 132
    static let height: CGFloat = 26

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(.white)
                .frame(width: 7, height: 7)
            Text("ON AIR")
                .font(.system(size: 12, weight: .heavy, design: .rounded))
                .tracking(1.3)
        }
        .foregroundStyle(.white)
        .frame(width: Self.width, height: Self.height)
        .background(Capsule().fill(Color.red))
        .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
        .accessibilityLabel("On Air — streaming to one or more destinations")
    }
}
