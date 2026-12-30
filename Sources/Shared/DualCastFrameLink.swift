//
//  DualCastFrameLink.swift
//  Shared (Switcher host ⇄ camera extension)
//
//  Loopback-TCP frame wire between the Switcher (NDI receiver, unsandboxed)
//  and the CMIO camera extension (sandboxed; POSIX shm is blocked there,
//  localhost TCP is allowed by network.client/server). One listener per slot;
//  the extension sends a one-byte poll and receives exactly one frame:
//
//    header (36 B, little-endian) then stride*height bytes of BGRA.
//
//    magic   UInt32  'DCVL'
//    version UInt32  1
//    seq     UInt64  monotonically increasing per slot
//    hostTime UInt64 mach_absolute_time() at capture
//    width   UInt32
//    height  UInt32
//    stride  UInt32
//
//  Host binds 127.0.0.1 and rejects non-loopback peers.
//

import Foundation

enum DualCastFrameLink {
    static let magic: UInt32 = 0x4C564344 // 'DCVL' little-endian bytes D C V L
    static let version: UInt32 = 1
    static let headerSize = 36

    /// Slot 0 / slot 1 listener ports on 127.0.0.1.
    static let ports: [Int] = [57341, 57342]

    static let frameWidth = 1280
    static let frameHeight = 720
    static var frameStride: Int { frameWidth * 4 }
    static var frameBytes: Int { frameWidth * 4 * frameHeight }

    struct Header {
        var seq: UInt64
        var hostTime: UInt64
        var width: UInt32
        var height: UInt32
        var stride: UInt32
    }

    static func encodeHeader(_ h: Header) -> Data {
        var out = Data(capacity: headerSize)
        func put<T: FixedWidthInteger>(_ v: T) {
            withUnsafeLittleEndianBytes(of: v) { out.append($0) }
        }
        put(magic); put(version); put(h.seq); put(h.hostTime)
        put(h.width); put(h.height); put(h.stride)
        return out
    }

    static func decodeHeader(_ data: Data) -> Header? {
        guard data.count >= headerSize else { return nil }
        return data.withUnsafeBytes { raw in
            guard raw.load(as: UInt32.self) == magic,
                  raw.load(fromByteOffset: 4, as: UInt32.self) == version
            else { return nil }
            return Header(
                seq: raw.load(fromByteOffset: 8, as: UInt64.self),
                hostTime: raw.load(fromByteOffset: 16, as: UInt64.self),
                width: raw.load(fromByteOffset: 24, as: UInt32.self),
                height: raw.load(fromByteOffset: 28, as: UInt32.self),
                stride: raw.load(fromByteOffset: 32, as: UInt32.self)
            )
        }
    }

    private static func withUnsafeLittleEndianBytes<T: FixedWidthInteger>(
        of value: T, _ body: (Data) -> Void
    ) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { body(Data($0)) }
    }
}
