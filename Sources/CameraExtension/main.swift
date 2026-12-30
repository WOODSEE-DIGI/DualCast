//
//  main.swift
//  DualCastCameraExtension
//
//  Entry point for the CoreMediaIO camera extension.
//
//  Camera registration must never depend on NDI: CMIO clients (OBS, Meld,
//  QuickTime) expect the devices to exist even when no feed is connected.
//  The blocking NDI initialisation therefore runs only after the CMIO XPC
//  service is up, on a background queue.
//
//  os_log from inside Apple's CMIO sandbox is heavily redacted/not persisted
//  (info/NSLog invisible), so progress is recorded as heartbeat files in the
//  shared app-group container, readable by the host app and by the console.
//

import CoreMediaIO
import Foundation

let milestones = DispatchQueue(label: "com.woodseedigi.DualCastCameraExtension.heartbeat")

func heartbeat(_ message: String) {
    milestones.sync {
        NSLog("[DualCastCameraExtension] %@", message)
        let line = "\(Date()): \(message)\n"
        guard
            let container = FileManager.default
                .containerURL(forSecurityApplicationGroupIdentifier: "group.com.woodseedigi.DualCast"),
            let data = line.data(using: .utf8)
        else { return }
        let url = container.appendingPathComponent("camera-extension.log")
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            handle.write(data)
        } else {
            try? data.write(to: url)
        }
    }
}

heartbeat("main launched (entry ok)")

let providerSource = CameraExtensionProviderSource()
heartbeat("provider source built \(providerSource.devices.count) camera(s)")

let provider = CMIOExtensionProvider(
    source: providerSource,
    clientQueue: nil
)
for device in providerSource.devices {
    do {
        try provider.addDevice(device)
        heartbeat("addDevice ok: \(device.localizedName)")
    } catch {
        heartbeat("addDevice FAILED: \(device.localizedName) — \(error)")
    }
}
heartbeat("provider created with \(provider.devices.count) device(s)")

CMIOExtensionProvider.startService(provider: provider)
heartbeat("startService called")

// NDI warm-up happens off the main thread so a hang or failure here cannot
// stop the cameras from appearing.
DispatchQueue.global(qos: .utility).async {
    if NDILibrary.isAvailable {
        heartbeat("NDI available: \(NDILibrary.version)")
    } else {
        heartbeat("NDI NOT available (init failed)")
    }
}

CFRunLoopRun()
