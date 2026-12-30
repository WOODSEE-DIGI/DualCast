//
//  NDISender.swift
//  DualCast
//
//  Swift wrapper around a single NDI send instance (NDIlib_send_*).
//
//  Threading: `send(bgraPixelBuffer:)` blocks briefly while NDI consumes the
//  frame, so it must be called from the owning capture queue only.
//  `connectionCount` and `tally` use non-blocking NDI polls (timeout 0) and
//  may be called from anywhere.
//

import CoreVideo
import Foundation

final class NDISender: @unchecked Sendable {
    enum SenderError: Error, LocalizedError {
        case creationFailed(String)

        var errorDescription: String? {
            switch self {
            case .creationFailed(let name):
                return "NDI could not create the sender '\(name)'."
            }
        }
    }

    /// Tally state reported by connected receivers (e.g. OBS program/preview).
    struct Tally: Sendable {
        var onProgram: Bool = false
        var onPreview: Bool = false
    }

    let sourceName: String
    private let instance: NDIlib_send_instance_t
    private let fpsNum: Int32
    private let fpsDen: Int32

    init(sourceName: String, groups: String? = nil, framesPerSecond: Int = 30,
         clockAudio: Bool = false) throws {
        self.sourceName = sourceName
        self.fpsNum = Int32(framesPerSecond)
        self.fpsDen = 1

        let created: NDIlib_send_instance_t? = sourceName.withCString { namePtr in
            if let groups {
                return groups.withCString { groupsPtr in
                    var settings = NDIlib_send_create_t(
                        p_ndi_name: namePtr,
                        p_groups: groupsPtr,
                        clock_video: true,
                        clock_audio: clockAudio
                    )
                    return NDIlib_send_create(&settings)
                }
            }
            var settings = NDIlib_send_create_t(
                p_ndi_name: namePtr,
                p_groups: nil,
                clock_video: true,
                clock_audio: clockAudio
            )
            return NDIlib_send_create(&settings)
        }

        guard let instance = created else {
            throw SenderError.creationFailed(sourceName)
        }
        self.instance = instance
    }

    deinit {
        NDIlib_send_destroy(instance)
        staging.forEach { $0.deallocate() }
    }

    /// Submit one BGRA frame. Blocks until NDI's encoder has consumed it.
    /// Call only from the owning capture queue; the pixel buffer stays locked
    /// for the duration so the data pointer remains valid.
    func send(bgraPixelBuffer pixelBuffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let width = Int32(CVPixelBufferGetWidth(pixelBuffer))
        let height = Int32(CVPixelBufferGetHeight(pixelBuffer))
        let stride = Int32(CVPixelBufferGetBytesPerRow(pixelBuffer))

        ndilib_send_video_bgra(
            instance,
            baseAddress.assumingMemoryBound(to: UInt8.self),
            width, height, stride,
            fpsNum, fpsDen
        )
    }

    // Staging pair for async sends: NDI may read a submitted frame until the
    // NEXT async submission, so we alternate two copies we own — the buffer
    // being encoded is never the one being written. Touched only under
    // RelayEngine's sendLock (capture threads).
    private var staging: [UnsafeMutableRawPointer] = []
    private var stagingBytes = 0
    private var stagingFlip = 0

    /// Relay passthrough: forward an already-populated NDI video frame without
    /// blocking the capture thread on the encoder. The pixels are copied to a
    /// private staging buffer and handed to NDI's ASYNC send (the synchronous
    /// `NDIlib_send_send_video_v2` re-encoded 1440p inline — ~100 ms per frame,
    /// which capped the whole relay at ~10 fps and starved the NDI decoders).
    /// Skipped entirely while no receiver is connected to this output.
    func send(videoFrame frame: UnsafePointer<NDIlib_video_frame_v2_t>) {
        guard NDIlib_send_get_no_connections(instance, 0) > 0 else { return }

        let stride = Int(frame.pointee.line_stride_in_bytes)
        let height = Int(frame.pointee.yres)
        guard stride > 0, height > 0, let src = frame.pointee.p_data else { return }
        let need = stride * height

        if need > stagingBytes {
            staging.forEach { $0.deallocate() }
            staging = (0..<2).map { _ in .allocate(byteCount: need, alignment: 64) }
            stagingBytes = need
        }
        guard staging.count == 2 else { return }

        let dst = staging[stagingFlip]
        stagingFlip ^= 1
        memcpy(dst, src, need)

        var copy = frame.pointee
        copy.p_data = dst.assumingMemoryBound(to: UInt8.self)
        copy.line_stride_in_bytes = Int32(stride)
        NDIlib_send_send_video_async_v2(instance, &copy)
    }

    func send(audioFrame frame: UnsafePointer<NDIlib_audio_frame_v3_t>) {
        // No receiver subscribed: do not queue work for the encoder. Mirrors
        // the video path; leaving audio synchronous and unconditional let the
        // sender flood consumers once video became non-blocking.
        guard NDIlib_send_get_no_connections(instance, 0) > 0 else { return }
        NDIlib_send_send_audio_v3(instance, frame)
    }

    /// Submit one chunk of planar Float32 audio: ONE contiguous buffer with
    /// all channels back-to-back ([ch0 samples][ch1 samples]...), as NDI's
    /// FLTP layout requires. Per NDI docs, audio and video may be sent from
    /// separate threads. The buffer must remain valid for the call duration.
    func send(fltpPlanarData data: UnsafePointer<Float>, channelCount: Int,
              sampleRate: Int, sampleCount: Int) {
        ndilib_send_audio_fltp(
            instance,
            data,
            Int32(channelCount),
            Int32(sampleRate),
            Int32(sampleCount)
        )
    }

    /// Number of receivers currently watching this source (non-blocking).
    var connectionCount: Int {
        Int(NDIlib_send_get_no_connections(instance, 0))
    }

    /// Last known tally state (non-blocking).
    var tally: Tally {
        var raw = NDIlib_tally_t()
        NDIlib_send_get_tally(instance, &raw, 0)
        return Tally(onProgram: raw.on_program, onPreview: raw.on_preview)
    }
}
