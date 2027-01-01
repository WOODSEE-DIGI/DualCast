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

import CoreGraphics
import CoreMedia
import CoreMediaIO
import CoreText
import CoreVideo
import Foundation
import Network

final class VirtualCameraStreamSource: NSObject, @unchecked Sendable, CMIOExtensionStreamSource {

    private(set) var stream: CMIOExtensionStream!
    private let formatDescription: CMFormatDescription
    private let slot: Int
    private let fps: Int32
    private let displayName: String
    private lazy var noFeedFrame: Data = Self.makeNoFeedFrame(displayName: displayName)

    private var streaming = false
    private var pixelBufferPool: CVPixelBufferPool?
    private var readThread: Thread?

    static let width: Int32 = Int32(DualCastFrameLink.frameWidth)
    static let height: Int32 = Int32(DualCastFrameLink.frameHeight)

    init(slot: Int, displayName: String, fps: Int32 = 30) {
        self.slot = slot
        self.displayName = displayName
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
        let startedAt = Date()
        var lastConnectAttempt = Date.distantPast

        while streaming {
            // Keep a connection (the host pushes frames unsolicited).
            if connection == nil,
               Date().timeIntervalSince(lastConnectAttempt) > 0.5 {
                lastConnectAttempt = Date()
                openConnection()
            }

            if let frame = takeFrame() {
                // Re-emit the most recent frame indefinitely when the source
                // stops sending new ones (paused video / static screen under
                // content-adaptive delivery) so the consumer sees a clean
                // frozen picture instead of flickering "NO FEED".
                emit(frame: frame)
            } else if Date().timeIntervalSince(startedAt) > 5.0 {
                // Never received any frame from the host: show an explicit
                // "NO FEED" placeholder rather than a blank grey box.
                emit(frame: noFeedFrame)
            }
            Thread.sleep(forTimeInterval: tick)
        }

        if let connection { connLock.lock(); self.connection = nil; connLock.unlock() }
        dropCurrentConnection()
    }

    /// Returns the newest frame WITHOUT consuming it, so a static source can
    /// be held as a frozen picture until the next frame arrives.
    private func takeFrame() -> Data? {
        frameLock.lock()
        defer { frameLock.unlock() }
        return newestFrame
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
        if connection === conn {
            connection = nil
            frameLock.lock()
            newestFrame = nil
            frameLock.unlock()
        }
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

    /// Renders a dark-grey BGRA placeholder with a centered "NO FEED" message
    /// so Meld/OBS makes it obvious the NDI source isn't sending video.
    private static func makeNoFeedFrame(displayName: String) -> Data {
        let w = Int(width), h = Int(height), stride = DualCastFrameLink.frameStride
        var bytes = [UInt8](repeating: 0x20, count: stride * h)
        for i in Swift.stride(from: 3, to: bytes.count, by: 4) { bytes[i] = 0xFF }

        return bytes.withUnsafeMutableBytes { raw in
            let ctx = CGContext(
                data: raw.baseAddress,
                width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: stride,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue |
                            CGBitmapInfo.byteOrder32Little.rawValue
            )!
            // CoreGraphics uses a bottom-left origin.
            ctx.setFillColor(CGColor(red: 0.9, green: 0.25, blue: 0.25, alpha: 1.0))
            ctx.fillEllipse(in: CGRect(x: CGFloat(w) / 2 - 22, y: CGFloat(h) / 2 + 90, width: 44, height: 44))

            drawCentered(displayName.uppercased() + " — NO FEED",
                         font: "HelveticaNeue-Bold", size: 54,
                         color: CGColor(red: 1, green: 1, blue: 1, alpha: 1),
                         atY: CGFloat(h) / 2 + 20, in: ctx, width: CGFloat(w))
            drawCentered("Waiting for NDI video from Switcher",
                         font: "HelveticaNeue", size: 28,
                         color: CGColor(red: 0.75, green: 0.75, blue: 0.75, alpha: 1),
                         atY: CGFloat(h) / 2 - 45, in: ctx, width: CGFloat(w))
            return Data(raw)
        }
    }

    private static func drawCentered(_ text: String, font: String, size: CGFloat,
                                     color: CGColor, atY y: CGFloat,
                                     in ctx: CGContext, width: CGFloat) {
        let attr = CFAttributedStringCreateMutable(kCFAllocatorDefault, 0)!
        CFAttributedStringReplaceString(attr, CFRangeMake(0, 0), text as CFString)
        let length = CFAttributedStringGetLength(attr)
        CFAttributedStringSetAttribute(
            attr, CFRangeMake(0, length), kCTFontAttributeName,
            CTFontCreateWithName(font as CFString, size, nil)
        )
        CFAttributedStringSetAttribute(attr, CFRangeMake(0, length), kCTForegroundColorAttributeName, color)
        let line = CTLineCreateWithAttributedString(attr)
        let bounds = CTLineGetBoundsWithOptions(line, [])
        ctx.textPosition = CGPoint(x: (width - bounds.width) / 2 - bounds.origin.x,
                                   y: y - bounds.origin.y - bounds.height / 2)
        CTLineDraw(line, ctx)
    }
}
