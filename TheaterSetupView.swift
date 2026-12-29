import AppKit
import SwiftUI

struct TheaterSetupSection: View {
    @State private var presenting = false
    @AppStorage(CinemaPresetStore.storageKey) private var savedPresets = Data()
    @State private var connected: [String: String] = [:]

    private func updateDisplays() {
        var names = [String: String]()
        var store = CinemaPresetStore(data: savedPresets)
        var changed = false
        for screen in NSScreen.screens {
            let output = DisplaySync.resolveOutput(for: screen)
            guard let key = CinemaDisplayIdentity.key(for: output.displayID) else { continue }
            names[key] = output.displayName
            if var preset = store.preset(for: key), preset.displayName != output.displayName {
                preset.displayName = output.displayName
                store.save(preset, for: key)
                changed = true
            }
        }
        connected = names
        if changed {
            savedPresets = store.data
            LibrarySetup.save()
        }
    }

    var body: some View {
        Section("Home Theater") {
            Button("Set Up Home Theater…", systemImage: "tv.and.mediabox") { presenting = true }
        }
        .sheet(isPresented: $presenting) { TheaterSetupView() }
        .onAppear { updateDisplays() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            updateDisplays()
        }

        let presets = CinemaPresetStore(data: savedPresets).presets
        if !presets.isEmpty {
            Section("Saved Home Theater Setups") {
                ForEach(presets.keys.sorted(), id: \.self) { key in
                    if let preset = presets[key] {
                        DisclosureGroup {
                            LabeledContent("Match Movie Frame Rate", value: preset.matchFrameRate ? "On" : "Off")
                            LabeledContent("Motion Smoothing", value: preset.motionSmoothing ? "On" : "Off")
                            LabeledContent("Dim Other Screens", value: preset.blackoutOtherScreens ? "On" : "Off")
                            LabeledContent("Native HDR", value: preset.nativeHDR && !preset.mode.forcesSDR ? "On" : "Off")
                            LabeledContent("Upscale HD Video", value: preset.upscale ? "On" : "Off")
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(connected[key] ?? preset.displayName ?? "Display " + String(key.prefix(6)))
                                    Text(preset.mode.title).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(connected[key] == nil ? "Disconnected" : "Connected")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }
}

struct TheaterSetupView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var displays: [DisplaySync.OutputProfile] = []
    @State private var selectedDisplay: CGDirectDisplayID?
    @State private var devices: [CoreAudioDevice] = []
    @State private var selectedAudio = "auto"
    @State private var mode = TheaterPictureMode.automatic
    @State private var settingMatch = true
    @State private var settingSmoothing = false
    @State private var settingBlackout = true
    @State private var settingNativeHDR = true
    @State private var settingUpscale = false
    @AppStorage(CinemaPresetStore.storageKey) private var savedPresets = Data()
    @State private var checking = true
    @State private var calibration = false
    @State private var applied = false

    private var display: DisplaySync.OutputProfile? {
        displays.first { $0.displayID == selectedDisplay }
    }

    private var displayKey: String? {
        selectedDisplay.flatMap { CinemaDisplayIdentity.key(for: $0) }
    }

    private var storedPreset: CinemaPreset? {
        CinemaPresetStore(data: savedPresets).preset(for: displayKey)
    }

    private var audio: CoreAudioDevice? {
        devices.first { $0.uid == selectedAudio || $0.name == selectedAudio }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Home Theater Setup").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Form {
                Section("Picture") {
                    Picker("Display", selection: $selectedDisplay) {
                        if displays.isEmpty { Text("Checking displays…").tag(nil as CGDirectDisplayID?) }
                        ForEach(displays, id: \.displayID) { output in
                            Text(output.displayName).tag(Optional(output.displayID))
                        }
                    }
                    if let display {
                        LabeledContent("Detected", value: display.displayClass.rawValue)
                        let hz = display.refreshRate > 0 ? String(format: " · %.3g Hz", display.refreshRate) : ""
                        LabeledContent("Current Output", value: "\(display.pixelWidth) × \(display.pixelHeight)\(hz)")
                        LabeledContent("HDR Headroom", value: String(format: "%.1f×", display.potentialEDRHeadroom))
                    }
                    Picker("Picture Recommendation", selection: $mode) {
                        ForEach(TheaterPictureMode.allCases) { item in Text(item.title).tag(item) }
                    }
                    Toggle("Match Movie Frame Rate", isOn: $settingMatch)
                    Toggle("Motion Smoothing", isOn: $settingSmoothing)
                    Toggle("Dim Other Screens", isOn: $settingBlackout)
                    Toggle("Native HDR When Supported", isOn: $settingNativeHDR)
                        .disabled(mode.forcesSDR)
                    Toggle("Upscale HD Video", isOn: $settingUpscale)
                    Text(mode.forcesSDR
                         ? "HDR content is tone-mapped to SDR BT.709 for this display. Frame-rate matching uses modes reported by macOS."
                         : "HDR is enabled when the display reports sufficient headroom. Choose a projector mode to force SDR.")
                        .font(.caption).foregroundStyle(.secondary)
                    if storedPreset != nil {
                        Button("Use Global Picture Settings", role: .destructive) {
                            guard let key = displayKey else { return }
                            var store = CinemaPresetStore(data: savedPresets)
                            store.remove(for: key)
                            savedPresets = store.data
                            LibrarySetup.save()
                            loadPicture()
                        }
                    }
                    Button("Open Calibration Pattern…") { calibration = true }
                    Text("Move this window to the display you want to calibrate, then adjust the projector’s brightness, contrast and overscan.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section("Sound") {
                    Picker("Output", selection: $selectedAudio) {
                        Text("Keep Current Audio Setting").tag("auto")
                        ForEach(devices) { device in Text("\(device.name) · \(device.transport)").tag(device.uid) }
                    }
                    if let audio {
                        TheaterAudioDetails(device: audio)
                    } else {
                        Text(checking ? "Checking CoreAudio outputs…" : "Select a receiver to inspect its advertised formats. Choose Keep Current Audio Setting to leave routing untouched.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button("Check Connections Again", systemImage: "arrow.clockwise") {
                        Task { await refresh() }
                    }
                    .disabled(checking)
                }
            }
            .formStyle(.grouped)
            HStack {
                if applied { Label("Settings Applied", systemImage: "checkmark.circle").foregroundStyle(.secondary) }
                Spacer()
                Button("Save for This Display") {
                    guard let key = displayKey else { return }
                    var store = CinemaPresetStore(data: savedPresets)
                    store.save(CinemaPreset(mode: mode, matchFrameRate: settingMatch,
                                           motionSmoothing: settingSmoothing, blackoutOtherScreens: settingBlackout,
                                           nativeHDR: settingNativeHDR, upscale: settingUpscale,
                                           displayName: display?.displayName), for: key)
                    savedPresets = store.data
                    LibrarySetup.save()
                    if let audio {
                        UserDefaults.standard.set(audio.uid, forKey: "preferredAudioDevice")
                        // Automatic selects encoded output only for an advertised capable HDMI route.
                        UserDefaults.standard.set("auto", forKey: "audioMode")
                    }
                    applied = true
                }
                .buttonStyle(.borderedProminent)
                .disabled(checking || display == nil || displayKey == nil)
            }
        }
        .padding(20)
        .frame(width: 570, height: 540)
        .task { await refresh() }
        .onChange(of: selectedDisplay) { _, _ in loadPicture() }
        .onChange(of: mode) { _, _ in applied = false }
        .onChange(of: settingMatch) { _, _ in applied = false }
        .onChange(of: settingSmoothing) { _, _ in applied = false }
        .onChange(of: settingBlackout) { _, _ in applied = false }
        .onChange(of: settingNativeHDR) { _, _ in applied = false }
        .onChange(of: settingUpscale) { _, _ in applied = false }
        .onChange(of: selectedAudio) { _, _ in applied = false }
        .sheet(isPresented: $calibration) { SMPTECalibrationView() }
    }

    private func loadPicture() {
        let recommendation = CinemaPreset.recommended(TheaterPictureMode.recommended(displayClass: display?.displayClass.rawValue ?? ""))
        let preset = storedPreset ?? recommendation
        mode = preset.mode
        settingMatch = preset.matchFrameRate
        settingSmoothing = preset.motionSmoothing
        settingBlackout = preset.blackoutOtherScreens
        settingNativeHDR = preset.nativeHDR
        settingUpscale = preset.upscale
        applied = false
    }

    private func refresh() async {
        checking = true
        var seen = Set<CGDirectDisplayID>()
        displays = NSScreen.screens.map { DisplaySync.resolveOutput(for: $0) }.filter { seen.insert($0.displayID).inserted }
        if !displays.contains(where: { $0.displayID == selectedDisplay }) {
            let current = DisplaySync.resolveOutput(for: NSApp.mainWindow?.screen)
            selectedDisplay = displays.first(where: { $0.displayID == current.displayID })?.displayID ?? displays.first?.displayID
        }
        devices = await Task.detached(priority: .utility) { CoreAudioProbe.allOutputDevices() }.value
        if selectedAudio != "auto", !devices.contains(where: { $0.uid == selectedAudio }) { selectedAudio = "auto" }
        loadPicture()
        checking = false
    }
}

private struct TheaterAudioDetails: View {
    let device: CoreAudioDevice

    var body: some View {
        let capabilities = TheaterAudioCapabilities(isHDMI: device.isDigitalVideoAudio,
            acceptsBitstream: device.supportsBitstream, ddPlusAtmos: device.supportsEAC3Atmos,
            trueHDAtmos: device.supportsTrueHDAtmos, pcmChannels: device.midiChannels)
        LabeledContent("Reported Formats", value: capabilities.reportedFormats.joined(separator: " · "))
        Text(capabilities.guidance)
            .font(.caption).foregroundStyle(.secondary)
    }
}
