//
//  SwitcherContentView.swift
//  DualCast Switcher
//
//  Control surface: two input slots with live previews and programme state,
//  source pickers, output (relay) status, stream destinations and hotkey hints.
//  ON AIR is reserved for actual RTMP streaming, never for relay/tally state.
//

import SwiftUI

struct SwitcherContentView: View {
    @Environment(SwitcherManager.self) private var manager
    @StateObject private var cameraManager = CameraExtensionManager.shared
    @State private var showingAddDestination = false
    @State private var newName = ""
    @State private var newServer = ""
    @State private var newKey = ""
    @State private var newBitrate = "6000"
    @State private var editingDestination: StreamingDestination?
    @State private var editingKey = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            virtualCameraBanner
            syphonBanner
            virtualAudioBanner

            if !manager.ndiAvailable {
                Label("NDI library unavailable.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.white)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(.red))
            }
            if let error = manager.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.white)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 8).fill(.orange))
            }

            HStack(spacing: 14) {
                SlotCardView(
                    slot: 0,
                    title: "Slot A",
                    hotkeyLabel: SwitcherManager.hotkeyLabels[0],
                    manager: manager
                )
                SlotCardView(
                    slot: 1,
                    title: "Slot B",
                    hotkeyLabel: SwitcherManager.hotkeyLabels[1],
                    manager: manager
                )
            }

            controls
            Divider()
            streamingSection
            Divider()
            footer
        }
        .padding(18)
        .frame(minWidth: 720)
        .overlay {
            if manager.isOnAir {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(.red, lineWidth: 3)
                    .padding(1)
                    .allowsHitTesting(false)
            }
        }
        .background(
            OnAirTitlebarAccessor(onAir: manager.isOnAir)
                .allowsHitTesting(false)
        )
        .sheet(isPresented: $showingAddDestination) { addDestinationSheet }
        .sheet(item: $editingDestination) { destination in editKeySheet(for: destination) }
    }

    private var virtualCameraBanner: some View {
        HStack {
            Image(systemName: "video.fill")
                .foregroundStyle(.blue)
            VStack(alignment: .leading, spacing: 2) {
                Text("Virtual Cameras")
                    .font(.callout.weight(.semibold))
                Text("Exposes Slot A and Slot B to OBS as separate webcams")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Button(cameraManager.activationState == .activated ? "Activated" : "Activate Cameras") {
                    cameraManager.activate()
                }
                .disabled(cameraManager.activationState == .activated || cameraManager.activationState == .activating)
                if let error = cameraManager.lastError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                        .frame(maxWidth: 280, alignment: .trailing)
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
    }

    private var syphonBanner: some View {
        HStack {
            Image(systemName: "rectangle.on.rectangle")
                .foregroundStyle(.purple)
            VStack(alignment: .leading, spacing: 2) {
                Text("Syphon Output")
                    .font(.callout.weight(.semibold))
                Text(manager.syphonEnabled
                     ? (manager.syphonHasClients > 0
                        ? "Active — \(manager.syphonHasClients) client\(manager.syphonHasClients == 1 ? "" : "s") connected"
                        : "Active — waiting for clients")
                     : "Publish the active slot to Syphon-compatible apps")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(manager.syphonEnabled ? "Stop" : "Start") {
                manager.toggleSyphon()
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
    }

    private var virtualAudioBanner: some View {
        VStack(spacing: 8) {
            HStack {
                Image(systemName: "speaker.wave.2.fill")
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Virtual Audio")
                        .font(.callout.weight(.semibold))
                    Text("Routes the active slot's NDI audio to a system audio device")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Copy Install Command") {
                    let command = "cd \"/Users/shootymax/GitHub/Active Work/FUSV/DualCast\" && sudo ./Scripts/install-audio-driver.sh"
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(command, forType: .string)
                }
                // NB: no .help() tooltips here — the SwiftUI TooltipBridge
                // dynamic-tooltip path crashes this app on macOS 27 (SIGSEGV
                // in MainActor.assumeIsolated during NSTrackingArea mouse
                // entry) whenever the pointer hovers a help-bearing control.
            }

            Divider()

            HStack(spacing: 10) {
                Image(systemName: "waveform.circle.fill")
                    .foregroundStyle(manager.appAudioEnabled ? Color.accentColor : Color.secondary)
                Button {
                    manager.appAudioEnabled.toggle()
                } label: {
                    Text(manager.appAudioEnabled
                         ? "App Audio Source: ON"
                         : "App Audio Source: OFF")
                }
                .buttonStyle(.bordered)
                Text("— pick “DualCast Switcher” under Meld/OBS Application Audio")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
    }

    private var header: some View {
        HStack {
            Image(systemName: "rectangle.2.swap")
                .font(.title)
            VStack(alignment: .leading, spacing: 2) {
                Text("DualCast Switcher").font(.title2).bold()
                Text("Relays the active input as a single NDI output")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if manager.isRunning {
                if manager.isOnAir {
                    badge("ON AIR", .red)
                } else if manager.outputOnProgram {
                    badge("PROGRAM", .accentColor)
                } else if manager.outputOnPreview {
                    badge("PREVIEW", .green)
                }
                Label(
                    "\(manager.outputReceivers) receiver\(manager.outputReceivers == 1 ? "" : "s")",
                    systemImage: "antenna.radiowaves.left.and.right"
                )
                .foregroundStyle(manager.outputReceivers > 0 ? .green : .secondary)
            }
        }
    }

    private var controls: some View {
        HStack {
            Button {
                manager.toggleSlot()
            } label: {
                Label("Toggle (\(SwitcherManager.toggleHotkeyLabel))", systemImage: "arrow.left.arrow.right")
            }
            .disabled(!manager.isRunning)

            Spacer()

            Text("Output NDI name:")
                .font(.callout)
                .foregroundStyle(.secondary)
            TextField("Output name", text: Binding(
                get: { manager.outputName },
                set: { manager.outputName = $0 }
            ))
                .textFieldStyle(.roundedBorder)
                .frame(width: 220)
                .disabled(manager.isRunning)

            if manager.isRunning {
                Button("Stop", role: .destructive) {
                    Task { await manager.stop() }
                }
            } else {
                Button("Start") {
                    Task { await manager.start() }
                }
                .disabled(!manager.ndiAvailable)
            }
        }
    }

    private var streamingSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Stream Destinations", systemImage: "broadcast")
                    .font(.headline)
                Spacer()
                Button("Start All") { Task { await manager.streaming.startAll() } }
                    .disabled(!manager.isRunning)
                Button("Stop All") { Task { await manager.streaming.stopAll() } }
            }

            ForEach(manager.streaming.destinations) { destination in
                HStack(spacing: 8) {
                    Toggle("", isOn: Binding(
                        get: { destination.isEnabled },
                        set: { manager.streaming.setEnabled($0, for: destination.id) }
                    ))
                    .toggleStyle(.checkbox)
                    .labelsHidden()

                    VStack(alignment: .leading, spacing: 1) {
                        Text(destination.name).font(.callout.weight(.semibold))
                        Text(destination.serverURL).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(destination.status)
                        .font(.caption)
                        .foregroundStyle(destination.isLive ? .green : .secondary)
                    Button {
                        editingKey = ""
                        editingDestination = destination
                    } label: {
                        Image(systemName: "key.fill")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    if destination.isLive {
                        Button("Stop") { Task { await manager.streaming.stop(id: destination.id) } }
                    } else {
                        Button("Start") { Task { await manager.streaming.start(id: destination.id) } }
                            .disabled(!manager.isRunning)
                    }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .controlBackgroundColor)))
            }

            if let error = manager.streaming.lastError {
                Text(error).font(.caption).foregroundStyle(.red)
            }

            Button("Add Destination") { showingAddDestination = true }
                .font(.caption)
        }
    }

    private var addDestinationSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Stream Destination").font(.title3.bold())
            TextField("Name (e.g. Twitch)", text: $newName)
            TextField("RTMP server URL", text: $newServer)
            SecureField("Stream key (stored in Keychain)", text: $newKey)
            TextField("Bitrate kbps", text: $newBitrate)
            HStack {
                Spacer()
                Button("Cancel") { showingAddDestination = false }
                Button("Add") {
                    do {
                        try manager.streaming.addDestination(
                            name: newName,
                            serverURL: newServer,
                            streamKey: newKey,
                            bitrateKbps: Int(newBitrate) ?? 6000
                        )
                        newName = ""; newServer = ""; newKey = ""
                        showingAddDestination = false
                    } catch {
                        manager.streaming.lastError = error.localizedDescription
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(newName.isEmpty || newServer.isEmpty || newKey.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private func editKeySheet(for destination: StreamingDestination) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Stream Key — \(destination.name)").font(.title3.bold())
            Text(destination.serverURL)
                .font(.caption)
                .foregroundStyle(.secondary)
            SecureField("New stream key (stored in Keychain)", text: $editingKey)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { editingDestination = nil }
                Button("Save") {
                    do {
                        try manager.streaming.updateKey(editingKey, for: destination.id)
                        manager.streaming.lastError = nil
                        editingDestination = nil
                    } catch {
                        manager.streaming.lastError = error.localizedDescription
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(editingKey.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Stream Deck setup: add “Hotkey” actions ⌃⌥⌘1 (Slot A) and ⌃⌥⌘2 (Slot B) — they work globally, no plugin needed.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("OBS: add “\(manager.outputName)” as an NDI source (or select a virtual camera); switching happens upstream here.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func badge(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.caption.bold())
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Capsule().fill(color))
            .foregroundStyle(.white)
    }
}

// MARK: - Slot card

private struct SlotCardView: View {
    let slot: Int
    let title: String
    let hotkeyLabel: String
    @Bindable var manager: SwitcherManager

    private var isActive: Bool { manager.isRunning && manager.activeSlot == slot }
    private var selectedName: String {
        get { manager.slotSourceNames[slot] }
        nonmutating set { manager.slotSourceNames[slot] = newValue }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.headline)
                Text(hotkeyLabel)
                    .font(.caption.monospaced())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(RoundedRectangle(cornerRadius: 4).fill(.secondary.opacity(0.2)))
                Spacer()
                if isActive {
                    Text("PROGRAM")
                        .font(.caption.bold())
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor))
                        .foregroundStyle(.white)
                }
            }

            previewView

            Picker("Source", selection: Binding(get: { selectedName }, set: { selectedName = $0 })) {
                Text("Not assigned").tag("")
                if !selectedName.isEmpty && !manager.discoveredSources.contains(where: { $0.name == selectedName }) {
                    Text(selectedName).tag(selectedName)
                }
                ForEach(manager.discoveredSources, id: \.name) { source in
                    Text(source.shortName).tag(source.name)
                }
            }
            .labelsHidden()
            .disabled(manager.isRunning)

            HStack(spacing: 8) {
                statusDot
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Select") {
                    manager.selectSlot(slot)
                }
                .disabled(!manager.isRunning || isActive)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(isActive ? Color.accentColor.opacity(0.9) : Color.clear, lineWidth: 2)
        )
    }

    private var previewView: some View {
        Group {
            if let image = manager.previews[slot] {
                Image(decorative: image, scale: 1.0)
                    .resizable()
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.6))
                    Image(systemName: "display.trianglebadge.exclamationmark")
                        .foregroundStyle(.white.opacity(0.6))
                }
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }

    private var statusDot: some View {
        let color: Color = {
            guard manager.isRunning else { return .gray.opacity(0.4) }
            switch manager.slotStatuses[slot] {
            case .receiving: return .green
            case .connecting: return .yellow
            case .failed: return .red
            case .idle, nil: return .gray.opacity(0.4)
            }
        }()
        return Circle().fill(color).frame(width: 8, height: 8)
    }

    private var statusText: String {
        if !manager.isRunning { return "Stopped" }
        let stats = manager.slotStats[slot]
        switch manager.slotStatuses[slot] {
        case .receiving:
            let fps = stats?.framesPerSecond ?? 0
            let frames = stats?.framesReceived ?? 0
            let base = String(format: "%.0f fps · %llu frames", fps, frames)
            return manager.slotAudioAlive[slot] == true ? base + " · 🔊" : base
        case .connecting:
            return "Connecting…"
        case .failed(let message):
            return "Failed: \(message)"
        case .idle, nil:
            return "Idle"
        }
    }
}
