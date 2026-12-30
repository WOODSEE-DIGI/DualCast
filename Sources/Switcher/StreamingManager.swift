//
//  StreamingManager.swift
//  DualCast Switcher
//
//  Fans the active programme feed out to any number of RTMP destinations
//  (Twitch, YouTube, a local relay, ...). Each destination owns its own
//  RTMPConnection/RTMPStream pair, so one encoder failure cannot take down
//  the others. Stream keys live in the Keychain, never in UserDefaults.
//

import CoreMedia
import CoreGraphics
import Foundation
import HaishinKit
import Logboard
import Observation
import RTMPHaishinKit
import VideoToolbox

// Send HaishinKit's internal RTMP logs to os_log so we can diagnose connection
// failures from the unified log.
private func configureHaishinKitLogging() {
    let logger = LBLogger.with(kHaishinKitIdentifier)
    logger.level = .trace
    logger.appender = ConsoleAppender()
}

// MARK: - Keychain

private enum StreamKeychain {
    private static let service = "com.woodseedigi.DualCast.streaming"

    static func set(_ key: String, for account: String) throws {
        let data = Data(key.utf8)
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        SecItemDelete(query as CFDictionary)
        let add: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.failed(status) }
    }

    static func get(for account: String) -> String? {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
            kSecReturnData: true,
            kSecMatchLimit: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(for account: String) {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: account,
        ]
        SecItemDelete(query as CFDictionary)
    }

    enum KeychainError: LocalizedError {
        case failed(OSStatus)
        var errorDescription: String? {
            switch self {
            case .failed(let status): return "Keychain error \(status)"
            }
        }
    }
}

// MARK: - Destination model

struct StreamingDestination: Identifiable, Codable, Sendable {
    let id: UUID
    var name: String
    var serverURL: String
    var bitrateKbps: Int
    var isEnabled: Bool
    var status: String
    var isLive: Bool

    init(
        id: UUID = UUID(),
        name: String,
        serverURL: String,
        bitrateKbps: Int = 6000,
        isEnabled: Bool = true,
        status: String = "Idle",
        isLive: Bool = false
    ) {
        self.id = id
        self.name = name
        self.serverURL = serverURL
        self.bitrateKbps = bitrateKbps
        self.isEnabled = isEnabled
        self.status = status
        self.isLive = isLive
    }
}

// MARK: - Per-destination engine

/// Owns one RTMP publish session. AsyncStreams preserve frame order even though
/// NDI delivers frames on its own capture threads.
private final class DestinationEngine: @unchecked Sendable {
    private let connection: RTMPConnection
    private let stream: RTMPStream
    private let videoContinuation: AsyncStream<CMSampleBuffer>.Continuation
    private let audioContinuation: AsyncStream<CMSampleBuffer>.Continuation
    private var videoTask: Task<Void, Never>?
    private var audioTask: Task<Void, Never>?
    private let serverURL: String
    private let streamKey: String
    private let videoSettings: VideoCodecSettings
    private var statusTask: Task<Void, Never>?
    private var statusTask2: Task<Void, Never>?

    /// Called on the destination's failure so the manager can flip isLive.
    var onConnectionLost: (() -> Void)?

    init(
        destination: StreamingDestination,
        streamKey: String,
        width: Int,
        height: Int,
        frameRate: Double
    ) throws {
        configureHaishinKitLogging()
        self.serverURL = destination.serverURL
        self.streamKey = streamKey
        connection = RTMPConnection()
        stream = RTMPStream(connection: connection)

        let bitrate = destination.bitrateKbps * 1000
        self.videoSettings = VideoCodecSettings(
            videoSize: CGSize(width: width, height: height),
            bitRate: bitrate,
            profileLevel: kVTProfileLevel_H264_High_AutoLevel as String,
            maxKeyFrameIntervalDuration: 2,
            isHardwareAcceleratedEnabled: true,
            expectedFrameRate: frameRate
        )

        let (videoStream, videoContinuation) = AsyncStream<CMSampleBuffer>.makeStream()
        let (audioStream, audioContinuation) = AsyncStream<CMSampleBuffer>.makeStream()
        self.videoContinuation = videoContinuation
        self.audioContinuation = audioContinuation

        let capturedStream = stream
        videoTask = Task { [weak self] in
            for await sample in videoStream {
                let diag = "[\(Date())] videoTask received sample, calling stream.append\n"
                if let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("dualcast_streaming.log") {
                    if FileManager.default.fileExists(atPath: url.path) {
                        if let fh = try? FileHandle(forWritingTo: url) { fh.seekToEndOfFile(); fh.write(diag.data(using: .utf8)!); fh.closeFile() }
                    } else {
                        try? diag.write(to: url, atomically: true, encoding: .utf8)
                    }
                }
                await capturedStream.append(sample)
                let rs = await capturedStream.readyState
                let bc = await capturedStream.info.byteCount
                let diag2 = "[\(Date())] stream.append returned, readyState=\(rs), byteCount=\(bc)\n"
                if let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("dualcast_streaming.log") {
                    if FileManager.default.fileExists(atPath: url.path) {
                        if let fh = try? FileHandle(forWritingTo: url) { fh.seekToEndOfFile(); fh.write(diag2.data(using: .utf8)!); fh.closeFile() }
                    } else {
                        try? diag2.write(to: url, atomically: true, encoding: .utf8)
                    }
                }
            }
        }
        audioTask = Task { for await sample in audioStream { await capturedStream.append(sample) } }
    }

    func start() async throws {
        try await stream.setVideoSettings(videoSettings)
        try await stream.setAudioSettings(AudioCodecSettings(bitRate: 160_000, sampleRate: 48_000))
        let connectResponse = try await connection.connect(serverURL)
        try rejectIfNeeded(connectResponse, operation: "connect")
        let publishResponse = try await stream.publish(streamKey)
        try rejectIfNeeded(publishResponse, operation: "publish")
        // Give HaishinKit's internal Tasks time to start consuming the
        // videoInputStream before we return; otherwise the first NDI frames
        // arrive before videoInputContinuation is set and are silently lost.
        try? await Task.sleep(for: .seconds(2.0))
        let diag = "[\(Date())] \(serverURL) publish accepted: \(publishResponse.status?.code ?? "nil")\n"
        if let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("dualcast_streaming.log") {
            if FileManager.default.fileExists(atPath: url.path) {
                if let fh = try? FileHandle(forWritingTo: url) { fh.seekToEndOfFile(); fh.write(diag.data(using: .utf8)!); fh.closeFile() }
            } else {
                try? diag.write(to: url, atomically: true, encoding: .utf8)
            }
        }
        // Watch the connection's status stream so we detect silent drops (bad
        // key, server rejection, network loss) instead of showing stale "Live".
        statusTask = Task { [weak self] in
            guard let self else { return }
            // Poll the connected flag: HaishinKit closes the connection on the
            // server side without notifying the publisher, so the status stream
            // alone isn't enough.
            var pollCount = 0
            while !Task.isCancelled {
                let isConnected = await self.connection.connected
                let byteCount = await self.stream.info.byteCount
                let diag = "[\(Date())] poll #\(pollCount) connected=\(isConnected) byteCount=\(byteCount)\n"
                if let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("dualcast_streaming.log") {
                    if FileManager.default.fileExists(atPath: url.path) {
                        if let fh = try? FileHandle(forWritingTo: url) { fh.seekToEndOfFile(); fh.write(diag.data(using: .utf8)!); fh.closeFile() }
                    } else {
                        try? diag.write(to: url, atomically: true, encoding: .utf8)
                    }
                }
                if !isConnected {
                    let diag2 = "[\(Date())] connection dropped (connected=false)\n"
                    if let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("dualcast_streaming.log") {
                        if FileManager.default.fileExists(atPath: url.path) {
                            if let fh = try? FileHandle(forWritingTo: url) { fh.seekToEndOfFile(); fh.write(diag2.data(using: .utf8)!); fh.closeFile() }
                        } else {
                            try? diag2.write(to: url, atomically: true, encoding: .utf8)
                        }
                    }
                    await MainActor.run { self.onConnectionLost?() }
                    return
                }
                pollCount += 1
                try? await Task.sleep(for: .seconds(2))
            }
        }
        // Also consume the status stream for server-side error messages.
        statusTask2 = Task { [weak self] in
            guard let self else { return }
            let diag0 = "[\(Date())] statusTask2 started for \(self.serverURL)\n"
            if let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("dualcast_streaming.log") {
                if FileManager.default.fileExists(atPath: url.path) {
                    if let fh = try? FileHandle(forWritingTo: url) { fh.seekToEndOfFile(); fh.write(diag0.data(using: .utf8)!); fh.closeFile() }
                } else {
                    try? diag0.write(to: url, atomically: true, encoding: .utf8)
                }
            }
            for await status in await self.connection.status {
                let diag = "[\(Date())] \(self.serverURL) STATUS: \(status.level) \(status.code) \(status.description)\n"
                if let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("dualcast_streaming.log") {
                    if FileManager.default.fileExists(atPath: url.path) {
                        if let fh = try? FileHandle(forWritingTo: url) { fh.seekToEndOfFile(); fh.write(diag.data(using: .utf8)!); fh.closeFile() }
                    } else {
                        try? diag.write(to: url, atomically: true, encoding: .utf8)
                    }
                }
                if status.level == "error" {
                    await MainActor.run { self.onConnectionLost?() }
                    return
                }
            }
            let diagEnd = "[\(Date())] \(self.serverURL) status stream ended\n"
            if let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("dualcast_streaming.log") {
                if FileManager.default.fileExists(atPath: url.path) {
                    if let fh = try? FileHandle(forWritingTo: url) { fh.seekToEndOfFile(); fh.write(diagEnd.data(using: .utf8)!); fh.closeFile() }
                } else {
                    try? diagEnd.write(to: url, atomically: true, encoding: .utf8)
                }
            }
        }
    }

    /// HaishinKit reports some RTMP rejections (bad key, wrong server) in the
    /// response status rather than by throwing.
    private func rejectIfNeeded(_ response: RTMPResponse, operation: String) throws {
        guard let status = response.status else { return }
        let diag = "[\(Date())] \(serverURL) \(operation) response: \(status.level) \(status.code) \(status.description)\n"
        if let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("dualcast_streaming.log") {
            if FileManager.default.fileExists(atPath: url.path) {
                if let fh = try? FileHandle(forWritingTo: url) { fh.seekToEndOfFile(); fh.write(diag.data(using: .utf8)!); fh.closeFile() }
            } else {
                try? diag.write(to: url, atomically: true, encoding: .utf8)
            }
        }
        guard status.level == "error" else { return }
        throw StreamingManager.StreamingError.rtmpRejected(
            "\(operation) rejected: \(status.code) — \(status.description)"
        )
    }

    func stop() async {
        statusTask?.cancel()
        statusTask = nil
        statusTask2?.cancel()
        statusTask2 = nil
        videoContinuation.finish()
        audioContinuation.finish()
        videoTask?.cancel()
        audioTask?.cancel()
        videoTask = nil
        audioTask = nil
        _ = try? await stream.close()
        _ = try? await connection.close()
    }

    func enqueue(video sample: CMSampleBuffer) {
        let diag = "[\(Date())] enqueue(video) called, continuation active\n"
        if let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("dualcast_streaming.log") {
            if FileManager.default.fileExists(atPath: url.path) {
                if let fh = try? FileHandle(forWritingTo: url) { fh.seekToEndOfFile(); fh.write(diag.data(using: .utf8)!); fh.closeFile() }
            } else {
                try? diag.write(to: url, atomically: true, encoding: .utf8)
            }
        }
        videoContinuation.yield(sample)
    }
    func enqueue(audio sample: CMSampleBuffer) { audioContinuation.yield(sample) }
}

// MARK: - Thread-safe fan-out

/// Holds the live engines outside the main actor so NDI capture threads can
/// enqueue samples without hop stalls. Reads/writes are protected by a lock.
private final class StreamFanout: @unchecked Sendable {
    private let lock = NSLock()
    private var engines: [UUID: DestinationEngine] = [:]
    private var starting: Set<UUID> = []
    private(set) var videoSize = CGSize(width: 1920, height: 1080)
    private(set) var frameRate = 30.0

    /// Consistent snapshot for engine creation — capture threads update these
    /// while streams are being started.
    func currentFormat() -> (size: CGSize, fps: Double) {
        lock.withLock { (videoSize, frameRate) }
    }

    func set(_ engine: DestinationEngine, for id: UUID) {
        lock.withLock { engines[id] = engine; starting.remove(id) }
    }

    func markStarting(_ id: UUID) -> Bool {
        lock.withLock {
            if engines[id] != nil || starting.contains(id) { return false }
            starting.insert(id)
            return true
        }
    }

    func cancelStarting(_ id: UUID) {
        lock.withLock { starting.remove(id) }
    }

    func remove(for id: UUID) -> DestinationEngine? {
        lock.withLock { starting.remove(id); return engines.removeValue(forKey: id) }
    }

    func contains(_ id: UUID) -> Bool {
        lock.withLock { engines[id] != nil || starting.contains(id) }
    }

    func allEngines() -> [DestinationEngine] {
        lock.withLock { Array(engines.values) }
    }

    func hasEngines() -> Bool {
        lock.withLock { !engines.isEmpty }
    }

    func updateVideoSize(_ size: CGSize) {
        lock.withLock { videoSize = size }
    }

    func updateFrameRate(_ fps: Double) {
        guard fps.isFinite, fps > 0 else { return }
        lock.withLock { frameRate = fps }
    }
}

// MARK: - Manager

@MainActor @Observable
final class StreamingManager {
    private(set) var destinations: [StreamingDestination] = []
    var lastError: String?

    private let fanout = StreamFanout()
    private let converter = NDISampleBufferConverter()

    /// Stable IDs are essential: Keychain entries are keyed by destination
    /// UUID, so freshly generated IDs on every launch would orphan keys.
    private static let twitchID = UUID(uuidString: "A1B2C3D4-0000-4000-8000-000000000001") ?? UUID()
    private static let youtubeID = UUID(uuidString: "A1B2C3D4-0000-4000-8000-000000000002") ?? UUID()

    static let defaults: [StreamingDestination] = [
        StreamingDestination(
            id: twitchID,
            name: "Twitch",
            serverURL: "rtmp://live.twitch.tv/app"
        ),
        StreamingDestination(
            id: youtubeID,
            name: "YouTube",
            serverURL: "rtmps://a.rtmps.youtube.com:443/live2"
        ),
    ]

    init() {
        if let data = UserDefaults.standard.data(forKey: "dualcast.streaming.destinations"),
           let decoded = try? JSONDecoder().decode([StreamingDestination].self, from: data) {
            // Migrate YouTube to RTMPS if it was saved with the old RTMP URL.
            destinations = decoded.map { var d = $0; d.isLive = false; d.status = "Idle"
                if d.name == "YouTube" && d.serverURL.hasPrefix("rtmp://") {
                    d.serverURL = "rtmps://a.rtmps.youtube.com:443/live2"
                }
                return d
            }
            persist()
        } else {
            destinations = Self.defaults
            persist()
        }
    }

    // MARK: Editing

    func addDestination(name: String, serverURL: String, streamKey: String, bitrateKbps: Int) throws {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedURL = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !trimmedURL.isEmpty, !streamKey.isEmpty else {
            throw StreamingError.incomplete
        }
        let destination = StreamingDestination(
            name: trimmedName,
            serverURL: trimmedURL,
            bitrateKbps: max(1000, bitrateKbps)
        )
        try StreamKeychain.set(streamKey, for: destination.id.uuidString)
        destinations.append(destination)
        persist()
    }

    func updateKey(_ key: String, for id: UUID) throws {
        guard !key.isEmpty else { throw StreamingError.incomplete }
        try StreamKeychain.set(key, for: id.uuidString)
    }

    func removeDestination(id: UUID) async {
        await stop(id: id)
        StreamKeychain.delete(for: id.uuidString)
        destinations.removeAll { $0.id == id }
        persist()
    }

    func setEnabled(_ enabled: Bool, for id: UUID) {
        guard let index = destinations.firstIndex(where: { $0.id == id }) else { return }
        destinations[index].isEnabled = enabled
        persist()
    }

    // MARK: Start / stop

    func startAll() async {
        for destination in destinations where destination.isEnabled {
            await start(id: destination.id)
        }
    }

    func stopAll() async {
        for destination in destinations { await stop(id: destination.id) }
    }

    func start(id: UUID) async {
        guard let index = destinations.firstIndex(where: { $0.id == id }),
              !fanout.contains(id) else {
            let diag = "[\(Date())] start(\(id)) skipped: index=\(index) contains=\(fanout.contains(id) ? "yes" : "no")\n"
            if let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("dualcast_streaming.log") {
                if FileManager.default.fileExists(atPath: url.path) {
                    if let fh = try? FileHandle(forWritingTo: url) { fh.seekToEndOfFile(); fh.write(diag.data(using: .utf8)!); fh.closeFile() }
                } else {
                    try? diag.write(to: url, atomically: true, encoding: .utf8)
                }
            }
            return
        }
        guard let key = StreamKeychain.get(for: id.uuidString), !key.isEmpty else {
            destinations[index].status = "No stream key"
            lastError = "Add a stream key for \(destinations[index].name) first."
            let diag = "[\(Date())] start(\(id)) no key\n"
            if let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("dualcast_streaming.log") {
                if FileManager.default.fileExists(atPath: url.path) {
                    if let fh = try? FileHandle(forWritingTo: url) { fh.seekToEndOfFile(); fh.write(diag.data(using: .utf8)!); fh.closeFile() }
                } else {
                    try? diag.write(to: url, atomically: true, encoding: .utf8)
                }
            }
            return
        }
        let diag2 = "[\(Date())] start(\(id)) key present (len=\(key.count))\n"
        if let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("dualcast_streaming.log") {
            if FileManager.default.fileExists(atPath: url.path) {
                if let fh = try? FileHandle(forWritingTo: url) { fh.seekToEndOfFile(); fh.write(diag2.data(using: .utf8)!); fh.closeFile() }
            } else {
                try? diag2.write(to: url, atomically: true, encoding: .utf8)
            }
        }
        do {
            let format = fanout.currentFormat()
            let engine = try DestinationEngine(
                destination: destinations[index],
                streamKey: key,
                width: Int(format.size.width),
                height: Int(format.size.height),
                frameRate: format.fps
            )
            let destinationID = id
            engine.onConnectionLost = { [weak self] in
                guard let self else { return }
                Task { await self.handleConnectionLost(destinationID) }
            }
            fanout.set(engine, for: id)
            destinations[index].status = "Connecting…"
            let diag = "[\(Date())] start(\(id)) calling engine.start()\n"
            if let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("dualcast_streaming.log") {
                if FileManager.default.fileExists(atPath: url.path) {
                    if let fh = try? FileHandle(forWritingTo: url) { fh.seekToEndOfFile(); fh.write(diag.data(using: .utf8)!); fh.closeFile() }
                } else {
                    try? diag.write(to: url, atomically: true, encoding: .utf8)
                }
            }
            try await engine.start()
            let diag2 = "[\(Date())] start(\(id)) engine.start() returned OK\n"
            if let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("dualcast_streaming.log") {
                if FileManager.default.fileExists(atPath: url.path) {
                    if let fh = try? FileHandle(forWritingTo: url) { fh.seekToEndOfFile(); fh.write(diag2.data(using: .utf8)!); fh.closeFile() }
                } else {
                    try? diag2.write(to: url, atomically: true, encoding: .utf8)
                }
            }
            destinations[index].status = "Live"
            destinations[index].isLive = true
            lastError = nil
            let diag3 = "[\(Date())] \(destinations[index].name) started OK, key len=\(key.count)\n"
            if let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("dualcast_streaming.log") {
                if FileManager.default.fileExists(atPath: url.path) {
                    if let fh = try? FileHandle(forWritingTo: url) { fh.seekToEndOfFile(); fh.write(diag3.data(using: .utf8)!); fh.closeFile() }
                } else {
                    try? diag3.write(to: url, atomically: true, encoding: .utf8)
                }
            }
        } catch {
            _ = fanout.remove(for: id)
            destinations[index].status = "Failed: \(error.localizedDescription)"
            destinations[index].isLive = false
            lastError = "\(destinations[index].name): \(error.localizedDescription)"
            let diag = "[\(Date())] start(\(id)) FAILED: \(error.localizedDescription)\n"
            if let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("dualcast_streaming.log") {
                if FileManager.default.fileExists(atPath: url.path) {
                    if let fh = try? FileHandle(forWritingTo: url) { fh.seekToEndOfFile(); fh.write(diag.data(using: .utf8)!); fh.closeFile() }
                } else {
                    try? diag.write(to: url, atomically: true, encoding: .utf8)
                }
            }
        }
    }

    func stop(id: UUID) async {
        guard let engine = fanout.remove(for: id) else { return }
        await engine.stop()
        guard let index = destinations.firstIndex(where: { $0.id == id }) else { return }
        destinations[index].status = "Idle"
        destinations[index].isLive = false
    }

    /// Connection lost after a successful publish (bad key, server rejection,
    /// network drop). Flip status so the UI never shows stale Live.
    private func handleConnectionLost(_ id: UUID) async {
        guard let engine = fanout.remove(for: id) else { return }
        await engine.stop()
        guard let index = destinations.firstIndex(where: { $0.id == id }) else { return }
        destinations[index].status = "Disconnected"
        destinations[index].isLive = false
        lastError = "\(destinations[index].name): connection dropped by server."
    }

    // MARK: Frame ingestion (capture threads, nonisolated via continuation)

    nonisolated func publish(video frame: UnsafePointer<NDIlib_video_frame_v2_t>) {
        fanout.updateVideoSize(CGSize(
            width: Int(ndilib_video_width(frame)),
            height: Int(ndilib_video_height(frame))
        ))
        let fpsNumerator = Int(frame.pointee.frame_rate_N)
        let fpsDenominator = Int(frame.pointee.frame_rate_D)
        if fpsNumerator > 0, fpsDenominator > 0 {
            fanout.updateFrameRate(Double(fpsNumerator) / Double(fpsDenominator))
        }
        // Converting every frame to a CMSampleBuffer is expensive. Only do it
        // when at least one RTMP destination is actually publishing.
        guard fanout.hasEngines(), let sample = converter.videoSample(from: frame) else { return }
        let diag = "[\(Date())] publish(video): hasEngines=\(fanout.hasEngines()) count=\(fanout.allEngines().count)\n"
        if let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("dualcast_streaming.log") {
            if FileManager.default.fileExists(atPath: url.path) {
                if let fh = try? FileHandle(forWritingTo: url) { fh.seekToEndOfFile(); fh.write(diag.data(using: .utf8)!); fh.closeFile() }
            } else {
                try? diag.write(to: url, atomically: true, encoding: .utf8)
            }
        }
        for engine in fanout.allEngines() { engine.enqueue(video: sample) }
    }

    nonisolated func publish(audio frame: UnsafePointer<NDIlib_audio_frame_v3_t>) {
        guard fanout.hasEngines(), let sample = converter.audioSample(from: frame) else { return }
        for engine in fanout.allEngines() { engine.enqueue(audio: sample) }
    }

    // MARK: Persistence

    private func persist() {
        guard let data = try? JSONEncoder().encode(destinations) else { return }
        UserDefaults.standard.set(data, forKey: "dualcast.streaming.destinations")
    }

    enum StreamingError: LocalizedError {
        case incomplete
        case rtmpRejected(String)
        var errorDescription: String? {
            switch self {
            case .incomplete: return "Name, server URL and stream key are all required."
            case .rtmpRejected(let message): return message
            }
        }
    }
}
