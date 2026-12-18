import AppKit
import SwiftUI

struct TheaterSetupSection: View {
    @State private var presenting = false

    var body: some View {
        Section("Home Theater") {
            Button("Set Up Home Theater…", systemImage: "tv.and.mediabox") { presenting = true }
        }
        .sheet(isPresented: $presenting) { TheaterSetupView() }
    }
}

private struct TheaterSetupView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var displays: [DisplaySync.OutputProfile] = []
    @State private var selectedDisplay: CGDirectDisplayID?
    @State private var devices: [CoreAudioDevice] = []
    @State private var selectedAudio = "auto"
    @State private var mode = TheaterPictureMode.automatic
    @State private var checking = true
    @State private var calibration = false
    @State private var applied = false

    private var display: DisplaySync.OutputProfile? {
        displays.first { $0.displayID == selectedDisplay }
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
                    Text("Match the movie frame rate when the display supports it, with motion smoothing off. For an SDR projector, choose a room brightness preset.")
                        .font(.caption).foregroundStyle(.secondary)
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
                Button("Apply Recommendation") {
                    mode.applyDefaults(to: .standard)
                    if let audio {
                        UserDefaults.standard.set(audio.uid, forKey: "preferredAudioDevice")
                        // Automatic selects encoded output only for an advertised capable HDMI route.
                        UserDefaults.standard.set("auto", forKey: "audioMode")
                    }
                    applied = true
                }
                .buttonStyle(.borderedProminent)
                .disabled(checking || display == nil)
            }
        }
        .padding(20)
        .frame(width: 570, height: 540)
        .task { await refresh() }
        .onChange(of: selectedDisplay) { _, _ in
            mode = TheaterPictureMode.recommended(displayClass: display?.displayClass.rawValue ?? "")
            applied = false
        }
        .onChange(of: mode) { _, _ in applied = false }
        .onChange(of: selectedAudio) { _, _ in applied = false }
        .sheet(isPresented: $calibration) { SMPTECalibrationView() }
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
