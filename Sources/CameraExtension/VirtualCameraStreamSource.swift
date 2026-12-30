//
//  VirtualCameraStreamSource.swift
//  DualCastCameraExtension
//
//  Stream source for one virtual camera. Frames are served by the Switcher
//  host app over loopback TCP (DualCastFrameLink); this extension polls for
//  the newest frame at stream rate and relays it into CMIO. The extension
//  never touches the wider network — its CMIO sandbox permits localhost
//  sockets but blocked POSIX shared memory and remote NDI.
//

import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation
import Network

final class VirtualCameraStreamSource: NSObject, @unchecked Sendable, CMIOExtensionStreamSource {

    private(set) var stream: CMIOExtensionStream!
    private let formatDescription: CMFormatDescription
    private let slot: Int
    private let fps: Int32

    private var streaming = false
    private var pixelBufferPool: CVPixelBufferPool?
    private var readThread: Thread?

    static let width: Int32 = Int32(DualCastFrameLink.frameWidth)
    static let height: Int32 = Int32(DualCastFrameLink.frameHeight)

    init(slot: Int, fps: Int32 = 30) {
        self.slot = slot
        self.fps = fps

        var fmt: CMFormatDescription?
        CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCVPixelFormatType_32BGRA,
            width: Self.width,
            height: Self.height,
            extensions: nil,
            formatDescriptionOut: &fmt
        )
        guard let formatDescription = fmt else {
            fatalError("[DualCastCameraExtension] Could not create video format description")
        }
        self.formatDescription = formatDescription

        super.init()

        self.stream = CMIOExtensionStream(
            localizedName: "DualCast Virtual Camera Stream",
            streamID: UUID(),
            direction: .source,
            clockType: .hostTime,
            source: self
        )
    }

    deinit {
        try? stopStream()
    }

    // MARK: - CMIOExtensionStreamSource

    var formats: [CMIOExtensionStreamFormat] {
        return [
            CMIOExtensionStreamFormat(
                formatDescription: formatDescription,
                maxFrameDuration: CMTime(value: 1, timescale: fps),
                minFrameDuration: CMTime(value: 1, timescale: fps),
                validFrameDurations: nil
            )
        ]
    }

    var availableProperties: Set<CMIOExtensionProperty> {
        return [.streamActiveFormatIndex]
    }

    func streamProperties(forProperties properties: Set<CMIOExtensionProperty>) throws -> CMIOExtensionStreamProperties {
        let props = CMIOExtensionStreamProperties(dictionary: [:])
        if properties.contains(.streamActiveFormatIndex) {
            props.activeFormatIndex = 0
        }
        return props
    }

    func setStreamProperties(_ streamProperties: CMIOExtensionStreamProperties) throws {
    }

    func authorizedToStartStream(for client: CMIOExtensionClient) -> Bool {
        return true
    }

    func startStream() throws {
        guard !streaming else { return }
        streaming = true

        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Self.width,
            kCVPixelBufferHeightKey as String: Self.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool)
        pixelBufferPool = pool

        let thread = Thread { [weak self] in self?.pumpLoop() }
        thread.name = "DualCastVideoPump"
        thread.qualityOfService = .userInteractive
        readThread = thread
        thread.start()
    }

    func stopStream() throws {
        streaming = false
        readThread = nil
        pixelBufferPool = nil
    }

    // MARK: - Frame pump (loopback TCP client, push model)

    private var connection: NWConnection?
    private let connLock = NSLock()
    private let frameLock = NSLock()
    private var newestFrame: Data?

    private func pumpLoop() {
        let tick = 1.0 / Double(fps)
        var lastFrameAt = Date.distantPast
        var lastConnectAttempt = Date.distantPast

        while streaming {
            // Keep a connection (the host pushes frames unsolicited).
            if connection == nil,
               Date().timeIntervalSince(lastConnectAttempt) > 0.5 {
                lastConnectAttempt = Date()
                openConnection()
            }

            var got = false
            if let frame = takeFrame() {
                emit(frame: frame)
                lastFrameAt = Date()
                got = true
            }
            if !got, Date().timeIntervalSince(lastFrameAt) > 1.0 {
                // Host relay not running yet: keep capture clients alive
                // with a dark-grey placeholder.
                var grey = [UInt8](repeating: 0, count: DualCastFrameLink.frameBytes)
                grey.withUnsafeMutableBytes { raw in
                    let words = raw.bindMemory(to: UInt32.self)
                    for i in 0..<words.count { words[i] = 0xFF20_2020 }
                }
                emit(frame: Data(grey))
            }
            Thread.sleep(forTimeInterval: tick)
        }

        if let connection { connLock.lock(); self.connection = nil; connLock.unlock() }
        dropCurrentConnection()
    }

    private func takeFrame() -> Data? {
        frameLock.lock()
        defer { frameLock.unlock() }
        let f = newestFrame
        newestFrame = nil
        return f
    }

    private func openConnection() {
        let port = NWEndpoint.Port(rawValue: UInt16(DualCastFrameLink.ports[slot]))!
        let conn = NWConnection(host: "127.0.0.1", port: port, using: .tcp)
        let frameTotal = DualCastFrameLink.headerSize + DualCastFrameLink.frameBytes
        conn.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.receiveFrame(conn, frameTotal: frameTotal)
            case .failed, .waiting, .cancelled:
                self?.drop(conn)
            default:
                break
            }
        }
        connLock.lock()
        connection = conn
        connLock.unlock()
        conn.start(queue: .global(qos: .userInteractive))
    }

    /// Receive chain: each receive waits until one whole frame has arrived
    /// (Network.framework accumulates across segments), then stores it as the
    /// newest frame and re-arms immediately.
    private func receiveFrame(_ conn: NWConnection, frameTotal: Int) {
        guard streaming else { drop(conn); return }
        conn.receive(minimumIncompleteLength: frameTotal, maximumLength: frameTotal) {
            [weak self] data, _, isComplete, error in
            guard let self, self.streaming, error == nil, !isComplete, let data else {
                self?.drop(conn)
                return
            }
            let headerSize = DualCastFrameLink.headerSize
            guard data.count >= frameTotal,
                  let header = DualCastFrameLink.decodeHeader(data) else {
                self.drop(conn)
                return
            }
            let payload = data.subdata(in: headerSize..<(headerSize + Int(header.stride) * Int(header.height)))
            self.frameLock.lock()
            self.newestFrame = payload
            self.frameLock.unlock()
            self.receiveFrame(conn, frameTotal: frameTotal)
        }
    }

    private func drop(_ conn: NWConnection) {
        connLock.lock()
        if connection === conn { connection = nil }
        connLock.unlock()
        conn.cancel()
    }

    private func dropCurrentConnection() {
        connLock.lock()
        let conn = connection
        connection = nil
        connLock.unlock()
        conn?.cancel()
    }

    // MARK: - CMIO emission

    private var frameCount: Int64 = 0

    private func emit(frame: Data) {
        guard let pool = pixelBufferPool else { return }
        var outBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &outBuffer) == kCVReturnSuccess,
              let pixelBuffer = outBuffer else { return }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        if let dst = CVPixelBufferGetBaseAddress(pixelBuffer) {
            let dstStride = CVPixelBufferGetBytesPerRow(pixelBuffer)
            let rowBytes = min(dstStride, DualCastFrameLink.frameStride)
            frame.withUnsafeBytes { src in
                guard let base = src.baseAddress else { return }
                for y in 0..<Int(Self.height) {
                    memcpy(dst + y * dstStride, base + y * DualCastFrameLink.frameStride, rowBytes)
                }
            }
        }

        frameCount += 1
        let pts = CMTime(value: frameCount, timescale: fps)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: fps),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        ) == noErr, let sampleBuffer else { return }

        stream.send(sampleBuffer, discontinuity: [], hostTimeInNanoseconds: UInt64(mach_absolute_time()))
    }
}
