//
//  SwitcherManager.swift
//  DualCast Switcher
//
//  Main-actor state owner: discovery, slot assignments, relay engine
//  lifecycle, hotkey bindings, and automatic reconnect when an assigned
//  source disappears and returns.
//

import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Observation

@MainActor @Observable
final class SwitcherManager {
    // MARK: - Persisted configuration

    private enum DefaultsKey {
        static let slotA = "switcher.slotA"
        static let slotB = "switcher.slotB"
        static let outputName = "switcher.outputName"
        static let appAudio = "switcher.appAudio"
    }

    var slotSourceNames: [String] {
        didSet {
            UserDefaults.standard.set(slotSourceNames[0], forKey: DefaultsKey.slotA)
            UserDefaults.standard.set(slotSourceNames[1], forKey: DefaultsKey.slotB)
            syncCameraExtensionAssignments()
        }
    }

    /// Writes the current slot assignments into the shared App Group so the
    /// camera extension can discover and receive the matching NDI sources.
    private func syncCameraExtensionAssignments() {
        guard let shared = UserDefaults(suiteName: "group.com.woodseedigi.DualCast") else { return }
        shared.set(slotSourceNames[0], forKey: "dualcast.camera.source.1")
        shared.set(slotSourceNames[1], forKey: "dualcast.camera.source.2")
    }

    var outputName: String {
        didSet { UserDefaults.standard.set(outputName, forKey: DefaultsKey.outputName) }
    }

    // MARK: - Published state

    private(set) var discoveredSources: [NDISourceInfo] = []
    private(set) var isRunning = false
    private(set) var activeSlot = 0
    private(set) var previews: [Int: CGImage] = [:]
    private(set) var slotStats: [Int: RelayEngine.SlotStats] = [:]
    private(set) var slotStatuses: [Int: NDIReceiver.Status] = [:]
    private(set) var outputReceivers = 0
    private(set) var outputOnProgram = false
    private(set) var outputOnPreview = false
    private(set) var slotAudioAlive: [Int: Bool] = [:]
    private(set) var ndiAvailable = false
    private(set) var ndiVersion = ""
    private(set) var syphonEnabled = false
    private(set) var syphonHasClients = 0
    var errorMessage: String?

    /// Multi-destination RTMP streaming fed from the active programme slot.
    let streaming = StreamingManager()

    /// Shared so the app delegate's menu-bar status item can observe the same
    /// state the SwiftUI UI renders.
    static let shared = SwitcherManager()

    /// True only while at least one RTMP destination is actually publishing.
    /// NDI relay/tally state must not report "on air" on its own.
    var isOnAir: Bool {
        streaming.destinations.contains { $0.isLive }
    }

    /// Names of the destinations currently publishing, for the menu-bar tooltip.
    var onAirDestinationNames: [String] {
        streaming.destinations.filter(\.isLive).map(\.name)
    }

    // MARK: - Internals

    private let finder = NDIFinder()
    private let hotkeys = GlobalHotKey()
    private let cameraBridge = CameraVideoBridge()
    // Feature removed (see appAudioEnabled): never constructed, so
    // AVFoundation/AudioToolbox never enter the process.

    /// Crash-bisect switches. The app is sandboxed, so `defaults write` from
    /// Terminal lands in the wrong plist — read env vars instead (launch the
    /// binary directly):
    ///   DUALCAST_BRIDGE_OFF=1 \
    ///     /Applications/DualCastSwitcher.app/Contents/MacOS/DualCastSwitcher
    private static func debugFlag(key: String, env: String) -> Bool {
        if let v = ProcessInfo.processInfo.environment[env], !v.isEmpty, v != "0" {
            return true
        }
        return UserDefaults.standard.bool(forKey: key)
    }
    private let debugBridgeDisabled =
        debugFlag(key: "debug.bridgeDisabled", env: "DUALCAST_BRIDGE_OFF")

    /// REMOVED FEATURE (2026-12-30): the in-app AVAudioEngine "App Audio
    /// Source". Its AudioToolbox threads were present in every crash of the
    /// Switcher this session, and the pre-session app (no audio engine) never
    /// crashed. Meld/OBS gets audio via the "DualCast Audio" HAL driver
    /// device instead (the ring buffer + handleActiveAudioFrame path below,
    /// which uses no AVFoundation). This property now reports false always.
    var appAudioEnabled: Bool {
        get { false }
        set {
            if newValue {
                errorMessage = "App Audio was removed — it caused the crashes. Use the “DualCast Audio” device under Virtual Audio instead."
            }
        }
    }
    private var engine: RelayEngine?
    private var finderStarted = false
    // Shared between the main thread (open/close/start) and the NDI audio
    // capture thread (handleActiveAudioFrame). The capture thread resizing
    // the Swift array while main touched the same storage was a heap
    // data race that crashed the main thread later in SwiftUI hit-testing.
    private let audioStateLock = NSLock()
    @ObservationIgnored nonisolated(unsafe) private var diagAudioCount = 0  // diagnostic only, races harmless
    nonisolated(unsafe) private var audioRingBuffer: UnsafeMutablePointer<DualCastAudioRingBuffer>?
    nonisolated(unsafe) private var audioConvertBuffer: [Float] = []
    private var statusPollTask: Task<Void, Never>?
    private var reconnectTasks: [Int: Task<Void, Never>] = [:]
    /// Set by bootstrap when both slots are assigned: keeps retrying start()
    /// as discovery results arrive (sources can take a few seconds to appear).
    private var autoStartWanted = false

    /// Hotkey labels shown in the UI (and mirrored in Stream Deck setup).
    static let hotkeyLabels = ["⌃⌥⌘1", "⌃⌥⌘2"]
    static let toggleHotkeyLabel = "⌃⌥⌘3"

    init() {
        let defaults = UserDefaults.standard
        slotSourceNames = [
            defaults.string(forKey: DefaultsKey.slotA) ?? "",
            defaults.string(forKey: DefaultsKey.slotB) ?? ""
        ]
        outputName = defaults.string(forKey: DefaultsKey.outputName) ?? "DualCast Active Display"
        // appAudio feature removed — nothing to restore; ring buffer serves
        // the DualCast Audio HAL driver only.
        syncCameraExtensionAssignments()
        registerHotkeys()
    }

    // MARK: - Bootstrap

    func bootstrap() async {
        ndiAvailable = NDILibrary.isAvailable
        ndiVersion = NDILibrary.version
        guard ndiAvailable else {
            errorMessage = "libndi is not available on this Mac."
            return
        }

        if !finderStarted {
            finderStarted = true
            finder.onSourcesChanged = { [weak self] sources in
                self?.handleSourcesChanged(sources)
            }
            finder.start()
        }

        // Auto-start when at least one slot has an assignment; discovery may
        // not have found the source yet, so retry on each source-list change.
        if !isRunning, hasAssignedSource {
            autoStartWanted = true
            await start()
        }
    }

    /// The Switcher is also used with a single OBS NDI feed, so one assigned
    /// slot is enough. Unassigned or temporarily missing slots are skipped and
    /// picked up later by `attemptReconnect` when their source appears.
    var hasAssignedSource: Bool {
        slotSourceNames.contains { !$0.isEmpty }
    }

    private var assignedSlotCount: Int {
        slotSourceNames.filter { !$0.isEmpty }.count
    }

    // MARK: - Engine lifecycle

    func start() async {
        guard !isRunning else { return }
        guard hasAssignedSource else {
            errorMessage = "Assign a source to at least one slot first."
            return
        }

        var slots: [Int: NDISourceInfo] = [:]
        for slot in 0..<RelayEngine.slotCount {
            let wanted = slotSourceNames[slot]
            guard !wanted.isEmpty,
                  let match = discoveredSources.first(where: { $0.name == wanted }) else { continue }
            slots[slot] = match
        }
        guard !slots.isEmpty else {
            errorMessage = "None of the assigned NDI sources are available yet."
            return
        }

        let engine = RelayEngine()
        wireEngineCallbacks(engine)

        do {
            try engine.start(outputName: outputName, slots: slots)
            // Slot A is the default programme slot; if only Slot B resolved,
            // make B the active feed so frames actually reach NDI and RTMP.
            if slots[0] == nil, slots[1] != nil {
                engine.setActiveSlot(1)
            }
            self.engine = engine
            openAudioRingBuffer()
            if !debugBridgeDisabled { cameraBridge.start() }
            isRunning = true
            autoStartWanted = false
            errorMessage = nil
            startStatusPolling()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func stop() async {
        autoStartWanted = false
        statusPollTask?.cancel()
        statusPollTask = nil
        reconnectTasks.values.forEach { $0.cancel() }
        reconnectTasks.removeAll()

        if let engine {
            await engine.stop()
        }
        engine = nil
        cameraBridge.stop()
        closeAudioRingBuffer()
        isRunning = false
        outputReceivers = 0
        outputOnProgram = false
        outputOnPreview = false
        slotStatuses = [:]
    }

    // MARK: - Switching

    func selectSlot(_ slot: Int) {
        guard !slotSourceNames[slot].isEmpty else { return }
        engine?.setActiveSlot(slot)
    }

    func toggleSlot() {
        // Switching to an unassigned slot would silently kill the programme
        // feed. With one assigned slot there is nothing to toggle to.
        guard assignedSlotCount > 1 else { return }
        engine?.toggleSlot()
    }

    func toggleSyphon() {
        syphonEnabled.toggle()
        engine?.setSyphonEnabled(syphonEnabled)
        if syphonEnabled {
            startSyphonStatusPolling()
        } else {
            syphonHasClients = 0
        }
    }

    private func startSyphonStatusPolling() {
        Task { [weak self] in
            while let self, self.syphonEnabled, let engine = self.engine {
                self.syphonHasClients = engine.syphonHasClients ? 1 : 0
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    // MARK: - Engine callbacks

    private func wireEngineCallbacks(_ engine: RelayEngine) {
        engine.onActiveSlotChanged = { [weak self] slot in
            self?.activeSlot = slot
        }
        engine.onPreview = { [weak self] slot, image in
            self?.previews[slot] = image
        }
        engine.onSlotStats = { [weak self] slot, stats in
            self?.slotStats[slot] = stats
        }
        engine.onReceiverStatus = { [weak self] slot, status in
            self?.handleReceiverStatus(slot: slot, status: status)
        }
        engine.onActiveAudioFrame = { [weak self] frame in
            guard let self else { return }
            self.handleActiveAudioFrame(frame)
            self.streaming.publish(audio: frame)
        }
        engine.onActiveVideoFrame = { [weak self] frame in
            self?.streaming.publish(video: frame)
        }
        // Both slots feed the camera extension rings so Meld gets an
        // independent webcam per slot, not just the programme output.
        engine.onSlotVideoFrame = { [weak self] slot, frame in
            guard let self, !self.debugBridgeDisabled else { return }
            self.cameraBridge.publish(slot: slot, frame: frame)
        }
    }

    private func handleReceiverStatus(slot: Int, status: NDIReceiver.Status) {
        slotStatuses[slot] = status
        guard isRunning, case .failed = status else { return }
        scheduleReconnect(for: slot)
    }

    // MARK: - Virtual audio driver ring buffer

    private func openAudioRingBuffer() {
        audioStateLock.withLock {
            guard audioRingBuffer == nil else { return }
            audioRingBuffer = DualCastAudioRingBufferOpen(true)
            if audioRingBuffer == nil {
                NSLog("[Switcher] Failed to open audio ring buffer")
            } else {
                NSLog("[Switcher] Audio ring buffer opened")
            }
        }
    }

    private func closeAudioRingBuffer() {
        audioStateLock.withLock {
            guard let buffer = audioRingBuffer else { return }
            DualCastAudioRingBufferClose(buffer, true)
            audioRingBuffer = nil
            audioConvertBuffer.removeAll()
            NSLog("[Switcher] audio ring buffer closed")
        }
    }

    /// Runs on the NDI audio capture thread (RelayEngine.forwardAudio). Every
    /// field it touches is @MainActor-owned, so the whole body executes under
    /// `audioStateLock` and is marked nonisolated to say so honestly.
    nonisolated private func handleActiveAudioFrame(_ frame: UnsafePointer<NDIlib_audio_frame_v3_t>) {
        // TEMP DIAGNOSTIC (one line per 150 calls ≈ every 5 s of audio):
        // proves whether NDI audio arrives and in what format.
        if diagAudioCount % 150 == 0 {
            diagAudioCount += 1
            let f = frame.pointee
            NSLog("[Switcher][AUDIODIAG] rate=%d ch=%d samples=%d fourCC=%.4s ring=%d",
                  f.sample_rate, f.no_channels, f.no_samples,
                  withUnsafeBytes(of: f.FourCC) { $0.baseAddress!.assumingMemoryBound(to: CChar.self) },
                  audioStateLock.withLock { audioRingBuffer != nil } ? 1 : 0)
        } else {
            diagAudioCount += 1
        }

        audioStateLock.withLock {
            guard let ringBuffer = audioRingBuffer else { return }

            // 'FLTP' FourCC used by NDI for planar 32-bit float audio.
            let fourCC_FLTP = UInt32(Character("F").asciiValue!) |
                              (UInt32(Character("L").asciiValue!) << 8) |
                              (UInt32(Character("T").asciiValue!) << 16) |
                              (UInt32(Character("P").asciiValue!) << 24)

            let sampleRate = Int(frame.pointee.sample_rate)
            let channels = Int(frame.pointee.no_channels)
            let samples = Int(frame.pointee.no_samples)
            let fourCC = frame.pointee.FourCC

            guard sampleRate == DUALCAST_AUDIO_SAMPLE_RATE,
                  channels == DUALCAST_AUDIO_CHANNELS,
                  samples > 0,
                  fourCC == fourCC_FLTP else {
                return
            }

            // NDI FLTP is planar: all channels in one buffer, separated by channel_stride_in_bytes.
            guard let base = frame.pointee.p_data else { return }
            let stride = Int(frame.pointee.channel_stride_in_bytes)
            let needed = samples * channels
            if audioConvertBuffer.count < needed {
                audioConvertBuffer = [Float](repeating: 0, count: needed)
            }

            for ch in 0..<channels {
                let channelBase = base.advanced(by: ch * stride)
                channelBase.withMemoryRebound(to: Float.self, capacity: samples) { ptr in
                    for i in 0..<samples {
                        audioConvertBuffer[i * channels + ch] = ptr[i]
                    }
                }
            }

            audioConvertBuffer.withUnsafeBufferPointer { buffer in
                guard let baseAddress = buffer.baseAddress else { return }
                _ = DualCastAudioRingBufferWrite(ringBuffer, baseAddress, UInt32(samples))
            }
        }
    }

    // MARK: - Reconnect

    /// After a failure (or when discovery sees a vanished source return),
    /// reconnect that slot if it's still wanted.
    private func scheduleReconnect(for slot: Int, delay: Duration = .seconds(3)) {
        guard reconnectTasks[slot] == nil else { return }
        reconnectTasks[slot] = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.reconnectTasks[slot] = nil
            self.attemptReconnect(for: slot)
        }
    }

    private func attemptReconnect(for slot: Int) {
        guard isRunning, let engine else { return }
        let wanted = slotSourceNames[slot]
        guard !wanted.isEmpty,
              let match = discoveredSources.first(where: { $0.name == wanted }) else { return }
        // Skip if the slot is already healthy.
        if case .receiving = slotStatuses[slot] { return }
        engine.attach(slot: slot, source: match)
    }

    // MARK: - Discovery

    private func handleSourcesChanged(_ sources: [NDISourceInfo]) {
        discoveredSources = sources
        if !isRunning {
            if autoStartWanted {
                Task { await start() }
            }
            return
        }
        // If a wanted source (re)appeared and its slot is unhealthy, reconnect.
        for slot in 0..<RelayEngine.slotCount {
            attemptReconnect(for: slot)
        }
    }

    // MARK: - Output status polling

    private func startStatusPolling() {
        statusPollTask?.cancel()
        statusPollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let engine = self.engine else { return }
                let status = await Task.detached {
                    (
                        engine.outputConnectionCount,
                        engine.outputTally,
                        engine.audioAlive(for: 0),
                        engine.audioAlive(for: 1)
                    )
                }.value
                self.outputReceivers = status.0
                self.outputOnProgram = status.1.onProgram
                self.outputOnPreview = status.1.onPreview
                self.slotAudioAlive[0] = status.2
                self.slotAudioAlive[1] = status.3
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    // MARK: - Hotkeys

    private func registerHotkeys() {
        // ⌃⌥⌘1 → slot A, ⌃⌥⌘2 → slot B, ⌃⌥⌘3 → toggle.
        // Stream Deck setup: two "Hotkey" actions with these same keystrokes.
        hotkeys.register(GlobalHotKey.Binding(
            id: 1,
            keyCode: UInt32(kVK_ANSI_1),
            modifiers: GlobalHotKey.switcherModifiers
        ) { [weak self] in
            self?.selectSlot(0)
        })
        hotkeys.register(GlobalHotKey.Binding(
            id: 2,
            keyCode: UInt32(kVK_ANSI_2),
            modifiers: GlobalHotKey.switcherModifiers
        ) { [weak self] in
            self?.selectSlot(1)
        })
        hotkeys.register(GlobalHotKey.Binding(
            id: 3,
            keyCode: UInt32(kVK_ANSI_3),
            modifiers: GlobalHotKey.switcherModifiers
        ) { [weak self] in
            self?.toggleSlot()
        })
    }
}
