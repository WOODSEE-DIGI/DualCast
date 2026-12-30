//
//  main.swift
//  DualCast Audio Sink
//
//  Standalone helper: attaches to the POSIX shared-memory ring the Switcher
//  already fills with programme-slot NDI audio, and renders it through
//  AVAudioEngine. Meld/OBS capture THIS app via ScreenCaptureKit
//  ("Application Audio"). If Apple's audio stack ever misbehaves again,
//  only this process is affected — the Switcher has no AVFoundation code.
//
//  Keep this app tiny and AppKit-only: no SwiftUI, no NDI, no relay logic.
//

import AVFoundation
import AppKit

// MARK: - Ring reader (pure C, lock-free SPSC ring)

final class RingSource {
    private var ring: UnsafeMutablePointer<DualCastAudioRingBuffer>?
    private(set) var attached = false

    /// Attach to an existing ring (does NOT create — the Switcher owns it).
    func attach() {
        guard ring == nil else { return }
        ring = DualCastAudioRingBufferOpen(false)
        attached = ring != nil
    }

    /// Drop a stale mapping (e.g. Switcher quit and unlinked the ring) so the
    /// next attach() can pick up a fresh one.
    func detach() {
        // Do NOT unlink (create=false close never unlinks); just release our map.
        if let ring { DualCastAudioRingBufferClose(ring, false) }
        ring = nil
        attached = false
    }

    /// Fill an AVAudioPCMBuffer from the ring; silence-padded on underrun.
    func fill(_ buffer: AVAudioPCMBuffer) {
        guard let ring, let data = buffer.floatChannelData?[0] else {
            buffer.frameLength = buffer.frameCapacity
            return
        }
        DualCastAudioRingBufferRead(ring, data, AVAudioFrameCount(buffer.frameCapacity))
        buffer.frameLength = AVAudioFrameCount(buffer.frameCapacity)
    }

    /// True when the Switcher has fed us audio within the last second.
    var alive: Bool {
        guard let ring else { return false }
        return DualCastAudioRingBufferAvailableFrames(ring) > 0
    }
}

// MARK: - Playback engine

@MainActor
final class Sink {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let source = RingSource()
    private var tick: Timer?
    private let chunk: AVAudioFormat = {
        AVAudioFormat(commonFormat: .pcmFormatFloat32,
                      sampleRate: 48_000, channels: 2, interleaved: true)!
    }()
    private let chunkFrames: AVAudioFrameCount = 1920   // 40 ms
    var onStatus: ((String) -> Void)?

    init() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: chunk)
        try? engine.start()
        player.play()
        source.attach()
        let t = Timer(timeInterval: 0.04, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pump() }
        }
        RunLoop.main.add(t, forMode: .common)
        tick = t
    }

    private func pump() {
        if !source.attached { source.attach() }     // Switcher may start later
        guard engine.isRunning else { return }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: chunk,
                                            frameCapacity: chunkFrames) else { return }
        source.fill(buffer)
        // 200 ms lookahead keeps playback smooth across main-thread jitter.
        player.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
        onStatus?(source.attached ? (source.alive ? "receiving" : "silent (waiting for programme audio)")
                                  : "waiting for DualCast Switcher to start")
    }

    func stop() {
        tick?.invalidate()
        player.stop()
        engine.stop()
        source.detach()
    }
}

// MARK: - Minimal window (so ScreenCaptureKit reliably lists the app and the
// user can see what's happening)

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private var label: NSTextField?
    private var sink: Sink?

    func applicationDidFinishLaunching(_ note: Notification) {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)

        let rect = NSRect(x: 0, y: 0, width: 420, height: 120)
        let window = NSWindow(contentRect: rect,
                              styleMask: [.titled, .closable],
                              backing: .buffered, defer: false)
        window.title = "DualCast Audio Sink"
        let content = NSView(frame: rect)
        let title = NSTextField(labelWithString: "Plays the Switcher's programme audio.")
        title.frame = NSRect(x: 16, y: 72, width: 388, height: 18)
        title.font = .boldSystemFont(ofSize: 13)
        let status = NSTextField(labelWithString: "starting…")
        status.frame = NSRect(x: 16, y: 44, width: 388, height: 18)
        status.font = .systemFont(ofSize: 12)
        status.textColor = .secondaryLabelColor
        let hint = NSTextField(labelWithString:
            "In Meld, add this app as an Application Audio source.")
        hint.frame = NSRect(x: 16, y: 16, width: 388, height: 18)
        hint.font = .systemFont(ofSize: 11)
        hint.textColor = .tertiaryLabelColor
        content.addSubview(title)
        content.addSubview(status)
        content.addSubview(hint)
        window.contentView = content
        window.center()
        window.makeKeyAndOrderFront(nil)
        self.window = window
        self.label = status

        let sink = Sink()
        sink.onStatus = { [weak status] text in
            status?.stringValue = "Status: \(text)"
        }
        self.sink = sink
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ s: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ note: Notification) {
        sink?.stop()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
