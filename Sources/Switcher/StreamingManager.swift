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
import Observation
import RTMPHaishinKit
import VideoToolbox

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

    init(
        destination: StreamingDestination,
        streamKey: String,
        width: Int,
        height: Int,
        frameRate: Double
    ) throws {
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
        videoTask = Task { for await sample in videoStream { await capturedStream.append(sample) } }
        audioTask = Task { for await sample in audioStream { await capturedStream.append(sample) } }
    }

    func start() async throws {
        try await stream.setVideoSettings(videoSettings)
        try await stream.setAudioSettings(AudioCodecSettings(bitRate: 160_000, sampleRate: 48_000))
        let connectResponse = try await connection.connect(serverURL)
        try rejectIfNeeded(connectResponse, operation: "connect")
        let publishResponse = try await stream.publish(streamKey)
        try rejectIfNeeded(publishResponse, operation: "publish")
    }

    /// HaishinKit reports some RTMP rejections (bad key, wrong server) in the
    /// response status rather than by throwing.
    private func rejectIfNeeded(_ response: RTMPResponse, operation: String) throws {
        guard let status = response.status, status.level == "error" else { return }
        throw StreamingManager.StreamingError.rtmpRejected(
            "\(operation) rejected: \(status.code) — \(status.description)"
        )
    }

    func stop() async {
        videoContinuation.finish()
        audioContinuation.finish()
        videoTask?.cancel()
        audioTask?.cancel()
        videoTask = nil
        audioTask = nil
        _ = try? await stream.close()
        _ = try? await connection.close()
    }

    func enqueue(video sample: CMSampleBuffer) { videoContinuation.yield(sample) }
    func enqueue(audio sample: CMSampleBuffer) { audioContinuation.yield(sample) }
}

// MARK: - Thread-safe fan-out

/// Holds the live engines outside the main actor so NDI capture threads can
/// enqueue samples without hop stalls. Reads/writes are protected by a lock.
private final class StreamFanout: @unchecked Sendable {
    private let lock = NSLock()
    private var engines: [UUID: DestinationEngine] = [:]
    private(set) var videoSize = CGSize(width: 1920, height: 1080)
    private(set) var frameRate = 30.0

    /// Consistent snapshot for engine creation — capture threads update these
    /// while streams are being started.
    func currentFormat() -> (size: CGSize, fps: Double) {
        lock.withLock { (videoSize, frameRate) }
    }

    func set(_ engine: DestinationEngine, for id: UUID) {
        lock.withLock { engines[id] = engine }
    }

    func remove(for id: UUID) -> DestinationEngine? {
        lock.withLock { engines.removeValue(forKey: id) }
    }

    func contains(_ id: UUID) -> Bool {
        lock.withLock { engines[id] != nil }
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
            serverURL: "rtmp://a.rtmp.youtube.com/live2"
        ),
    ]

    init() {
        if let data = UserDefaults.standard.data(forKey: "dualcast.streaming.destinations"),
           let decoded = try? JSONDecoder().decode([StreamingDestination].self, from: data) {
            destinations = decoded.map { var d = $0; d.isLive = false; d.status = "Idle"; return d }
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
              !fanout.contains(id) else { return }
        guard let key = StreamKeychain.get(for: id.uuidString), !key.isEmpty else {
            destinations[index].status = "No stream key"
            lastError = "Add a stream key for \(destinations[index].name) first."
            return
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
            fanout.set(engine, for: id)
            destinations[index].status = "Connecting…"
            try await engine.start()
            destinations[index].status = "Live"
            destinations[index].isLive = true
            lastError = nil
        } catch {
            _ = fanout.remove(for: id)
            destinations[index].status = "Failed: \(error.localizedDescription)"
            destinations[index].isLive = false
            lastError = "\(destinations[index].name): \(error.localizedDescription)"
        }
    }

    func stop(id: UUID) async {
        guard let engine = fanout.remove(for: id) else { return }
        await engine.stop()
        guard let index = destinations.firstIndex(where: { $0.id == id }) else { return }
        destinations[index].status = "Idle"
        destinations[index].isLive = false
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
