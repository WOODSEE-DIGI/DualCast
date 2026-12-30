//
//  NDISampleBufferConverter.swift
//  DualCast Switcher
//
//  Converts the NDI frames delivered by RelayEngine into CMSampleBuffers
//  suitable for HaishinKit's VideoToolbox/AAC encoders. The NDI frame pointer
//  is only valid inside the receiver callback, so every copy happens here,
//  synchronously, before the receiver frees the frame.
//

import CoreMedia
import CoreVideo
import Foundation

final class NDISampleBufferConverter: @unchecked Sendable {
    private var pixelBufferPool: CVPixelBufferPool?
    private var poolSize = CGSize.zero
    private let lock = NSLock()
    private var audioBytes: [Float] = []

    /// The pixel-buffer copy below assumes 4 bytes per pixel in BGRA order.
    /// Other NDI formats (UYVY, P216, ...) must be rejected rather than
    /// silently producing a corrupt or blank programme feed.
    private static let bgraFourCC: UInt32 =
        UInt32(Character("B").asciiValue!) |
        (UInt32(Character("G").asciiValue!) << 8) |
        (UInt32(Character("R").asciiValue!) << 16) |
        (UInt32(Character("A").asciiValue!) << 24)

    /// DistroAV (OBS) publishes BGRX — same 4-byte layout as BGRA but with an
    /// undefined X byte. Accept it and force alpha to opaque during the copy.
    private static let bgrxFourCC: UInt32 =
        UInt32(Character("B").asciiValue!) |
        (UInt32(Character("G").asciiValue!) << 8) |
        (UInt32(Character("R").asciiValue!) << 16) |
        (UInt32(Character("X").asciiValue!) << 24)

    private var warnedVideoFourCCs: Set<UInt32> = []
    private var loggedVideoFormat = false
    private var cachedVideoFormat: CMFormatDescription?
    private var cachedVideoSize = CGSize.zero
    private var cachedAudioFormat: CMFormatDescription?
    private var cachedAudioSampleRate: Int32 = 0
    private var cachedAudioChannels: Int = 0

    /// NDI timestamps are 100 ns ticks since the Unix epoch. Convert them to
    /// a CMTime with the correct timescale and rebase to zero, otherwise the
    /// encoder emits timestamps 10x too fast and players stall/buffer.
    private let timestampLock = NSLock()
    private var firstTimestamp: Int64?

    private func relativeTime(from raw: Int64) -> CMTime {
        timestampLock.lock()
        defer { timestampLock.unlock() }
        if firstTimestamp == nil { firstTimestamp = raw }
        return CMTime(
            value: max(0, raw - (firstTimestamp ?? raw)),
            timescale: 10_000_000
        )
    }

    // MARK: - Video

    func videoSample(from frame: UnsafePointer<NDIlib_video_frame_v2_t>) -> CMSampleBuffer? {
        let width = Int(ndilib_video_width(frame))
        let height = Int(ndilib_video_height(frame))
        guard width > 0, height > 0,
              let source = ndilib_video_data(frame) else { return nil }

        let fourCC = frame.pointee.FourCC
        guard fourCC == Self.bgraFourCC || fourCC == Self.bgrxFourCC else {
            let firstWarning = lock.withLock { warnedVideoFourCCs.insert(fourCC).inserted }
            if firstWarning {
                NSLog(
                    "[Streaming] Unsupported NDI video FourCC 0x%08X (expected BGRA 0x%08X or BGRX 0x%08X) — dropping frames",
                    fourCC, Self.bgraFourCC, Self.bgrxFourCC
                )
            }
            return nil
        }

        let shouldLogFormat = lock.withLock { () -> Bool in
            if loggedVideoFormat { return false }
            loggedVideoFormat = true
            return true
        }
        if shouldLogFormat {
            NSLog(
                "[Streaming] NDI video format: %d x %d, FourCC 0x%08X, fps %d/%d",
                width, height, fourCC,
                Int(frame.pointee.frame_rate_N), Int(frame.pointee.frame_rate_D)
            )
        }

        let sourceStride = Int(ndilib_video_stride(frame))
        guard sourceStride >= width * 4 else { return nil }

        let bufferSize = CGSize(width: width, height: height)
        guard let pixelBuffer = lock.withLock({ () -> CVPixelBuffer? in
            let pool: CVPixelBufferPool?
            if let existing = pixelBufferPool, poolSize == bufferSize {
                pool = existing
            } else {
                pool = makePool(width: width, height: height)
            }
            guard let pool, let buffer = acquireBuffer(from: pool, width: width, height: height) else {
                return nil
            }
            return buffer
        }) else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let destination = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let destinationStride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        for row in 0..<height {
            let src = source.advanced(by: row * sourceStride)
            let dst = destination.advanced(by: row * destinationStride)
            // Copy B, G, R, X as-is (fast bulk copy), then force alpha to opaque.
            dst.copyMemory(from: src, byteCount: width * 4)
            var p = dst.advanced(by: 3)
            for _ in 0..<width {
                p.storeBytes(of: UInt8(0xFF), as: UInt8.self)
                p = p.advanced(by: 4)
            }
        }

        // The format description depends only on size/pixel format, not on
        // pixel content. Rebuilding it per frame is very expensive at 60 fps
        // and was starving the NDI receive loop.
        let size = CGSize(width: width, height: height)
        if cachedVideoFormat == nil || cachedVideoSize != size {
            var format: CMFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: pixelBuffer,
                formatDescriptionOut: &format
            ) == kCVReturnSuccess, let format else { return nil }
            cachedVideoFormat = format
            cachedVideoSize = size
        }
        guard let format = cachedVideoFormat else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: relativeTime(from: frame.pointee.timestamp),
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sample
        ) == noErr else { return nil }
        return sample
    }

    private func makePool(width: Int, height: Int) -> CVPixelBufferPool? {
        // No IOSurface: VideoToolbox does not require it for input pixel
        // buffers, and creating one per frame is needlessly expensive.
        let options: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
        ]
        var pool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(
            kCFAllocatorDefault,
            nil,                     // pool-level attributes
            options as CFDictionary, // pixel-buffer attributes (required)
            &pool
        ) == kCVReturnSuccess else { return nil }
        pixelBufferPool = pool
        poolSize = CGSize(width: width, height: height)
        return pool
    }

    private func acquireBuffer(from pool: CVPixelBufferPool, width: Int, height: Int) -> CVPixelBuffer? {
        var pixelBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer) == kCVReturnSuccess else {
            return nil
        }
        return pixelBuffer
    }

    // MARK: - Audio

    func audioSample(from frame: UnsafePointer<NDIlib_audio_frame_v3_t>) -> CMSampleBuffer? {
        let sampleRate = frame.pointee.sample_rate
        let channels = Int(frame.pointee.no_channels)
        let samples = Int(frame.pointee.no_samples)
        guard sampleRate > 0, channels > 0, samples > 0,
              let planar = frame.pointee.p_data else { return nil }

        let fourCC = frame.pointee.FourCC
        let fourCCFLTP = UInt32(Character("F").asciiValue!) |
            (UInt32(Character("L").asciiValue!) << 8) |
            (UInt32(Character("T").asciiValue!) << 16) |
            (UInt32(Character("P").asciiValue!) << 24)
        guard fourCC == fourCCFLTP else { return nil }

        let stride = Int(frame.pointee.channel_stride_in_bytes)
        guard stride > 0 else { return nil }

        let needed = samples * channels
        lock.lock()
        defer { lock.unlock() }
        if audioBytes.count < needed { audioBytes = [Float](repeating: 0, count: needed) }

        var channelPointers: [UnsafePointer<Float>] = []
        for ch in 0..<channels {
            let base = planar.advanced(by: ch * stride)
            base.withMemoryRebound(to: Float.self, capacity: samples) { channelPointers.append($0) }
        }
        for i in 0..<samples {
            for ch in 0..<channels {
                audioBytes[i * channels + ch] = channelPointers[ch][i]
            }
        }

        let byteCount = needed * MemoryLayout<Float>.size
        var block: CMBlockBuffer?
        let status = audioBytes.withUnsafeMutableBytes { raw in
            CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: raw.baseAddress,
                blockLength: byteCount,
                blockAllocator: nil,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: byteCount,
                flags: kCMBlockBufferAssureMemoryNowFlag,
                blockBufferOut: &block
            )
        }
        guard status == kCMBlockBufferNoErr, let block else { return nil }

        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(channels * MemoryLayout<Float>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(channels * MemoryLayout<Float>.size),
            mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: UInt32(MemoryLayout<Float>.size * 8),
            mReserved: 0
        )
        if cachedAudioFormat == nil || cachedAudioSampleRate != sampleRate || cachedAudioChannels != channels {
            var format: CMFormatDescription?
            guard CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &format
            ) == noErr, let format else { return nil }
            cachedAudioFormat = format
            cachedAudioSampleRate = sampleRate
            cachedAudioChannels = channels
        }
        guard let format = cachedAudioFormat else { return nil }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: CMTimeValue(samples), timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: relativeTime(from: frame.pointee.timestamp),
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: CMItemCount(samples),
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sample
        ) == noErr else { return nil }
        return sample
    }
}
