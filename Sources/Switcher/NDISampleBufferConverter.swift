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

    // MARK: - Video

    func videoSample(from frame: UnsafePointer<NDIlib_video_frame_v2_t>) -> CMSampleBuffer? {
        let width = Int(ndilib_video_width(frame))
        let height = Int(ndilib_video_height(frame))
        guard width > 0, height > 0,
              let source = ndilib_video_data(frame) else { return nil }

        let fourCC = frame.pointee.FourCC
        let isBGRX = fourCC == Self.bgrxFourCC
        guard fourCC == Self.bgraFourCC || isBGRX else {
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

        guard let pixelBuffer = lock.withLock({ () -> CVPixelBuffer? in
            guard let pool = pixelBufferPool ?? makePool(width: width, height: height),
                  let buffer = acquireBuffer(from: pool, width: width, height: height) else {
                return nil
            }
            return buffer
        }) else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let destination = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
        let destinationStride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        for row in 0..<height {
            let rowDestination = destination.advanced(by: row * destinationStride)
            rowDestination.copyMemory(
                from: source.advanced(by: row * sourceStride),
                byteCount: width * 4
            )
            // BGRX's X byte is undefined; make the destination alpha opaque.
            if isBGRX {
                let bytes = rowDestination.assumingMemoryBound(to: UInt8.self)
                for pixel in 0..<width { bytes[pixel * 4 + 3] = 255 }
            }
        }

        var format: CMFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &format
        ) == kCVReturnSuccess, let format else { return nil }

        let timestamp = CMTime(
            value: Int64(frame.pointee.timestamp),
            timescale: 1_000_000
        )
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: timestamp,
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
        let options: [CFString: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey: [:],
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
        return pool
    }

    private func acquireBuffer(from pool: CVPixelBufferPool, width: Int, height: Int) -> CVPixelBuffer? {
        if pixelBufferPool == nil || poolSizeMismatch(pool, width: width, height: height) {
            guard let fresh = makePool(width: width, height: height) else { return nil }
            var pixelBuffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, fresh, &pixelBuffer) == kCVReturnSuccess else { return nil }
            return pixelBuffer
        }
        var pixelBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer) == kCVReturnSuccess else { return nil }
        return pixelBuffer
    }

    private func poolSizeMismatch(_ pool: CVPixelBufferPool, width: Int, height: Int) -> Bool {
        let attrs = CVPixelBufferPoolGetPixelBufferAttributes(pool) as? [CFString: Any] ?? [:]
        let poolWidth = attrs[kCVPixelBufferWidthKey] as? Int ?? 0
        let poolHeight = attrs[kCVPixelBufferHeightKey] as? Int ?? 0
        return poolWidth != width || poolHeight != height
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

        let timestamp = CMTime(value: Int64(frame.pointee.timestamp), timescale: 1_000_000)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: CMTimeValue(samples), timescale: CMTimeScale(sampleRate)),
            presentationTimeStamp: timestamp,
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
