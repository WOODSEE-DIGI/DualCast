//
//  DualCastAudioFeed.swift
//  DualCast Switcher
//
//  Feeds the active slot's interleaved Float32 stereo NDI PCM into the
//  DualCast Audio HAL driver via its 'DCfd' plug-in property. The driver reads
//  this private ring in its real-time IO thread when Meld (or any app with
//  Microphone permission) opens "DualCast Audio" as an audio input device.
//  No speaker output is involved.
//

import AudioToolbox
import CoreAudio
import Foundation

final class DualCastAudioFeed {
    private static let pluginBundleID = "com.woodseedigi.DualCastSwitcher.AudioDriver"
    // CoreAudio C four-character literals are big-endian ('DCfd' = 0x44436664),
    // unlike NDI's little-endian NDILIB_FOURCC packing.
    private static let feedSelector: AudioObjectPropertySelector = 0x44436664
    /// Driver needs >= 3904 interleaved floats (~40 ms) of lead to avoid
    /// ReadInput underruns; keep ~64 ms buffered to absorb NDI frame jitter.
    private static let chunkFrames = 512
    private static let targetBacklogFloats = 6144
    private static let maxBacklogFloats = 16384
    private static let capacityFrames = 48000 // 1 second

    private let lock = NSLock()
    private var ring = [Float](repeating: 0, count: DualCastAudioFeed.capacityFrames * 2)
    private var writeIndex = 0
    private var readIndex = 0
    /// Linear gain applied to samples entering the virtual audio device.
    private var gain: Float = UserDefaults.standard.object(forKey: "dualcast.switcher.audioGain") as? Float ?? 1.0

    func setGain(_ gain: Float) {
        let clamped = max(0, min(4, gain))
        lock.lock(); self.gain = clamped; lock.unlock()
        UserDefaults.standard.set(clamped, forKey: "dualcast.switcher.audioGain")
    }
    private var worker: Thread?
    nonisolated(unsafe) private var stopFlag = false
    nonisolated(unsafe) private var stopSemaphore = DispatchSemaphore(value: 0)
    private(set) var isRunning = false

    /// Called on the NDI audio capture thread. Enqueues interleaved stereo PCM
    /// at the incoming sample rate; never blocks on CoreAudio IPC.
    nonisolated func enqueue(_ pcm: UnsafePointer<Float>, frames: Int) {
        guard frames > 0 else { return }
        let floats = frames * 2
        lock.lock()
        let capacity = ring.count
        let available = (writeIndex - readIndex + capacity) % capacity
        let overflow = available + floats - capacity
        if overflow > 0 {
            // Drop the oldest samples rather than overwrite unread data.
            readIndex = (readIndex + overflow) % capacity
        }
        let g = gain
        for i in 0..<floats {
            ring[(writeIndex + i) % capacity] = pcm[i] * g
        }
        writeIndex = (writeIndex + floats) % capacity
        lock.unlock()
    }

    func start() -> Bool {
        guard !isRunning else { return true }
        stopFlag = false
        let thread = Thread { [weak self] in self?.run() }
        thread.name = "DualCast Audio Feed"
        thread.stackSize = 256 * 1024
        worker = thread
        thread.start()
        isRunning = true
        return true
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        stopFlag = true
        _ = stopSemaphore.wait(timeout: .now() + 2.0)
        worker = nil
        lock.lock()
        writeIndex = 0
        readIndex = 0
        lock.unlock()
    }

    private nonisolated func run() {
        defer { stopSemaphore.signal() }
        guard var pluginID = resolvePluginObject() else {
            NSLog("[Switcher] DualCast Audio driver plug-in not found — cannot feed input device")
            return
        }
        var address = AudioObjectPropertyAddress(
            mSelector: Self.feedSelector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pushedCalls = 0
        let chunk = Self.chunkFrames
        let interval = Double(chunk) / Double(DUALCAST_AUDIO_SAMPLE_RATE)
        var nextTick = Date().addingTimeInterval(interval)

        let chunkFloats = chunk * 2
        var pcm = [Float](repeating: 0, count: chunkFloats)
        var lastPcm = [Float](repeating: 0, count: chunkFloats)
        var concealTicks = 0
        var hasAudio = false

        while !stopFlag {
            lock.lock()
            let capacity = ring.count
            var available = (writeIndex - readIndex + capacity) % capacity
            if available > Self.maxBacklogFloats {
                readIndex = (readIndex + available - Self.targetBacklogFloats) % capacity
                available = Self.targetBacklogFloats
            }
            // On a brief NDI shortage, hold the previous 10.7 ms chunk for at
            // most two ticks (packet-loss concealment) instead of inserting a
            // hard silence gap; longer outages stay silent rather than looping.
            let shouldPush = available >= chunkFloats
            var useConcealment = false
            if shouldPush {
                for i in 0..<chunkFloats {
                    pcm[i] = ring[(readIndex + i) % capacity]
                }
                readIndex = (readIndex + chunkFloats) % capacity
                lastPcm = pcm
                hasAudio = true
                concealTicks = 0
            } else if hasAudio, concealTicks < 2 {
                pcm = lastPcm
                useConcealment = true
                concealTicks += 1
            }
            lock.unlock()

            if shouldPush || useConcealment {
                let cfData = CFDataCreate(kCFAllocatorDefault,
                                          UnsafeRawPointer(pcm).assumingMemoryBound(to: UInt8.self),
                                          chunkFloats * MemoryLayout<Float>.size)
                if let cfData {
                    var dataRef: CFPropertyList = cfData
                    var status = AudioObjectSetPropertyData(
                        pluginID, &address, 0, nil,
                        UInt32(MemoryLayout<CFPropertyList>.size), &dataRef
                    )
                    if status != noErr {
                        // coreaudiod restart recreates the plug-in object ID;
                        // re-resolve and retry so the feed recovers automatically.
                        if let fresh = resolvePluginObject() {
                            pluginID = fresh
                            status = AudioObjectSetPropertyData(
                                pluginID, &address, 0, nil,
                                UInt32(MemoryLayout<CFPropertyList>.size), &dataRef
                            )
                        }
                    }
                    if status == noErr { pushedCalls += 1 }
                }
            }

            nextTick = nextTick.addingTimeInterval(interval)
            let delay = nextTick.timeIntervalSinceNow
            if delay > 0 {
                Thread.sleep(forTimeInterval: delay)
            } else if delay < -0.05 {
                // Resync after a long stall instead of bursting to catch up.
                nextTick = Date().addingTimeInterval(interval)
            }
        }
        NSLog("[Switcher] DualCast Audio feed stopped (%d pushes)", pushedCalls)
    }

    private nonisolated func resolvePluginObject() -> AudioObjectID? {
        let bundleID = Self.pluginBundleID as CFString
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateBundleIDToPlugIn,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var pluginID = AudioObjectID(0)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafePointer(to: bundleID) { qualifier in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject), &address,
                UInt32(MemoryLayout<CFString>.size), qualifier, &size, &pluginID
            )
        }
        guard status == noErr, pluginID != kAudioObjectUnknown else {
            NSLog("[Switcher] plug-in lookup failed: %d id=%u", status, pluginID)
            return nil
        }
        NSLog("[Switcher] DualCast Audio plug-in resolved: %u", pluginID)
        return pluginID
    }
}
