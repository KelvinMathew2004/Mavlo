#!/bin/bash
set -euo pipefail

# Mavlo End-to-End Video & Audio Pipeline Verifier
# Usage:
#   ./verify_pipeline.sh                  # Check hardware + live playing Mavlo session
#   ./verify_pipeline.sh /path/to/file    # Audit a specific movie/show against current hardware
#   ./verify_pipeline.sh --all            # Audit all movies/shows in Mavlo's library folders
#   ./verify_pipeline.sh --watch          # Live-monitor Mavlo playback every 1.5s

PROBE_BIN="/tmp/mavlo_hwprobe_v1"
PROBE_SRC="/tmp/mavlo_hwprobe_v1.swift"

ensure_hwprobe() {
    if [ -x "$PROBE_BIN" ]; then return; fi
    cat > "$PROBE_SRC" <<'SWIFT'
import AppKit
import CoreAudio
import CoreGraphics
import Foundation

func fourCC(_ v: UInt32) -> String {
    let bytes: [UInt8] = [
        UInt8((v >> 24) & 0xFF), UInt8((v >> 16) & 0xFF),
        UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)
    ]
    return String(bytes: bytes, encoding: .ascii) ?? String(format: "0x%08x", v)
}

func cfStr(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var v: Unmanaged<CFString>?
    var sz = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, &v) == noErr, let s = v?.takeRetainedValue() else { return "" }
    return s as String
}

func u32Prop(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32 {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var v: UInt32 = 0
    var sz = UInt32(MemoryLayout<UInt32>.size)
    return AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, &v) == noErr ? v : 0
}

func outChannels(_ id: AudioDeviceID) -> Int {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    var sz: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &sz) == noErr, sz > 0 else { return 0 }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(sz), alignment: MemoryLayout<AudioBufferList>.alignment)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, raw) == noErr else { return 0 }
    return UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self)).reduce(0) { $0 + Int($1.mNumberChannels) }
}

func inspectStreams(_ id: AudioDeviceID) -> [String: Any] {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    var sz: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &sz) == noErr, sz > 0 else { return [:] }
    var streams = [AudioStreamID](repeating: 0, count: Int(sz) / MemoryLayout<AudioStreamID>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, &streams) == noErr else { return [:] }

    var activeFmt: [String: Any] = [:]
    var availFormats = Set<String>()
    var supportsAC3 = false, supportsEAC3 = false, supportsEAC3Atmos = false, supportsTrueHDAtmos = false, supportsDTS = false

    for (idx, s) in streams.enumerated() {
        if idx == 0 {
            var pAddr = AudioObjectPropertyAddress(mSelector: kAudioStreamPropertyPhysicalFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var asbd = AudioStreamBasicDescription()
            var pSz = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            if AudioObjectGetPropertyData(s, &pAddr, 0, nil, &pSz, &asbd) == noErr {
                activeFmt = [
                    "formatID": fourCC(asbd.mFormatID),
                    "sampleRate": asbd.mSampleRate,
                    "channels": asbd.mChannelsPerFrame,
                    "bits": asbd.mBitsPerChannel,
                    "nonMixable": (asbd.mFormatFlags & kAudioFormatFlagIsNonMixable) != 0,
                    "isFloat": (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0,
                    "isSignedInt": (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0
                ]
            }
        }
        var aAddr = AudioObjectPropertyAddress(mSelector: kAudioStreamPropertyAvailablePhysicalFormats, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var aSz: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(s, &aAddr, 0, nil, &aSz) == noErr, aSz > 0 else { continue }
        var fmts = [AudioStreamRangedDescription](repeating: AudioStreamRangedDescription(), count: Int(aSz) / MemoryLayout<AudioStreamRangedDescription>.size)
        guard AudioObjectGetPropertyData(s, &aAddr, 0, nil, &aSz, &fmts) == noErr else { continue }
        for d in fmts {
            let f = d.mFormat
            let tag = fourCC(f.mFormatID)
            let nonMix = (f.mFormatFlags & kAudioFormatFlagIsNonMixable) != 0
            let maxRate = max(f.mSampleRate, d.mSampleRateRange.mMaximum)
            if [kAudioFormat60958AC3, kAudioFormatAC3, 0x69616333].contains(f.mFormatID) { supportsAC3 = true }
            if f.mFormatID == 0x63656333 { supportsEAC3 = true }
            if [0x63632b33, 0x63642b33].contains(f.mFormatID) { supportsEAC3Atmos = true; supportsEAC3 = true }
            if [0x6d74632b, 0x6d746374].contains(f.mFormatID) { supportsTrueHDAtmos = true }
            if [0x64747363, 0x64747368, 0x64747365, 0x6474736c, 0x63647473].contains(f.mFormatID) { supportsDTS = true }
            if f.mFormatID == kAudioFormatLinearPCM && nonMix {
                if maxRate >= 176_000 && f.mChannelsPerFrame >= 8 { supportsTrueHDAtmos = true; supportsEAC3Atmos = true; supportsEAC3 = true }
                else if maxRate >= 176_000 && f.mChannelsPerFrame >= 2 { supportsEAC3Atmos = true; supportsEAC3 = true }
            }
            availFormats.insert("\(tag) \(f.mChannelsPerFrame)ch \(Int(maxRate/1000))kHz\(nonMix ? " non-mix" : "")")
        }
    }
    return [
        "activePhysicalFormat": activeFmt,
        "supportsAC3": supportsAC3,
        "supportsEAC3": supportsEAC3,
        "supportsEAC3Atmos": supportsEAC3Atmos,
        "supportsTrueHDAtmos": supportsTrueHDAtmos,
        "supportsDTS": supportsDTS,
        "availableFormats": Array(availFormats).sorted()
    ]
}

// Displays
var displaysOut = [[String: Any]]()
var online = [CGDirectDisplayID](repeating: 0, count: 16)
var dCount: UInt32 = 0
_ = CGGetOnlineDisplayList(16, &online, &dCount)
for i in 0..<Int(dCount) {
    let id = online[i]
    let mode = CGDisplayCopyDisplayMode(id)
    let scr = NSScreen.screens.first {
        (($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0) == id
    }
    let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
    let allModes = (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? []
    let hasWUXGA = allModes.contains { $0.pixelWidth == 1920 && $0.pixelHeight == 1200 }
    let mm = CGDisplayScreenSize(id)
    displaysOut.append([
        "id": id,
        "name": scr?.localizedName ?? "Display \(id)",
        "isBuiltin": CGDisplayIsBuiltin(id) != 0,
        "isMirrored": CGDisplayIsInMirrorSet(id) != 0,
        "vendorHex": String(format: "0x%04x", CGDisplayVendorNumber(id)),
        "pixelWidth": mode?.pixelWidth ?? Int(CGDisplayPixelsWide(id)),
        "pixelHeight": mode?.pixelHeight ?? Int(CGDisplayPixelsHigh(id)),
        "refreshRate": mode?.refreshRate ?? 0,
        "diagMM": Int(hypot(mm.width, mm.height).rounded()),
        "hasWUXGAMode": hasWUXGA,
        "supportsP3": scr?.colorSpace?.cgColorSpace?.isWideGamutRGB ?? false,
        "edrHeadroom": Double(scr?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0),
        "potentialEDR": Double(scr?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1.0)
    ])
}

// Audio devices
var defID: AudioDeviceID = 0
var defSz = UInt32(MemoryLayout<AudioDeviceID>.size)
var defAddr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
_ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &defAddr, 0, nil, &defSz, &defID)

var devAddr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
var devSz: UInt32 = 0
_ = AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &devAddr, 0, nil, &devSz)
var ids = [AudioDeviceID](repeating: 0, count: Int(devSz) / MemoryLayout<AudioDeviceID>.size)
_ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &devAddr, 0, nil, &devSz, &ids)

var audioOut = [[String: Any]]()
for id in ids {
    let ch = outChannels(id)
    guard ch > 0 else { continue }
    let tRaw = u32Prop(id, kAudioDevicePropertyTransportType)
    let transport: String = {
        switch tRaw {
        case kAudioDeviceTransportTypeHDMI: return "HDMI"
        case kAudioDeviceTransportTypeDisplayPort: return "DisplayPort"
        case kAudioDeviceTransportTypeBuiltIn: return "Built-In"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "Bluetooth"
        case kAudioDeviceTransportTypeUSB: return "USB"
        case kAudioDeviceTransportTypeThunderbolt: return "Thunderbolt"
        case kAudioDeviceTransportTypeAirPlay: return "AirPlay"
        default: return fourCC(tRaw)
        }
    }()
    var rate: Float64 = 0
    var rSz = UInt32(MemoryLayout<Float64>.size)
    var rAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    _ = AudioObjectGetPropertyData(id, &rAddr, 0, nil, &rSz, &rate)
    let hogPID = Int32(bitPattern: u32Prop(id, kAudioDevicePropertyHogMode))
    var entry: [String: Any] = [
        "deviceID": id,
        "name": cfStr(id, kAudioDevicePropertyDeviceNameCFString),
        "uid": cfStr(id, kAudioDevicePropertyDeviceUID),
        "isDefault": id == defID,
        "transport": transport,
        "midiChannels": ch,
        "midiSampleRate": rate,
        "hogOwnerPID": hogPID
    ]
    for (k, v) in inspectStreams(id) { entry[k] = v }
    audioOut.append(entry)
}

let out: [String: Any] = ["displays": displaysOut, "audioDevices": audioOut]
let json = try JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted])
FileHandle.standardOutput.write(json)
SWIFT
    swiftc -O "$PROBE_SRC" -framework AppKit -framework CoreAudio -framework CoreGraphics -o "$PROBE_BIN"
}

ensure_hwprobe

run_once() {
    python3 - "$PROBE_BIN" "$@" <<'PY'
import json, os, plistlib, subprocess, sys, time
from pathlib import Path

probe_bin = sys.argv[1]
args = sys.argv[2:]

GREEN = "\033[92m"
YELLOW = "\033[93m"
RED = "\033[91m"
CYAN = "\033[96m"
BOLD = "\033[1m"
DIM = "\033[2m"
RESET = "\033[0m"

def badge(level, text):
    col = {"PASS": GREEN, "WARN": YELLOW, "FAIL": RED, "INFO": CYAN}.get(level, "")
    print(f"  {col}{BOLD}[{level}]{RESET} {text}")

hw = json.loads(subprocess.check_output([probe_bin], text=True))

print(f"{BOLD}{CYAN}=== 1. CONNECTED HARDWARE (LIVE MACOS COREGRAPHICS & COREAUDIO) ==={RESET}")
for d in hw["displays"]:
    role = "Built-in" if d["isBuiltin"] else "External"
    mirror = " [MIRRORED]" if d["isMirrored"] else ""
    edr = f"EDR {d['edrHeadroom']:.2f}x (max {d['potentialEDR']:.2f}x)" if d["potentialEDR"] >= 1.4 else "SDR"
    proj_hint = " -> Projector detected!" if (not d["isBuiltin"] and d["potentialEDR"] < 1.4 and (
        any(t in d["name"].lower() for t in ("epson", "710ui", "projector", "benq", "optoma", "jvc", "wuxga"))
        or d["vendorHex"] in ("0x1613", "0x3e14", "0x2ac3")
        or d["diagMM"] >= 1400 or d["hasWUXGAMode"]
    )) else ""
    print(f"  Display: {BOLD}{d['name']}{RESET} ({role}{mirror}) | {d['pixelWidth']}x{d['pixelHeight']} @ {d['refreshRate']:.2f}Hz | {edr} | P3={d['supportsP3']} | vendor={d['vendorHex']} diag={d['diagMM']}mm WUXGA={d['hasWUXGAMode']}{GREEN}{proj_hint}{RESET}")

def_audio = None
for a in hw["audioDevices"]:
    mark = "*" if a["isDefault"] else " "
    if a["isDefault"]: def_audio = a
    caps = []
    if a.get("supportsTrueHDAtmos"): caps.append("TrueHD-Atmos")
    if a.get("supportsEAC3Atmos"): caps.append("DD+-Atmos")
    elif a.get("supportsEAC3"): caps.append("DD+")
    if a.get("supportsAC3"): caps.append("AC-3")
    if a.get("supportsDTS"): caps.append("DTS")
    cap_str = ", ".join(caps) if caps else "PCM-only"
    phys = a.get("activePhysicalFormat") or {}
    phys_str = f"{phys.get('formatID','?')} {phys.get('channels','?')}ch {int(phys.get('sampleRate',0)/1000)}kHz{' [NON-MIXABLE/EXCLUSIVE]' if phys.get('nonMixable') else ' [mixable]'}" if phys else "n/a"
    hog = f" | HOG PID={a['hogOwnerPID']}" if a.get("hogOwnerPID", -1) > 0 else ""
    print(f" {mark}Audio:   {BOLD}{a['name']}{RESET} ({a['transport']}) | MIDI: {a['midiChannels']}ch @ {int(a['midiSampleRate']/1000)}kHz | Caps: {cap_str} | Wire: {phys_str}{hog}")

def probe_file(fp: Path):
    out = subprocess.check_output([
        "/opt/homebrew/bin/ffprobe", "-v", "error", "-print_format", "json",
        "-show_format", "-show_streams", str(fp)
    ], text=True)
    data = json.loads(out)
    streams = data.get("streams", [])
    v = next((s for s in streams if s.get("codec_type") == "video" and s.get("disposition", {}).get("attached_pic", 0) == 0), None)
    auds = [s for s in streams if s.get("codec_type") == "audio"]

    # Also check first 2 frames for frame-level DV / HDR10+ side data (FFmpeg 9+)
    dv_profile = None
    has_rpu = False
    has_hdr10p = False
    if v:
        for sd in v.get("side_data_list") or []:
            t = (sd.get("side_data_type") or "").lower()
            if "dovi" in t or "dolby vision" in t:
                has_rpu = True
                if "dv_profile" in sd: dv_profile = sd["dv_profile"]
            if "2094" in t or "hdr10+" in t: has_hdr10p = True
        if not has_rpu or not has_hdr10p:
            try:
                fout = subprocess.check_output([
                    "/opt/homebrew/bin/ffprobe", "-v", "error", "-select_streams", "v:0",
                    "-read_intervals", "%+#2", "-show_entries", "frame=side_data_list",
                    "-of", "json", str(fp)
                ], text=True)
                for fr in json.loads(fout).get("frames", []):
                    for sd in fr.get("side_data_list") or []:
                        t = (sd.get("side_data_type") or "").lower()
                        if "dovi" in t or "dolby vision" in t:
                            has_rpu = True
                            if "dv_profile" in sd: dv_profile = sd["dv_profile"]
                        if "2094" in t or "hdr10+" in t or "dynamic hdr" in t:
                            has_hdr10p = True
            except Exception:
                pass
    return v, auds, dv_profile, has_rpu, has_hdr10p

def print_file_audit(fp: Path):
    v, auds, dv_p, has_rpu, has_hdr10p = probe_file(fp)
    print(f"\n  {BOLD}{fp.name}{RESET}")
    if v:
        trc = v.get("color_transfer") or "sdr"
        prim = v.get("color_primaries") or "bt709"
        tags = []
        if has_rpu: tags.append(f"Dolby Vision{f' P{dv_p}' if dv_p else ''}")
        if has_hdr10p: tags.append("HDR10+")
        if trc == "smpte2084" and not tags: tags.append("HDR10")
        elif trc == "arib-std-b67": tags.append("HLG")
        if not tags: tags.append("SDR")
        print(f"    Video: {v.get('width')}x{v.get('height')} {v.get('codec_name','').upper()} ({v.get('pix_fmt')}) | {' + '.join(tags)} | trc={trc} prim={prim}")
    for i, a in enumerate(auds):
        codec = (a.get("codec_name") or "").upper()
        prof = a.get("profile") or ""
        ch = a.get("channels") or 0
        lang = (a.get("tags") or {}).get("language", "und")
        title = (a.get("tags") or {}).get("title", "")
        is_atmos = "atmos" in prof.lower() or "atmos" in title.lower()
        atmos_tag = f" {GREEN}[ATMOS]{RESET}" if is_atmos else ""
        print(f"    Audio #{i+1}: [{lang}] {codec} {prof} {ch}ch {int(int(a.get('sample_rate',0))/1000)}kHz{atmos_tag} {DIM}{title}{RESET}")

# Live Mavlo check
live_path = Path.home() / "Library/Caches/Mavlo/live_status.json"
print(f"\n{BOLD}{CYAN}=== 2. LIVE MAVLO PLAYBACK AUDIT ==={RESET}")
if live_path.exists():
    live = json.loads(live_path.read_text(encoding="utf-8"))
    age = time.time() - live.get("updatedAt", 0)
    stale = age > 10.0
    v = live.get("video", {})
    a = live.get("audio", {})
    d = live.get("display", {})
    pip = live.get("pip", {})

    print(f"  Title:   {BOLD}{live.get('title')}{RESET} ({'PAUSED' if live.get('paused') else 'PLAYING'} @ {int(live.get('time',0))}s / {int(live.get('duration',0))}s) {YELLOW + f'[STALE {int(age)}s ago]' + RESET if stale else ''}")
    print(f"  Display: {d.get('name')} ({d.get('class')}) {d.get('width')}x{d.get('height')} @ {d.get('refreshRate',0):.2f}Hz | EDR={d.get('edrHeadroom',1):.2f}x (pot {d.get('potentialEDR',1):.2f}x)")
    print(f"  Video:   Engine={BOLD}{v.get('engine')}{RESET} | {v.get('width')}x{v.get('height')} {v.get('codec','').upper()} hwdec={v.get('hwdecCurrent')} | HDR={v.get('isHDR')} DV_P={v.get('dvProfile')} RPU={v.get('hasDVRPU')} HDR10+={v.get('hasHDR10Plus')}")
    print(f"           mpv: prim={v.get('targetPrim')} trc={v.get('targetTRC')} peak={v.get('targetPeak')} contrast={v.get('targetContrast')} tm={v.get('toneMapping')} icc={v.get('iccAuto')} shaders={v.get('shaders')} drops={v.get('droppedFrames')}")
    print(f"  Audio:   Track='{a.get('selectedTrack')}' ({a.get('sourceCodec')} {a.get('sourceChannels')}ch) -> Device='{a.get('deviceName')}' ({a.get('transport')})")
    print(f"           mpv: dev='{a.get('mpvAudioDevice')}' outFmt='{a.get('mpvOutFormat')}' outCh={a.get('mpvOutChannels')} rate={a.get('mpvOutSampleRate')} muted={a.get('mpvMuted')} af='{a.get('mpvAF')}' | Spatial='{a.get('spatialAudioMode')}' | DAC='{a.get('dacStatus')}'")
    if pip.get("active"):
        src = pip.get("source") or "init"
        print(f"  PiP:     ACTIVE | renderSize={pip.get('renderWidth')}x{pip.get('renderHeight')} | source={src}")

    print(f"\n{BOLD}{CYAN}=== 3. VERDICT (WHAT YOU ARE ACTUALLY GETTING) ==={RESET}")
    # Video checks
    if v.get("isHDR"):
        if d.get("potentialEDR", 1.0) >= 1.4:
            if "Apple VideoToolbox" in v.get("engine", "") or v.get("activePQEDR") or v.get("activeHLGEDR"):
                badge("PASS", f"True HDR/EDR active on {d.get('name')} via {v.get('engine')}.")
            else:
                badge("FAIL", f"HDR file on EDR display, but EDR is NOT active ({v.get('engine')})!")
        else:
            if v.get("targetTRC") == "srgb" and v.get("targetPeak") != "10000":
                badge("PASS", f"HDR -> SDR tone-mapping active for {d.get('class')} ({d.get('name')}), target-peak={v.get('targetPeak')}, tm={v.get('toneMapping')}.")
            else:
                badge("FAIL", f"HDR sent to SDR display without SDR tone-mapping (trc={v.get('targetTRC')}, peak={v.get('targetPeak')})!")
    else:
        if v.get("targetContrast") == "inf" and v.get("iccAuto") == "no" and v.get("targetPeak") in ("auto", "203"):
            badge("PASS", "Reference SDR pipeline: true 0.0-nit blacks (target-contrast=inf), no double-ICC.")
        else:
            badge("WARN", f"SDR black/color setting unexpected: contrast={v.get('targetContrast')}, peak={v.get('targetPeak')}, icc={v.get('iccAuto')}.")

    if "dv5-ipt-recovery.glsl" in (v.get("shaders") or []):
        badge("FAIL", "Legacy dv5-ipt-recovery.glsl is active on top of libplacebo — this washes out Dolby Vision!")
    else:
        badge("PASS", "No conflicting legacy DV5 shader active.")

    # Audio checks — cross-checked against macOS CoreAudio live wire format!
    src_codec = (a.get("sourceCodec") or "").lower()
    src_ch = int(a.get("sourceChannels") or 0)
    track_label = (a.get("selectedTrack") or "").lower()
    src_is_atmos = ("atmos" in track_label) or (src_codec in ("eac3", "truehd") and src_ch >= 6)
    mpv_fmt = (a.get("mpvOutFormat") or "").lower()
    out_ch = int(a.get("mpvOutChannels") or 0)
    transport = a.get("transport") or ""
    matched_hw_dev = next((x for x in hw["audioDevices"] if x["uid"] == a.get("deviceUID")), def_audio)
    wire = (matched_hw_dev or {}).get("activePhysicalFormat") or {}
    wire_nonmix = bool(wire.get("nonMixable"))
    wire_rate = int(wire.get("sampleRate") or 0)
    wire_fmt = wire.get("formatID") or "?"
    wire_ch = int(wire.get("channels") or 0)

    if a.get("isAirPods"):
        sp = a.get("spatialAudioMode") or ""
        if src_ch >= 6:
            if "DD+ Atmos" in sp and a.get("mpvMuted"):
                badge("PASS", f"REAL AirPods Dolby Atmos Spatial Audio active ({sp}); mpv downmix is muted.")
            elif sp and a.get("mpvMuted"):
                badge("PASS", f"REAL AirPods Discrete Multichannel Spatial Audio active ({sp}); mpv downmix is muted.")
            else:
                badge("FAIL", f"Source is {src_ch}ch ({src_codec}), but AirPods Spatial Audio is NOT active (Spatial='{sp}', mpvMuted={a.get('mpvMuted')}) — you are hearing 2.0 stereo!")
        else:
            badge("INFO", f"Source track is {src_ch}ch ({src_codec}) stereo — AirPods receiving clean stereo.")
    elif transport in ("HDMI", "DisplayPort"):
        if "spdif" in mpv_fmt:
            if wire_nonmix or wire_fmt not in ("lpcm", ""):
                badge("PASS", f"REAL HDMI BITSTREAM PASSTHROUGH ACTIVE! mpv='{mpv_fmt}', CoreAudio wire='{wire_fmt}' {wire_ch}ch {wire_rate//1000}kHz non-mixable={wire_nonmix}.")
            else:
                badge("WARN", f"mpv reports '{mpv_fmt}', but CoreAudio wire still shows mixable '{wire_fmt}' {wire_ch}ch {wire_rate//1000}kHz — double-check soundbar Dolby/Atmos indicator!")
        elif src_ch >= 6 and out_ch >= 6 and wire_ch >= 6:
            if src_is_atmos and a.get("supportsBitstream"):
                badge("WARN", f"Outputting lossless {out_ch}ch LPCM ({wire_rate//1000}kHz), NOT compressed Atmos bitstream (Atmos height metadata dropped; discrete 5.1/7.1 bed intact).")
            else:
                badge("PASS", f"Lossless multichannel HDMI LPCM active: {out_ch}ch (CoreAudio wire {wire_ch}ch {wire_rate//1000}kHz).")
        elif src_ch >= 6 and out_ch <= 2:
            badge("FAIL", f"Source is {src_ch}ch ({src_codec}), but HDMI output collapsed to {out_ch}ch stereo (wire {wire_ch}ch)! Check Audio Mode = Home Theater / Audio MIDI Setup.")
        else:
            badge("INFO", f"HDMI {out_ch}ch PCM active ({wire_fmt} {wire_ch}ch {wire_rate//1000}kHz).")
    else:
        badge("INFO", f"Outputting {out_ch}ch PCM to {a.get('deviceName')} ({transport}) | DAC='{a.get('dacStatus') or 'standard'}'.")
else:
    badge("INFO", "Mavlo is not currently playing a file. Start playback in Mavlo and re-run ./verify_pipeline.sh (or ./verify_pipeline.sh --watch) for a live hardware verdict.")

# File audits (specific path or --all)
if args and args[0] != "--watch":
    print(f"\n{BOLD}{CYAN}=== MEDIA FILE STREAM AUDIT ==={RESET}")
    targets = []
    if args[0] == "--all":
        try:
            raw = subprocess.check_output(["defaults", "export", "local.Mavlo", "-"], stderr=subprocess.DEVNULL)
            roots = plistlib.loads(raw).get("roots", [])
        except Exception:
            roots = []
        exts = {".mkv", ".mp4", ".m4v", ".mov", ".ts", ".m2ts"}
        for r in roots:
            p = Path(r)
            if p.is_file() and p.suffix.lower() in exts: targets.append(p)
            elif p.is_dir():
                for dp, _, fns in os.walk(p):
                    for fn in sorted(fns):
                        fp = Path(dp) / fn
                        if fp.suffix.lower() in exts: targets.append(fp)
    else:
        for a in args:
            p = Path(a).expanduser()
            if p.exists(): targets.append(p)
    for fp in targets[:20]:
        print_file_audit(fp)
PY
}

if [ "${1:-}" = "--watch" ]; then
    while true; do
        clear
        run_once --watch
        sleep 1.5
    done
else
    run_once "$@"
fi
