//
//  CameraVideoBridge.swift
//  DualCast Switcher
//
//  Pushes every relay slot to the CoreMediaIO camera extension over
//  loopback TCP (see DualCastFrameLink). The extension's CMIO sandbox
//  cannot open POSIX shared memory, but localhost sockets work with the
//  app's network entitlements.
//
//  Design: ZERO Swift heap objects on the frame path. Earlier revisions
//  allocated a fresh 3.7 MB `Data` per frame and shipped it through
//  Network.framework completion closures across three threads. Processes
//  running that pump died within minutes with main-thread SIGSEGVs on
//  corrupted object pointers (the guard-malloc run of 2026-12-30 17:52
//  caught no buffer overrun — the corruption was pointer-level, i.e.
//  residual cross-thread mutation of heap-managed values). This version
//  keeps two preallocated C buffers per lane behind one NSLock and a
//  single dedicated pump thread per lane on raw BSD sockets: the capture
//  thread memcpys into the frame buffer; the pump copies to a send buffer
//  and blocks in send(). Wire format is unchanged (header + BGRA, push).
//

import Accelerate
import Darwin
import Foundation

final class CameraVideoBridge: @unchecked Sendable {
    private static let fourCC_BGRA: UInt32 = fourCC("BGRA")
    private static let fourCC_BGRX: UInt32 = fourCC("BGRX")

    private static func fourCC(_ s: String) -> UInt32 {
        var v: UInt32 = 0
        for (i, b) in s.utf8.enumerated() { v |= UInt32(b) << (i * 8) }
        return v
    }

    /// One slot: listener socket, one client (the camera extension), and
    /// the double-buffered frame path. All mutable state is guarded by
    /// `stateLock`; buffers are plain memory, reallocated only by the pump
    /// thread after `running` is observed false.
    private final class Lane: @unchecked Sendable {
        static let loopbackAddrValue = UInt32(0x7F00_0001).bigEndian // 127.0.0.1, network order
        let port: UInt16
        let totalBytes = DualCastFrameLink.headerSize + DualCastFrameLink.frameBytes

        let stateLock = NSLock()
        // Everything below is guarded by stateLock:
        nonisolated(unsafe) var frameBuf: UnsafeMutableRawPointer?   // header + latest pixels
        nonisolated(unsafe) var sendBuf: UnsafeMutableRawPointer?    // snapshot owned by pump
        var seq: UInt64 = 0
        var lastSent: UInt64 = 0
        var running = false
        var listenFD: Int32 = -1
        var clientFD: Int32 = -1

        // Created in openSockets (needs a fully initialized self) and
        // started by the bridge's start().
        var pumpThread: Thread?

        init(port: UInt16) {
            self.port = port
        }

        // MARK: setup / teardown (called on main under the bridge lock)

        func openSockets() {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else {
                NSLog("[Switcher] bridge socket() failed errno=%d", errno)
                return
            }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_addr.s_addr = Self.loopbackAddrValue
            addr.sin_port = UInt16(port).bigEndian
            let bound = withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0, listen(fd, 1) == 0 else {
                NSLog("[Switcher] bridge bind/listen :%d failed errno=%d", Int32(port), errno)
                close(fd)
                return
            }
            _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL, 0) | O_NONBLOCK)
            let thread = Thread { [weak self] in self?.pumpLoop() }
            thread.name = "DualCastCameraBridge:\(port)"
            stateLock.withLock {
                listenFD = fd
                frameBuf = .allocate(byteCount: totalBytes, alignment: 16)
                sendBuf = .allocate(byteCount: totalBytes, alignment: 16)
                running = true
                pumpThread = thread
            }
        }

        func shutdown() {
            stateLock.withLock { running = false }
            // The pump thread sees running == false within ~5 ms, closes the
            // sockets, frees both buffers, and exits. publish() checks
            // `running` under the same lock, so no use-after-free is possible.
        }

        // MARK: producer side (NDI capture thread)

        func write(src: UnsafeMutableRawPointer, w: Int, h: Int, srcStride: Int) {
            let dstW = DualCastFrameLink.frameWidth
            let dstH = DualCastFrameLink.frameHeight
            let dstStride = DualCastFrameLink.frameStride
            let hostTime = mach_absolute_time()

            stateLock.withLock {
                // No client connected: skip entirely — the idle path touches
                // nothing but this lock.
                guard running, clientFD >= 0, let buf = frameBuf else { return }
                let payload = buf.advanced(by: DualCastFrameLink.headerSize)

                if w == dstW && h == dstH {
                    for y in 0..<dstH {
                        memcpy(payload + y * dstStride, src + y * srcStride,
                               min(srcStride, dstStride))
                    }
                } else {
                    var srcBuf = vImage_Buffer(data: src, height: vImagePixelCount(h),
                                               width: vImagePixelCount(w), rowBytes: srcStride)
                    var dstBuf = vImage_Buffer(data: payload, height: vImagePixelCount(dstH),
                                               width: vImagePixelCount(dstW), rowBytes: dstStride)
                    vImageScale_ARGB8888(&srcBuf, &dstBuf, nil, vImage_Flags(kvImageNoFlags))
                }

                // Force opaque alpha with Accelerate (SIMD): the old Swift
                // loop over 921,600 UInt32 words took ~92 ms per frame in a
                // debug build, holding stateLock and capping the whole relay
                // at 10.6 fps even though NDI delivered 29 fps.
                var opaque = UInt32(0xFF00_0000)
                withUnsafeMutableBytes(of: &opaque) { px in
                    var newSrc = vImage_Buffer(data: px.baseAddress!,
                                               height: 1, width: 1, rowBytes: 4)
                    var dst = vImage_Buffer(data: payload, height: vImagePixelCount(dstH),
                                            width: vImagePixelCount(dstW), rowBytes: dstStride)
                    _ = vImageSelectChannels_ARGB8888(&newSrc, &dst, &dst, 0x8,
                                                      vImage_Flags(kvImageDoNotTile))
                }

                // Header, native little-endian — byte-identical to
                // DualCastFrameLink.encodeHeader.
                seq += 1
                let header = buf.bindMemory(to: UInt32.self, capacity: 9)
                header[0] = DualCastFrameLink.magic
                header[1] = DualCastFrameLink.version
                buf.advanced(by: 8).storeBytes(of: seq, as: UInt64.self)
                buf.advanced(by: 16).storeBytes(of: hostTime, as: UInt64.self)
                header[6] = UInt32(dstW)
                header[7] = UInt32(dstH)
                header[8] = UInt32(dstStride)
            }
        }


        // MARK: pump thread — accept + send; never allocates.

        fileprivate func pumpLoop() {
            while true {
                let (alive, lfd) = stateLock.withLock { (running, listenFD) }
                if !alive || lfd < 0 { break }

                acceptIfPending(lfd)      // non-blocking; returns immediately when idle
                sendLatestIfNew()
                usleep(5_000)             // 5 ms: adds ≤5 ms latency, ~200 wake/s — negligible
            }

            // Sole freeing site: publish() can no longer pass its `running`
            // guard (set false before the loop exit check above).
            stateLock.withLock {
                if clientFD >= 0 { close(clientFD); clientFD = -1 }
                if listenFD >= 0 { close(listenFD); listenFD = -1 }
                frameBuf?.deallocate()
                sendBuf?.deallocate()
                frameBuf = nil
                sendBuf = nil
            }
        }

        private func acceptIfPending(_ lfd: Int32) {
            var peer = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let new = withUnsafeMutablePointer(to: &peer) { p -> Int32 in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(lfd, $0, &len)
                }
            }
            guard new >= 0 else { return }        // EWOULDBLOCK — nothing pending

            // Loopback peers only.
            var loopback = false
            if peer.ss_family == sa_family_t(AF_INET) {
                loopback = withUnsafePointer(to: &peer) { p in
                    p.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                        $0.pointee.sin_addr.s_addr == Self.loopbackAddrValue
                    }
                }
            }
            guard loopback else { close(new); return }

            // A closed peer must not kill the host app with SIGPIPE on send().
            var noSigPipe: Int32 = 1
            _ = setsockopt(new, SOL_SOCKET, SO_NOSIGPIPE,
                           UnsafeRawPointer(&noSigPipe), socklen_t(MemoryLayout<Int32>.size))
            // Blocking send with a 500 ms cap: a stalled client is evicted
            // (a partial write would corrupt framing, so timeouts must drop).
            var tv = timeval(tv_sec: 0, tv_usec: 500_000)
            _ = setsockopt(new, SOL_SOCKET, SO_SNDTIMEO,
                           UnsafeRawPointer(&tv), socklen_t(MemoryLayout<timeval>.size))
            _ = fcntl(new, F_SETFL, fcntl(new, F_GETFL, 0) & ~O_NONBLOCK)

            stateLock.withLock {
                if clientFD >= 0 { close(clientFD) }
                clientFD = new
                lastSent = 0     // force a fresh full-frame write
                NSLog("[Switcher] camera extension connected on :%d", Int32(port))
            }
        }

        private func sendLatestIfNew() {
            let task: (fd: Int32, dst: UnsafeMutableRawPointer, total: Int)? =
                stateLock.withLock {
                guard running, clientFD >= 0, seq != lastSent,
                      let src = frameBuf, let dst = sendBuf else { return nil }
                memcpy(dst, src, totalBytes)
                lastSent = seq
                return (clientFD, dst, totalBytes)
            }
            guard let (fd, dst, total) = task else { return }

            var sent = 0
            while sent < total {
                let n = Darwin.send(fd, dst.advanced(by: sent),
                                    total - sent, 0)
                if n > 0 { sent += n; continue }
                if n < 0 && errno == EINTR { continue }
                break
            }
            if sent < totalBytes {
                // Slow or dead peer: evict; the extension reconnects and gets
                // a clean full frame (lastSent reset on accept).
                stateLock.withLock {
                    if clientFD == fd { close(fd); clientFD = -1 }
                }
            }
        }
    }

    private var lanes: [Int: Lane] = [:]
    private let lock = NSLock()   // guards the `lanes` map + `started`
    private var started = false

    // MARK: - Lifecycle

    func start() {
        lock.withLock {
            guard !started else { return }
            started = true
            for slot in 0..<RelayEngine.slotCount {
                let lane = Lane(port: UInt16(DualCastFrameLink.ports[slot]))
                lane.openSockets()
                lanes[slot] = lane
                lane.pumpThread?.start()
            }
            NSLog("[Switcher] camera bridge pushing on 127.0.0.1:%d/%d",
                  DualCastFrameLink.ports[0], DualCastFrameLink.ports[1])
        }
    }

    func stop() {
        lock.withLock {
            guard started else { return }
            started = false
            lanes.values.forEach { $0.shutdown() }
            lanes.removeAll()
        }
    }

    // MARK: - Producer side (capture thread)

    /// Scale the NDI frame to 1280x720 BGRA into the lane's preallocated
    /// buffer. The frame pointer is valid only during this call, so the
    /// copy must stay synchronous. No allocation, no Swift objects.
    func publish(slot: Int, frame: UnsafePointer<NDIlib_video_frame_v2_t>) {
        let fourCCValue = frame.pointee.FourCC
        guard fourCCValue == Self.fourCC_BGRA || fourCCValue == Self.fourCC_BGRX,
              let src = frame.pointee.p_data else { return }

        let w = Int(frame.pointee.xres)
        let h = Int(frame.pointee.yres)
        let srcStride = Int(frame.pointee.line_stride_in_bytes)
        guard w > 0, h > 0, srcStride > 0 else { return }

        let lane = lock.withLock { lanes[slot] }
        lane?.write(src: src, w: w, h: h, srcStride: srcStride)
    }
}
