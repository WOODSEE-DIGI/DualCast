//
//  AudioMonitor.swift
//  DualCast Switcher
//
//  Optional local headphone monitoring. Reads the DualCast Audio (Virtual)
//  HAL input device and plays it directly to the default output device, with
//  no Meld in the path. OFF by default; never touches system volume/mute and
//  never feeds audio back into Meld or the NDI output.
//

import AudioToolbox
import Foundation

final class AudioMonitor {
    private static let sampleRate: Float64 = 48000
    private static let channels: UInt32 = 2
    private static let bytesPerFrame: UInt32 = 8
    private nonisolated(unsafe) static let inputDeviceUID = "com.woodseedigi.DualCastAudioDevice" as CFString
    private static let ringCapacityFrames = 9600 // 200 ms

    private let lock = NSLock()
    private var ring = [Float](repeating: 0, count: AudioMonitor.ringCapacityFrames * 2)
    private var writeIndex = 0
    private var readIndex = 0
    private var lastFrame: (Float, Float) = (0, 0)
    private var inputQueue: AudioQueueRef?
    private var outputQueue: AudioQueueRef?
    private(set) var isRunning = false

    private func enqueue(_ pcm: UnsafePointer<Float>, frames: Int) {
        guard frames > 0 else { return }
        let floats = frames * 2
        lock.lock()
        let capacity = ring.count
        let available = (writeIndex - readIndex + capacity) % capacity
        if available + floats > capacity {
            let drop = available + floats - capacity
            let fade = 64
            if drop > fade {
                // Crossfade the last dropped sample into the first kept one.
                let tail = (readIndex + drop - 1) % capacity
                let tailL = ring[tail & ~1]
                let tailR = ring[tail | 1]
                let head = (readIndex + drop) % capacity
                for i in 0..<fade {
                    let a = Float(i) / Float(fade)
                    ring[(head + i * 2) % capacity] =
                        tailL * (1 - a) + ring[(head + i * 2) % capacity] * a
                    ring[(head + i * 2 + 1) % capacity] =
                        tailR * (1 - a) + ring[(head + i * 2 + 1) % capacity] * a
                }
            }
            readIndex = (readIndex + drop) % capacity
        }
        for i in 0..<floats {
            ring[(writeIndex + i) % capacity] = pcm[i]
        }
        writeIndex = (writeIndex + floats) % capacity
        lock.unlock()
    }

    private func read(into out: UnsafeMutablePointer<Float>, frames: Int) {
        let wanted = frames * 2
        lock.lock()
        let capacity = ring.count
        let available = (writeIndex - readIndex + capacity) % capacity
        let take = min(wanted, available)
        for i in 0..<take {
            out[i] = ring[(readIndex + i) % capacity]
        }
        readIndex = (readIndex + take) % capacity
        let fadeOutLast: (Float, Float)
        if take >= 2 {
            lastFrame = (out[take - 2], out[take - 1])
        }
        fadeOutLast = lastFrame
        lock.unlock()
        if take < wanted {
            // Hold the last sample and fade smoothly to silence instead of a
            // hard zero fill, which causes an audible click on every underrun.
            let fadeFrames = min((wanted - take) / 2, 128)
            for f in 0..<fadeFrames {
                let a = 1 - Float(f) / Float(fadeFrames)
                out[take + f * 2] = fadeOutLast.0 * a
                out[take + f * 2 + 1] = fadeOutLast.1 * a
            }
            let start = take + fadeFrames * 2
            if start < wanted {
                memset(out.advanced(by: start), 0, (wanted - start) * MemoryLayout<Float>.size)
            }
        }
    }

    func start() -> Bool {
        guard !isRunning else { return true }
        lock.lock()
        writeIndex = 0
        readIndex = 0
        lastFrame = (0, 0)
        lock.unlock()
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Self.sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: Self.bytesPerFrame,
            mFramesPerPacket: 1,
            mBytesPerFrame: Self.bytesPerFrame,
            mChannelsPerFrame: Self.channels,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let ctx = Unmanaged.passUnretained(self).toOpaque()

        let inputCallback: AudioQueueInputCallback = { userData, queue, buffer, _, _, _ in
            guard let userData else { return }
            let monitor = Unmanaged<AudioMonitor>.fromOpaque(userData).takeUnretainedValue()
            let frames = Int(buffer.pointee.mAudioDataByteSize) / Int(AudioMonitor.bytesPerFrame)
            let data = buffer.pointee.mAudioData
            monitor.enqueue(data.assumingMemoryBound(to: Float.self), frames: frames)
            AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
        }
        let outputCallback: AudioQueueOutputCallback = { userData, queue, buffer in
            guard let userData else { return }
            let monitor = Unmanaged<AudioMonitor>.fromOpaque(userData).takeUnretainedValue()
            let frames = Int(buffer.pointee.mAudioDataBytesCapacity) / Int(AudioMonitor.bytesPerFrame)
            let data = buffer.pointee.mAudioData
            monitor.read(into: data.assumingMemoryBound(to: Float.self), frames: frames)
            buffer.pointee.mAudioDataByteSize = UInt32(frames) * AudioMonitor.bytesPerFrame
            AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
        }

        var input: AudioQueueRef?
        guard AudioQueueNewInput(&asbd, inputCallback, ctx, nil, nil, 0, &input) == noErr,
              let inQueue = input else {
            NSLog("[Switcher] AudioMonitor: AudioQueueNewInput failed")
            return false
        }
        var uid = Self.inputDeviceUID
        let devStatus = AudioQueueSetProperty(
            inQueue, kAudioQueueProperty_CurrentDevice, &uid,
            UInt32(MemoryLayout<CFString>.size)
        )
        guard devStatus == noErr else {
            NSLog("[Switcher] AudioMonitor: could not select DualCast Audio device (%d)", devStatus)
            AudioQueueDispose(inQueue, true)
            return false
        }
        for _ in 0..<3 {
            var buffer: AudioQueueBufferRef?
            // Small input buffers (~10.7 ms) match the HAL driver's IO cadence;
            // 4096-frame buffers arrived in 85 ms bursts and starved the ring.
            guard AudioQueueAllocateBuffer(inQueue, 512 * Self.bytesPerFrame, &buffer) == noErr,
                  let b = buffer else { continue }
            AudioQueueEnqueueBuffer(inQueue, b, 0, nil)
        }

        var output: AudioQueueRef?
        guard AudioQueueNewOutput(&asbd, outputCallback, ctx, nil, nil, 0, &output) == noErr,
              let outQueue = output else {
            NSLog("[Switcher] AudioMonitor: AudioQueueNewOutput failed")
            AudioQueueDispose(inQueue, true)
            return false
        }
        for _ in 0..<3 {
            var buffer: AudioQueueBufferRef?
            guard AudioQueueAllocateBuffer(outQueue, 1024 * Self.bytesPerFrame, &buffer) == noErr,
                  let b = buffer else { continue }
            b.pointee.mAudioDataByteSize = b.pointee.mAudioDataBytesCapacity
            AudioQueueEnqueueBuffer(outQueue, b, 0, nil)
        }

        guard AudioQueueStart(inQueue, nil) == noErr,
              AudioQueueStart(outQueue, nil) == noErr else {
            NSLog("[Switcher] AudioMonitor: AudioQueueStart failed")
            AudioQueueDispose(inQueue, true)
            AudioQueueDispose(outQueue, true)
            return false
        }
        inputQueue = inQueue
        outputQueue = outQueue
        isRunning = true
        NSLog("[Switcher] AudioMonitor started")
        return true
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        if let inQueue = inputQueue {
            AudioQueueStop(inQueue, true)
            AudioQueueDispose(inQueue, true)
            inputQueue = nil
        }
        if let outQueue = outputQueue {
            AudioQueueStop(outQueue, true)
            AudioQueueDispose(outQueue, true)
            outputQueue = nil
        }
        lock.lock()
        writeIndex = 0
        readIndex = 0
        lock.unlock()
        NSLog("[Switcher] AudioMonitor stopped")
    }
}
