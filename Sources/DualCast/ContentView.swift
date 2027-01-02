//
//  ContentView.swift
//  DualCast
//
//  Main control surface: one scrollable list with collapsible Displays and
//  Cameras sections. Section expansion state is remembered across launches.
//

import SwiftUI

private enum SectionKey: String, CaseIterable {
    case displays = "Displays"
    case cameras = "Cameras"

    var defaultsKey: String { "dualcast.section.collapsed.\(rawValue.lowercased())" }
    var icon: String {
        switch self {
        case .displays: return "display.2"
        case .cameras: return "camera.fill"
        }
    }
}

struct ContentView: View {
    @Environment(StreamManager.self) private var manager
    @AppStorage(SectionKey.displays.defaultsKey) private var displaysCollapsed = false
    @AppStorage(SectionKey.cameras.defaultsKey) private var camerasCollapsed = false
    @State private var selectedDisplay: DisplaySelection?

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 20)
                .padding(.top, 20)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    StatusBanners(showCameraPermission: !camerasCollapsed)

                    CollapsibleSection(
                        title: SectionKey.displays.rawValue,
                        icon: SectionKey.displays.icon,
                        summary: displaysSummary,
                        isCollapsed: $displaysCollapsed
                    ) {
                        displaysContent
                    }

                    CollapsibleSection(
                        title: SectionKey.cameras.rawValue,
                        icon: SectionKey.cameras.icon,
                        summary: camerasSummary,
                        isCollapsed: $camerasCollapsed
                    ) {
                        camerasContent
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()
            controlsFooter
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
        }
        .frame(minWidth: 760, minHeight: 600)
        .sheet(item: $selectedDisplay) { selection in
            DisplayDetailView(displayID: selection.id)
                .environment(manager)
        }
    }

    // MARK: - Section content

    @ViewBuilder private var displaysContent: some View {
        @Bindable var manager = manager

        ForEach($manager.displays) { $display in
            DisplayRowView(
                display: $display,
                preview: manager.previews[display.id],
                carriesAudio: manager.audioDisplayID == display.id,
                audioLevel: manager.audioLevels[display.id] ?? 0,
                onToggleAudio: {
                    Task { await manager.setAudioDisplay(display.id) }
                },
                onOpenDetail: {
                    selectedDisplay = DisplaySelection(id: display.id)
                }
            ) {
                Task {
                    if display.isStreaming {
                        await manager.stop(id: display.id)
                    } else {
                        await manager.start(id: display.id)
                    }
                }
            }
        }

        if manager.displays.isEmpty, manager.permissionGranted, manager.ndiAvailable {
            ContentUnavailableView(
                "No Displays Found",
                systemImage: "display.2",
                description: Text("Grant screen recording permission, then refresh.")
            )
        }
    }

    @ViewBuilder private var camerasContent: some View {
        @Bindable var manager = manager

        ForEach($manager.cameras) { $camera in
            CameraRowView(
                camera: $camera,
                preview: manager.cameraPreviews[camera.id]
            ) {
                Task {
                    if camera.isStreaming {
                        await manager.stopCamera(id: camera.id)
                    } else {
                        await manager.startCamera(id: camera.id)
                    }
                }
            }
        }

        if manager.cameras.isEmpty, manager.cameraPermissionGranted {
            ContentUnavailableView(
                "No Cameras Found",
                systemImage: "camera",
                description: Text("Connect a webcam or ensure FaceTime camera is available.")
            )
        }
    }

    private var displaysSummary: String {
        let live = manager.displays.filter { $0.isStreaming }.count
        return live == 0 ? "\(manager.displays.count)"
                         : "\(manager.displays.count) · \(live) live"
    }

    private var camerasSummary: String {
        let live = manager.cameras.filter { $0.isStreaming }.count
        return live == 0 ? "\(manager.cameras.count)"
                         : "\(manager.cameras.count) · \(live) live"
    }

    // MARK: - Header

    private var header: some View {
        HStack {
            Image(systemName: "rectangle.connected.to.line.below")
                .font(.title)
            VStack(alignment: .leading, spacing: 2) {
                Text("DualCast").font(.title2).bold()
                Text("Each display is a separate NDI source on the network")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if manager.isAnyStreaming {
                Label("\(manager.streamingCount) live", systemImage: "dot.radiowaves.left.and.right")
                    .foregroundStyle(.green)
            }
        }
    }

    // MARK: - Footer + controls

    private var controlsFooter: some View {
        VStack(spacing: 12) {
            HStack {
                Button("Start All") {
                    Task { await manager.startAll() }
                }
                .controlSize(.large)
                .disabled(!manager.permissionGranted || !manager.ndiAvailable)

                Button("Stop All") {
                    Task { await manager.stopAll() }
                }
                .controlSize(.large)
                .disabled(!manager.isAnyStreaming)

                Spacer()

                Button {
                    Task { await manager.refresh() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
            }

            HStack(spacing: 20) {
                @Bindable var manager = manager
                Toggle("Hide desktop items", isOn: $manager.hideDesktopItems)
                    .help("Exclude Finder's desktop icon layer from captured displays; normal Finder windows stay visible.")
                Toggle("Hide DualCast", isOn: $manager.hideSelf)
                    .help("Exclude DualCast's own windows from captured displays.")
                Spacer()
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            HStack {
                Text("NDI \(manager.ndiVersion)")
                Text("·")
                Text("Receivers see sources as “\(ProcessInfo.processInfo.hostName) (name)”")
                Spacer()

                @Bindable var manager = manager
                Picker("Quality", selection: $manager.streamQuality) {
                    ForEach(StreamManager.StreamQuality.allCases) { quality in
                        Text(quality.rawValue).tag(quality)
                    }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .help("Max output resolution per source. Lower values cut bandwidth ~2x per step — use 1080p/720p over Wi-Fi.")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Collapsible section

private struct CollapsibleSection<Content: View>: View {
    let title: String
    let icon: String
    let summary: String
    @Binding var isCollapsed: Bool
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isCollapsed.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 12)
                    Image(systemName: icon)
                        .foregroundStyle(.secondary)
                    Text(title)
                        .font(.headline)
                    Text(summary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .contentShape(Rectangle())
                .padding(.vertical, 4)
            }
            .buttonStyle(.plain)
            .help(isCollapsed ? "Expand \(title)" : "Collapse \(title)")

            if !isCollapsed {
                content
            }
        }
    }
}

// MARK: - Status banners

private struct StatusBanners: View {
    @Environment(StreamManager.self) private var manager
    let showCameraPermission: Bool

    var body: some View {
        VStack(spacing: 12) {
            if !manager.ndiAvailable {
                Banner(text: "NDI library unavailable. Install with: brew install --cask libndi", color: .red)
            } else if !manager.permissionGranted {
                PermissionBanner(camera: false)
            } else if showCameraPermission, !manager.cameraPermissionGranted {
                PermissionBanner(camera: true)
            }

            if let error = manager.globalError, manager.ndiAvailable, manager.permissionGranted {
                Banner(text: error, color: .orange)
            }
        }
    }
}

private struct Banner: View {
    let text: String
    let color: Color

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .font(.callout)
            .foregroundStyle(.white)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(color))
    }
}

private struct PermissionBanner: View {
    @Environment(StreamManager.self) private var manager
    let camera: Bool

    var body: some View {
        HStack {
            Label(
                camera ? "Camera access required" : "Screen recording permission required",
                systemImage: "exclamationmark.shield"
            )
            .foregroundStyle(.white)
            Spacer()
            Button("Grant Access…") {
                Task {
                    if camera {
                        await manager.requestCameraPermission()
                    } else {
                        await manager.requestPermission()
                    }
                }
            }
            Button("Open Settings") {
                if let url = URL(
                    string: camera
                        ? "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"
                        : "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
                ) {
                    NSWorkspace.shared.open(url)
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange))
    }
}

// MARK: - Display row

private struct DisplayRowView: View {
    @Binding var display: StreamManager.DisplayItem
    let preview: CGImage?
    let carriesAudio: Bool
    let audioLevel: Float
    let onToggleAudio: () -> Void
    let onOpenDetail: () -> Void
    let onToggleStreaming: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            previewView

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Toggle(isOn: $display.isEnabled) {
                        Text(display.name).font(.headline)
                    }
                    .toggleStyle(.checkbox)
                    .disabled(display.isStreaming)

                    Button(action: onToggleAudio) {
                        Image(systemName: carriesAudio ? "speaker.wave.2.fill" : "speaker.slash")
                            .foregroundStyle(carriesAudio ? Color.accentColor : Color.secondary)
                    }
                    .buttonStyle(.borderless)
                    .help(carriesAudio
                          ? "System audio rides this stream — tap to move it off"
                          : "Attach system audio to this stream")

                    Spacer()

                    Button(action: onOpenDetail) {
                        Label("Settings", systemImage: "slider.horizontal.3")
                    }
                    .buttonStyle(.borderless)
                    .help("Open settings for this display")

                    if display.stats.onProgram {
                        badge("LIVE", .red)
                    } else if display.stats.onPreview {
                        badge("PREVIEW", .green)
                    }
                }

                Text("\(display.nativeWidth)×\(display.nativeHeight) → \(display.stats.outputWidth)×\(display.stats.outputHeight)")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack {
                    Text("NDI name:")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    TextField("Source name", text: $display.ndiName)
                        .textFieldStyle(.roundedBorder)
                        .disabled(display.isStreaming)
                }

                HStack(spacing: 12) {
                    Circle()
                        .fill(display.isStreaming ? Color.green : Color.gray.opacity(0.4))
                        .frame(width: 8, height: 8)

                    if display.isStreaming {
                        Text(String(format: "%.0f fps", display.stats.framesPerSecond))
                        Text("·")
                        Text("\(display.stats.framesSent) frames")
                        Text("·")
                        Text(display.stats.connections == 1
                             ? "1 receiver"
                             : "\(display.stats.connections) receivers")
                    } else {
                        Text("Not streaming").foregroundStyle(.secondary)
                    }

                    Spacer()

                    Button(display.isStreaming ? "Stop" : "Start", action: onToggleStreaming)
                        .disabled(!display.isEnabled && !display.isStreaming)
                }
                .font(.callout)

                if carriesAudio {
                    HStack(spacing: 6) {
                        Image(systemName: "waveform")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        GeometryReader { geometry in
                            ZStack(alignment: .leading) {
                                Capsule().fill(.quaternary)
                                Capsule()
                                    .fill(audioLevel > 0.8 ? Color.red : (audioLevel > 0.5 ? Color.yellow : Color.green))
                                    .frame(width: max(2, geometry.size.width * CGFloat(min(audioLevel, 1))))
                            }
                        }
                        .frame(height: 6)
                        Text("48 kHz stereo")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                if let error = display.error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(display.stats.onProgram ? Color.red : Color.clear, lineWidth: 2)
        )
    }

    private var previewView: some View {
        Group {
            if let preview {
                Image(decorative: preview, scale: 1.0)
                    .resizable()
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.6))
                    Image(systemName: display.isStreaming ? "dot.radiowaves.left.and.right" : "display")
                        .foregroundStyle(.white.opacity(0.7))
                }
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
            }
        }
        .frame(width: 160)
        .clipShape(RoundedRectangle(cornerRadius: 6))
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

// MARK: - Camera row

private struct CameraRowView: View {
    @Binding var camera: StreamManager.CameraItem
    let preview: CGImage?
    let onToggleStreaming: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            previewView

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Toggle(isOn: $camera.isEnabled) {
                        Text(camera.name).font(.headline)
                    }
                    .toggleStyle(.checkbox)
                    .disabled(camera.isStreaming)

                    Spacer()

                    if camera.stats.onProgram {
                        badge("LIVE", .red)
                    } else if camera.stats.onPreview {
                        badge("PREVIEW", .green)
                    }
                }

                HStack {
                    Text("NDI name:")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    TextField("Source name", text: $camera.ndiName)
                        .textFieldStyle(.roundedBorder)
                        .disabled(camera.isStreaming)
                }

                HStack(spacing: 12) {
                    Circle()
                        .fill(camera.isStreaming ? Color.green : Color.gray.opacity(0.4))
                        .frame(width: 8, height: 8)

                    if camera.isStreaming {
                        Text(String(format: "%.0f fps", camera.stats.framesPerSecond))
                        Text("·")
                        Text("\(camera.stats.framesSent) frames")
                        Text("·")
                        Text(camera.stats.connections == 1
                             ? "1 receiver"
                             : "\(camera.stats.connections) receivers")
                    } else {
                        Text("Not streaming").foregroundStyle(.secondary)
                    }

                    Spacer()

                    Button(camera.isStreaming ? "Stop" : "Start", action: onToggleStreaming)
                        .disabled(!camera.isEnabled && !camera.isStreaming)
                }
                .font(.callout)

                if let error = camera.error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(camera.stats.onProgram ? Color.red : Color.clear, lineWidth: 2)
        )
    }

    private var previewView: some View {
        Group {
            if let preview {
                Image(decorative: preview, scale: 1.0)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.6))
                    Image(systemName: camera.isStreaming ? "dot.radiowaves.left.and.right" : "camera")
                        .foregroundStyle(.white.opacity(0.7))
                }
            }
        }
        .frame(width: 160, height: 90)
        .clipShape(RoundedRectangle(cornerRadius: 6))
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

// MARK: - Per-display detail page

private struct DisplaySelection: Identifiable {
    let id: CGDirectDisplayID
}

private struct DisplayDetailView: View {
    @Environment(StreamManager.self) private var manager
    @Environment(\.dismiss) private var dismiss
    let displayID: CGDirectDisplayID

    private var displayIndex: Int? {
        manager.displays.firstIndex(where: { $0.id == displayID })
    }

    var body: some View {
        Group {
            if let index = displayIndex {
                @Bindable var manager = manager
                detail(for: $manager.displays[index])
            } else {
                ContentUnavailableView("Display Not Found", systemImage: "display.2")
            }
        }
        .frame(minWidth: 560, minHeight: 520)
    }

    @ViewBuilder
    private func detail(for display: Binding<StreamManager.DisplayItem>) -> some View {
        let item = display.wrappedValue
        let carriesAudio = manager.audioDisplayID == item.id
        let gain = item.audioGain
        let db = gain > 0 ? String(format: "%+.1f dB", 20 * log10(gain)) : "-∞ dB"

        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Image(systemName: "display.2").font(.title)
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name).font(.title2).bold()
                    Text("NDI source: \(item.ndiName)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }

            Divider()

            if let preview = manager.previews[item.id] {
                Image(decorative: preview, scale: 1.0)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxHeight: 240)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(.quaternary))
            } else {
                RoundedRectangle(cornerRadius: 8)
                    .fill(.black.opacity(0.5))
                    .frame(height: 180)
                    .overlay(Text("No preview").foregroundStyle(.secondary))
            }

            HStack(spacing: 16) {
                Label(item.isStreaming ? "Streaming" : "Not streaming",
                      systemImage: item.isStreaming ? "dot.radiowaves.left.and.right" : "pause.circle")
                    .foregroundStyle(item.isStreaming ? .green : .secondary)
                Text("\(item.nativeWidth)×\(item.nativeHeight) → \(item.stats.outputWidth)×\(item.stats.outputHeight)")
                    .foregroundStyle(.secondary)
                if item.isStreaming {
                    Text(String(format: "%.0f fps · %d frames · %d receivers",
                                item.stats.framesPerSecond, item.stats.framesSent, item.stats.connections))
                        .foregroundStyle(.secondary)
                }
            }
            .font(.callout)

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                Text("Audio").font(.headline)

                Toggle("Carry system audio on this display's stream", isOn: Binding(
                    get: { carriesAudio },
                    set: { _ in Task { await manager.setAudioDisplay(item.id) } }
                ))
                .disabled(!carriesAudio && manager.audioDisplayID != nil && !item.isStreaming)

                HStack(spacing: 12) {
                    Text("Gain").foregroundStyle(.secondary)
                    Slider(value: Binding(
                        get: { Double(gain) },
                        set: { manager.setAudioGain(for: item.id, gain: Float($0)) }
                    ), in: 0...4, step: 0.05)
                    Text(db)
                        .font(.callout.monospacedDigit())
                        .frame(width: 76, alignment: .trailing)
                }
                .disabled(!carriesAudio)

                Text("Applies to this display's system audio before NDI send. Live — no restart needed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)

            HStack {
                if let error = item.error {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(.orange)
                }
                Spacer()
                Button(item.isStreaming ? "Stop" : "Start") {
                    Task {
                        if item.isStreaming {
                            await manager.stop(id: item.id)
                        } else {
                            await manager.start(id: item.id)
                        }
                    }
                }
                .controlSize(.large)
                .disabled(!item.isEnabled && !item.isStreaming)
            }
        }
        .padding(24)
    }
}
