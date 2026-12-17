cd ~/Documents/ChatGPT/Mavlo && python3 - <<'EOF' && bash build.sh
import re
from pathlib import Path

def replace_exact(src: str, old: str, new: str, label: str) -> str:
    if new in src:
        return src
    assert old in src, f"Anchor not found: {label}"
    return src.replace(old, new, 1)

# ==============================================================================
# 1. MovieView.m — Smooth 400ms GPU temporal fade for flicker-free Ambient Glow
# ==============================================================================
mv = Path("MovieView.m")
s = mv.read_text()

s = replace_exact(s,
r'''    float isHDR;         // 1.0 when outputting PQ/HLG HDR EDR, 0.0 for SDR
    float dynamicGain;   // subtle HDR10+ / DV RPU dynamic scene exposure shaping (1.0 neutral)
} AmbientUniforms;''',
r'''    float isHDR;         // 1.0 when outputting PQ/HLG HDR EDR, 0.0 for SDR
    float dynamicGain;   // subtle HDR10+ / DV RPU dynamic scene exposure shaping (1.0 neutral)
    float temporalAlpha; // exponential smoothing factor for flicker-free ambient glow
    float _pad[3];
} AmbientUniforms;''', "MovieView AmbientUniforms C")

s = replace_exact(s,
r''' "    float isHDR;\n"
 "    float dynamicGain;\n"
 "};\n"''',
r''' "    float isHDR;\n"
 "    float dynamicGain;\n"
 "    float temporalAlpha;\n"
 "    float _pad0;\n"
 "    float _pad1;\n"
 "    float _pad2;\n"
 "};\n"''', "MovieView AmbientUniforms Metal")

s = replace_exact(s,
r''' "fragment half4 fragBlur(VertexOut in [[stage_in]],\n"''',
r''' "fragment half4 fragTemporalBlend(VertexOut in [[stage_in]],\n"
 "                                 texture2d<half> prevTex [[texture(0)]],\n"
 "                                 texture2d<half> currTex [[texture(1)]],\n"
 "                                 sampler linearSamp [[sampler(0)]],\n"
 "                                 constant AmbientUniforms &u [[buffer(0)]]) {\n"
 "    float3 prev = float3(prevTex.sample(linearSamp, in.uv).rgb);\n"
 "    float3 curr = float3(currTex.sample(linearSamp, in.uv).rgb);\n"
 "    float3 blended = mix(prev, curr, clamp(u.temporalAlpha, 0.01, 1.0));\n"
 "    return half4(half3(max(blended, float3(0.0))), half(1.0));\n"
 "}\n"
 "\n"
 "fragment half4 fragBlur(VertexOut in [[stage_in]],\n"''', "MovieView fragTemporalBlend")

s = replace_exact(s,
r'''    id<MTLRenderPipelineState> pipeCompose;
    id<MTLRenderPipelineState> pipeSnapshot;
    id<MTLSamplerState> linearSampler;
    id<MTLTexture> ioMetalTex;
    id<MTLTexture> blurA1;
    id<MTLTexture> blurA2;
    id<MTLTexture> blurB1;
    id<MTLTexture> blurB2;
    id<MTLTexture> snapshotTex;''',
r'''    id<MTLRenderPipelineState> pipeCompose;
    id<MTLRenderPipelineState> pipeSnapshot;
    id<MTLRenderPipelineState> pipeTemporalBlend;
    id<MTLSamplerState> linearSampler;
    id<MTLTexture> ioMetalTex;
    id<MTLTexture> blurA1;
    id<MTLTexture> blurA2;
    id<MTLTexture> blurB1;
    id<MTLTexture> blurB2;
    id<MTLTexture> ambientHistA;
    id<MTLTexture> ambientHistB;
    BOOL ambientHistoryValid;
    double lastAmbientUpdateTime;
    id<MTLTexture> snapshotTex;''', "MovieView ivars")

s = replace_exact(s,
r'''    pipeCompose = [self makePipelineWithLibrary:lib fragment:@"fragCompose" pixelFormat:MTLPixelFormatRGBA16Float];
    pipeSnapshot = [self makePipelineWithLibrary:lib fragment:@"fragSnapshot" pixelFormat:MTLPixelFormatBGRA8Unorm];''',
r'''    pipeCompose = [self makePipelineWithLibrary:lib fragment:@"fragCompose" pixelFormat:MTLPixelFormatRGBA16Float];
    pipeSnapshot = [self makePipelineWithLibrary:lib fragment:@"fragSnapshot" pixelFormat:MTLPixelFormatBGRA8Unorm];
    pipeTemporalBlend = [self makePipelineWithLibrary:lib fragment:@"fragTemporalBlend" pixelFormat:MTLPixelFormatRGBA16Float];''', "MovieView pipeTemporalBlend init")

s = replace_exact(s,
r'''    blurB1 = [self makeBlurTextureWidth:64 height:36];
    blurB2 = [self makeBlurTextureWidth:64 height:36];''',
r'''    blurB1 = [self makeBlurTextureWidth:64 height:36];
    blurB2 = [self makeBlurTextureWidth:64 height:36];
    ambientHistA = [self makeBlurTextureWidth:192 height:108];
    ambientHistB = [self makeBlurTextureWidth:192 height:108];''', "MovieView ambientHist textures")

s = replace_exact(s,
r'''    dispatch_async(renderQueue, ^{
        self->ambientEnabled = enabled;
        self->ambientBrightness = b;
        self->ambientSpread = s;
    });''',
r'''    dispatch_async(renderQueue, ^{
        self->ambientEnabled = enabled;
        self->ambientBrightness = b;
        self->ambientSpread = s;
        if (!enabled) self->ambientHistoryValid = NO;
    });''', "MovieView setAmbientEnabled")

s = replace_exact(s,
r'''        } else {
            [self encodePassWithCommandBuffer:cmdBuf target:blurA1 pipeline:pipeExtract tex0:sourceTex tex1:nil tex2:nil uniforms:&u];

            for (int i = 0; i < 2; ++i) {
                u.step[0] = 1.0f / (float)blurA1.width; u.step[1] = 0.0f;
                [self encodePassWithCommandBuffer:cmdBuf target:blurA2 pipeline:pipeBlur tex0:blurA1 tex1:nil tex2:nil uniforms:&u];
                u.step[0] = 0.0f; u.step[1] = 1.0f / (float)blurA1.height;
                [self encodePassWithCommandBuffer:cmdBuf target:blurA1 pipeline:pipeBlur tex0:blurA2 tex1:nil tex2:nil uniforms:&u];
            }''',
r'''        } else {
            [self encodePassWithCommandBuffer:cmdBuf target:blurA1 pipeline:pipeExtract tex0:sourceTex tex1:nil tex2:nil uniforms:&u];

            id<MTLTexture> blurSeed = blurA1;
            if (pipeTemporalBlend && ambientHistA && ambientHistB) {
                double ambNow = CACurrentMediaTime();
                if (!ambientHistoryValid) {
                    u.temporalAlpha = 1.0f;
                } else {
                    double dt = fmax(0.001, fmin(0.25, ambNow - lastAmbientUpdateTime));
                    u.temporalAlpha = (float)(1.0 - exp(-dt / 0.40));
                }
                [self encodePassWithCommandBuffer:cmdBuf
                                           target:ambientHistB
                                         pipeline:pipeTemporalBlend
                                             tex0:ambientHistA
                                             tex1:blurA1
                                             tex2:nil
                                         uniforms:&u];
                id<MTLTexture> tmpHist = ambientHistA;
                ambientHistA = ambientHistB;
                ambientHistB = tmpHist;
                ambientHistoryValid = YES;
                lastAmbientUpdateTime = ambNow;
                blurSeed = ambientHistA;
            }

            for (int i = 0; i < 2; ++i) {
                id<MTLTexture> passIn = (i == 0) ? blurSeed : blurA1;
                u.step[0] = 1.0f / (float)blurA1.width; u.step[1] = 0.0f;
                [self encodePassWithCommandBuffer:cmdBuf target:blurA2 pipeline:pipeBlur tex0:passIn tex1:nil tex2:nil uniforms:&u];
                u.step[0] = 0.0f; u.step[1] = 1.0f / (float)blurA1.height;
                [self encodePassWithCommandBuffer:cmdBuf target:blurA1 pipeline:pipeBlur tex0:blurA2 tex1:nil tex2:nil uniforms:&u];
            }''', "MovieView temporal blend pass")

s = replace_exact(s,
r'''            self->snapshotTex = nil;
            self->spatialScaler = nil;''',
r'''            self->snapshotTex = nil;
            self->ambientHistA = nil;
            self->ambientHistB = nil;
            self->ambientHistoryValid = NO;
            self->spatialScaler = nil;''', "MovieView shutdown cleanup")

mv.write_text(s)
print("Patched MovieView.m")

# ==============================================================================
# 2. mavlo.swift — Full rewatch thumbnail bar + Automatic PiP setting (default off)
# ==============================================================================
ms = Path("mavlo.swift")
s = ms.read_text()

s = replace_exact(s,
r'''                                    LiquidFill().frame(width: geo.size.width * fraction)''',
r'''                                    LiquidFill(leadingGlow: fraction < 0.99).frame(width: geo.size.width * fraction)''',
"mavlo LibraryTile LiquidFill")

s = replace_exact(s,
r'''                                let tileWatched = library.isWatched(film)
                                LibraryTile(film: film,
                                            hit: library.info[film.id],
                                            selected: isSelected,
                                            progress: library.progress[film.id] ?? 0,
                                            badgeText: group.badgeText) {''',
r'''                                let tileWatched = library.isWatched(film)
                                let rawProgress = library.progress[film.id] ?? 0
                                let tileProgress = (tileWatched && !(rawProgress > 0 && rawProgress < 95)) ? 100.0 : rawProgress
                                LibraryTile(film: film,
                                            hit: library.info[film.id],
                                            selected: isSelected,
                                            progress: tileProgress,
                                            badgeText: group.badgeText) {''',
"mavlo LibraryTile rewatch progress")

s = replace_exact(s,
r'''    @AppStorage("autoplayNextEpisode") var autoplayNextEpisode = true''',
r'''    @AppStorage("autoplayNextEpisode") var autoplayNextEpisode = true
    @AppStorage("autoPiPOnBackground") var autoPiPOnBackground = false''',
"mavlo Preferences autoPiP AppStorage")

s = replace_exact(s,
r'''            Section("Playback") {
                Toggle("Show Skip Intro & Credits buttons", isOn: $enableSkipSegments)
                Toggle("Auto-skip intros & recaps", isOn: $autoSkipIntro)
                Toggle("Autoplay next episode when finished", isOn: $autoplayNextEpisode)
            }''',
r'''            Section("Playback") {
                Toggle("Show Skip Intro & Credits buttons", isOn: $enableSkipSegments)
                Toggle("Auto-skip intros & recaps", isOn: $autoSkipIntro)
                Toggle("Autoplay next episode when finished", isOn: $autoplayNextEpisode)
                optionToggle(
                    "Automatic Picture in Picture",
                    subtitle: "Switches to PiP when Mavlo leaves view and returns when the full window is back in view.",
                    isOn: $autoPiPOnBackground
                )
            }''',
"mavlo Preferences Playback section")

ms.write_text(s)
print("Patched mavlo.swift")

# ==============================================================================
# 3. player.swift — OLED TV classification + Trakt completion when credits roll
# ==============================================================================
pl = Path("player.swift")
s = pl.read_text()

s = replace_exact(s,
r'''enum DisplayClass: String, Sendable {
    case projector = "Projector"
    case hdrTV = "HDR TV"
    case xdrBuiltIn = "XDR"
    case sdrExternal = "External"
    case builtInSDR = "Built-In"''',
r'''enum DisplayClass: String, Sendable {
    case projector = "Projector"
    case oledTV = "OLED TV"
    case hdrTV = "HDR TV"
    case xdrBuiltIn = "XDR"
    case sdrExternal = "External"
    case builtInSDR = "Built-In"''', "player DisplayClass oledTV")

s = replace_exact(s,
r'''        if potentialEDR >= 1.4 {
            return .hdrTV
        }
        return .sdrExternal''',
r'''        let oledTokens = ["oled", "qd-oled", "lg tv", "bravia xr", "s90c", "s90d", "s95c", "s95d", "a95k", "a95l", "a80", "aw3225", "pg32ucdm", "fo32u2"]
        if oledTokens.contains(where: { name.contains($0) }) {
            return .oledTV
        }
        if potentialEDR >= 1.4 {
            return .hdrTV
        }
        return .sdrExternal''', "player DisplayClass OLED detection")

s = replace_exact(s,
r'''        let shouldAutoplayNext = defaults.object(forKey: "autoplayNextEpisode") as? Bool ?? true
        playback = Playback(''',
r'''        let shouldAutoplayNext = defaults.object(forKey: "autoplayNextEpisode") as? Bool ?? true
        var creditsCompleted = false
        playback = Playback(''', "player creditsCompleted flag")

s = replace_exact(s,
r'''            if event != "error" && event != "cancel" {
                progress[film.id] = value
                defaults.set(value, forKey: "resume." + film.key)
                defaults.set(Date().timeIntervalSinceReferenceDate, forKey: "lastWatched." + film.key)
                if value >= 80 {
                    defaults.set(true, forKey: "watched." + film.key)
                }
                if event != "progress" {
                    trakt.send(film, info[film.id], event: event, progress: value)
                    self.pushCloudState(for: film)
                }
            }''',
r'''            if event == "credits" {
                creditsCompleted = true
                progress[film.id] = 100
                defaults.set(100.0, forKey: "resume." + film.key)
                defaults.set(true, forKey: "watched." + film.key)
                defaults.set(Date().timeIntervalSinceReferenceDate, forKey: "lastWatched." + film.key)
                trakt.send(film, info[film.id], event: "stop", progress: 100)
                self.pushCloudState(for: film)
                return
            }
            if event != "error" && event != "cancel" {
                let effectiveValue = (creditsCompleted && event == "stop") ? 100.0 : value
                progress[film.id] = effectiveValue
                defaults.set(effectiveValue, forKey: "resume." + film.key)
                defaults.set(Date().timeIntervalSinceReferenceDate, forKey: "lastWatched." + film.key)
                if effectiveValue >= 80 {
                    defaults.set(true, forKey: "watched." + film.key)
                }
                if event != "progress" {
                    if !(creditsCompleted && event == "stop") {
                        trakt.send(film, info[film.id], event: event, progress: effectiveValue)
                    }
                    self.pushCloudState(for: film)
                }
            }''', "player Trakt credits completion")

pl.write_text(s)
print("Patched player.swift")

# ==============================================================================
# 4. playback.swift — Subtitles, Auto-PiP, HUD, Live Text, & Audit Items
# ==============================================================================
pb = Path("playback.swift")
s = pb.read_text()

s = replace_exact(s,
r'''import UniformTypeIdentifiers
import Vision''',
r'''import UniformTypeIdentifiers
import VideoToolbox
import Vision
import VisionKit''', "playback imports")

s = replace_exact(s,
r'''enum AmbientLightProbe {
    static func normalizedRoomBrightness() -> Double? {
        guard let matching = IOServiceMatching("AppleLMUController") else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        var conn: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, 0, &conn) == KERN_SUCCESS else { return nil }
        defer { IOServiceClose(conn) }

        var outputCount: UInt32 = 2
        var values: [UInt64] = [0, 0]
        let status = IOConnectCallMethod(conn, 0, nil, 0, nil, 0, &values, &outputCount, nil, nil)
        guard status == KERN_SUCCESS, outputCount > 0 else { return nil }

        let avg = outputCount >= 2 ? Double(values[0] + values[1]) * 0.5 : Double(values[0])
        // Empirical AppleLMU log scale: ~0–400k = dark cinema room, ~1.5M = dim lamp, ~8M+ = sunlit room.
        let logNorm = log10(max(1.0, avg) / 150_000.0 + 1.0) / log10(60.0)
        return min(1.0, max(0.0, logNorm))
    }
}''',
r'''enum AmbientLightProbe {
    private static func displayBrightnessProxy() -> Double? {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY),
              let sym = dlsym(handle, "DisplayServicesGetBrightness") else { return nil }
        typealias Fn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
        let fn = unsafeBitCast(sym, to: Fn.self)
        var level: Float = 0
        guard fn(CGMainDisplayID(), &level) == 0, level.isFinite else { return nil }
        return min(1.0, max(0.0, Double(level)))
    }

    static func normalizedRoomBrightness() -> Double? {
        if let matching = IOServiceMatching("AppleLMUController") {
            let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
            if service != 0 {
                defer { IOObjectRelease(service) }
                var conn: io_connect_t = 0
                if IOServiceOpen(service, mach_task_self_, 0, &conn) == KERN_SUCCESS {
                    defer { IOServiceClose(conn) }
                    var outputCount: UInt32 = 2
                    var values: [UInt64] = [0, 0]
                    let status = IOConnectCallMethod(conn, 0, nil, 0, nil, 0, &values, &outputCount, nil, nil)
                    if status == KERN_SUCCESS, outputCount > 0 {
                        let avg = outputCount >= 2 ? Double(values[0] + values[1]) * 0.5 : Double(values[0])
                        let logNorm = log10(max(1.0, avg) / 150_000.0 + 1.0) / log10(60.0)
                        return min(1.0, max(0.0, logNorm))
                    }
                }
            }
        }
        return displayBrightnessProxy()
    }
}''', "playback AmbientLightProbe fallback")

s = replace_exact(s,
r'''    private func cacheKey(filmKey: String, cropInset: Int) -> String {
        "\(filmKey)-\(cropInset)"
    }''',
r'''    private static let hasZscaleTonemap: Bool = {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
        task.arguments = ["-hide_banner", "-filters"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return false }
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        task.waitUntilExit()
        return out.contains(" zscale ") && out.contains(" tonemap ")
    }()

    private func cacheKey(filmKey: String, cropInset: Int, isHDR: Bool) -> String {
        "\(filmKey)-\(cropInset)-\(isHDR && Self.hasZscaleTonemap ? "hdr" : "sdr")"
    }''', "playback ThumbnailPreviewer zscale check")

s = replace_exact(s,
r'''    func prewarm(for film: Film, duration: Double, cropInset: Int, cropHeight: Int) async {
        guard film.url.isFileURL, duration > 15 else { return }
        let cKey = cacheKey(filmKey: film.key, cropInset: cropInset)
        let step = computeStep(for: duration)
        stepSeconds[cKey] = step

        guard !prewarmedKeys.contains(cKey) else { return }
        prewarmedKeys.insert(cKey)

        let dir = cache.appendingPathComponent("thumbs-\(cKey)", isDirectory: true)
        if loadDiskThumbnails(into: cKey, dir: dir, step: step) >= 16 {
            return
        }

        let filmPath = film.url.path
        let success = await Task.detached(priority: .background) { () -> Bool in
            let fm = FileManager.default
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            var vfParts = [String]()
            if cropInset > 0 && cropHeight > cropInset * 2 {
                vfParts.append("crop=iw:\(cropHeight - 2 * cropInset):0:\(cropInset)")
            }
            vfParts.append("fps=1/\(Int(step))")
            vfParts.append("scale=240:-2:flags=fast_bilinear")

            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
            task.qualityOfService = .background
            task.arguments = [
                "-nostdin", "-v", "error", "-an", "-sn", "-dn",
                "-skip_frame", "nokey",
                "-i", filmPath,
                "-vf", vfParts.joined(separator: ","),
                "-q:v", "11", "-y",
                dir.appendingPathComponent("%04d.jpg").path
            ]
            task.standardOutput = FileHandle.nullDevice
            task.standardError = FileHandle.nullDevice
            do { try task.run() } catch { return false }
            task.waitUntilExit()
            return task.terminationStatus == 0
        }.value''',
r'''    func prewarm(for film: Film, duration: Double, cropInset: Int, cropHeight: Int, isHDR: Bool = false) async {
        guard film.url.isFileURL, duration > 15 else { return }
        let useTonemap = isHDR && Self.hasZscaleTonemap
        let cKey = cacheKey(filmKey: film.key, cropInset: cropInset, isHDR: useTonemap)
        let step = computeStep(for: duration)
        stepSeconds[cKey] = step

        guard !prewarmedKeys.contains(cKey) else { return }
        prewarmedKeys.insert(cKey)

        let dir = cache.appendingPathComponent("thumbs-\(cKey)", isDirectory: true)
        if loadDiskThumbnails(into: cKey, dir: dir, step: step) >= 16 {
            return
        }

        let filmPath = film.url.path
        let success = await Task.detached(priority: .background) { () -> Bool in
            let fm = FileManager.default
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            func runPass(tonemap: Bool) -> Bool {
                var vfParts = [String]()
                if cropInset > 0 && cropHeight > cropInset * 2 {
                    vfParts.append("crop=iw:\(cropHeight - 2 * cropInset):0:\(cropInset)")
                }
                vfParts.append("fps=1/\(Int(step))")
                vfParts.append("scale=240:-2:flags=fast_bilinear")
                if tonemap {
                    vfParts.append("zscale=t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv,format=yuv420p")
                }
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
                task.qualityOfService = .background
                task.arguments = [
                    "-nostdin", "-v", "error", "-an", "-sn", "-dn",
                    "-skip_frame", "nokey",
                    "-i", filmPath,
                    "-vf", vfParts.joined(separator: ","),
                    "-q:v", "11", "-y",
                    dir.appendingPathComponent("%04d.jpg").path
                ]
                task.standardOutput = FileHandle.nullDevice
                task.standardError = FileHandle.nullDevice
                do { try task.run() } catch { return false }
                task.waitUntilExit()
                return task.terminationStatus == 0
            }
            if useTonemap && runPass(tonemap: true) { return true }
            return runPass(tonemap: false)
        }.value''', "playback ThumbnailPreviewer prewarm HDR")

s = replace_exact(s,
r'''    func thumbnail(for film: Film, at seconds: Double, cropInset: Int, cropHeight: Int) async -> Data? {
        guard film.url.isFileURL else { return nil }
        let cKey = cacheKey(filmKey: film.key, cropInset: cropInset)''',
r'''    func thumbnail(for film: Film, at seconds: Double, cropInset: Int, cropHeight: Int, isHDR: Bool = false) async -> Data? {
        guard film.url.isFileURL else { return nil }
        let useTonemap = isHDR && Self.hasZscaleTonemap
        let cKey = cacheKey(filmKey: film.key, cropInset: cropInset, isHDR: useTonemap)''', "playback ThumbnailPreviewer thumbnail sig")

s = replace_exact(s,
r'''        // 3. Fast single-keyframe extraction run detached so concurrent hovers never block each other.
        let filmPath = film.url.path
        let data = await Task.detached(priority: .userInitiated) { () -> Data? in
            var vfParts = [String]()
            if cropInset > 0 && cropHeight > cropInset * 2 {
                vfParts.append("crop=iw:\(cropHeight - 2 * cropInset):0:\(cropInset)")
            }
            vfParts.append("scale=240:-2:flags=fast_bilinear")

            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
            task.qualityOfService = .userInitiated
            task.arguments = [
                "-nostdin", "-v", "error", "-an", "-sn", "-dn",
                "-ss", String(bucket), "-i", filmPath,
                "-frames:v", "1", "-vf", vfParts.joined(separator: ","),
                "-f", "image2pipe", "-vcodec", "mjpeg", "-q:v", "10", "-"
            ]
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = FileHandle.nullDevice
            do { try task.run() } catch { return nil }
            let out = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            guard task.terminationStatus == 0, !out.isEmpty else { return nil }
            return out
        }.value''',
r'''        // 3. Fast single-keyframe extraction run detached so concurrent hovers never block each other.
        let filmPath = film.url.path
        let data = await Task.detached(priority: .userInitiated) { () -> Data? in
            func runSingle(tonemap: Bool) -> Data? {
                var vfParts = [String]()
                if cropInset > 0 && cropHeight > cropInset * 2 {
                    vfParts.append("crop=iw:\(cropHeight - 2 * cropInset):0:\(cropInset)")
                }
                vfParts.append("scale=240:-2:flags=fast_bilinear")
                if tonemap {
                    vfParts.append("zscale=t=linear:npl=100,format=gbrpf32le,zscale=p=bt709,tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv,format=yuv420p")
                }
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
                task.qualityOfService = .userInitiated
                task.arguments = [
                    "-nostdin", "-v", "error", "-an", "-sn", "-dn",
                    "-ss", String(bucket), "-i", filmPath,
                    "-frames:v", "1", "-vf", vfParts.joined(separator: ","),
                    "-f", "image2pipe", "-vcodec", "mjpeg", "-q:v", "10", "-"
                ]
                let pipe = Pipe()
                task.standardOutput = pipe
                task.standardError = FileHandle.nullDevice
                do { try task.run() } catch { return nil }
                let out = pipe.fileHandleForReading.readDataToEndOfFile()
                task.waitUntilExit()
                guard task.terminationStatus == 0, !out.isEmpty else { return nil }
                return out
            }
            if useTonemap, let mapped = runSingle(tonemap: true) { return mapped }
            return runSingle(tonemap: false)
        }.value''', "playback ThumbnailPreviewer thumbnail HDR")

# OpenSubtitles: prefer ASS/SSA & preserve actual extension (.ass/.ssa/.vtt/.srt)
s = replace_exact(s,
r'''        let prefs = Set(preferredLangs.map { $0.lowercased() })
        let preferred = items.filter { prefs.contains($0.lang) || prefs.contains(String($0.lang.prefix(2))) }
        let others = items.filter { !(prefs.contains($0.lang) || prefs.contains(String($0.lang.prefix(2)))) }
        return preferred + others
    }

    static func download(_ sub: OnlineSubtitle, filmKey: String) async -> URL? {
        guard let (data, resp) = try? await URLSession.shared.data(from: sub.url),
              (resp as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty else { return nil }
        let safeID = sub.id.filter { $0.isLetter || $0.isNumber }
        let dest = cache.appendingPathComponent("osub-\(filmKey)-\(safeID).srt")
        do {
            try data.write(to: dest, options: .atomic)
            return dest
        } catch { return nil }
    }''',
r'''        func rankStyledFirst(_ list: [OnlineSubtitle]) -> [OnlineSubtitle] {
            let styled = list.filter { let e = $0.url.pathExtension.lowercased(); return e == "ass" || e == "ssa" }
            let plain = list.filter { let e = $0.url.pathExtension.lowercased(); return e != "ass" && e != "ssa" }
            return styled + plain
        }
        let prefs = Set(preferredLangs.map { $0.lowercased() })
        let preferred = rankStyledFirst(items.filter { prefs.contains($0.lang) || prefs.contains(String($0.lang.prefix(2))) })
        let others = rankStyledFirst(items.filter { !(prefs.contains($0.lang) || prefs.contains(String($0.lang.prefix(2)))) })
        return preferred + others
    }

    static func download(_ sub: OnlineSubtitle, filmKey: String) async -> URL? {
        guard let (data, resp) = try? await URLSession.shared.data(from: sub.url),
              (resp as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty else { return nil }
        let safeID = sub.id.filter { $0.isLetter || $0.isNumber }
        let urlExt = sub.url.pathExtension.lowercased()
        let preview = String(decoding: data.prefix(2048), as: UTF8.self)
        let ext: String
        if urlExt == "ass" || urlExt == "ssa" || preview.contains("[Script Info]") || preview.contains("Dialogue:") {
            ext = urlExt == "ssa" ? "ssa" : "ass"
        } else if urlExt == "vtt" || preview.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("WEBVTT") {
            ext = "vtt"
        } else {
            ext = "srt"
        }
        let dest = cache.appendingPathComponent("osub-\(filmKey)-\(safeID).\(ext)")
        do {
            try data.write(to: dest, options: .atomic)
            return dest
        } catch { return nil }
    }''', "playback OnlineSubtitleClient ASS/positioned support")

s = replace_exact(s,
r'''    private var mpvSupportsDoP = false
    private var libplaceboVersion = ""
    private var activeToneMapper = "bt.2390"''',
r'''    private var mpvSupportsDoP = false
    private var mpvSupportsSubHDRPeak = false
    private var creditsCompletedSent = false
    private var lastEDRCheckAt = Date.distantPast
    private var positionedSubTracks = Set<String>()
    private var checkedSubPositionTracks = Set<String>()
    private var libplaceboVersion = ""
    private var activeToneMapper = "bt.2390"''', "playback new state flags")

s = replace_exact(s,
r'''    private var primaryMediaPath: String {
        if let firstStream = activeBluRayTitle?.streamPaths.first {
            return firstStream
        }
        return film.url.isFileURL ? film.url.path : film.id
    }''',
r'''    private var primaryMediaPath: String {
        if let firstStream = activeBluRayTitle?.streamPaths.first {
            return firstStream
        }
        return film.url.isFileURL ? film.url.path : film.id
    }

    var liveTextMediaPath: String { primaryMediaPath }''', "playback liveTextMediaPath")

# Override ML Speaker positioning whenever ASS/SSA, PGS/VobSub, or positioned SRT/VTT (incl. OpenSubtitles) is active
s = replace_exact(s,
r'''    /// Routes styled ASS/SSA anime & cinema typography natively through mpv's libass renderer
    /// (preserving signs, colors, and custom positioning) while keeping clean SRT/VTT in SwiftUI.
    private var currentTrackUsesMpvSubRenderer: Bool {
        guard let track = tracks.first(where: { $0.kind == "sub" && $0.id == captions }) else { return false }
        if track.isImage { return true }
        let c = track.codec.lowercased()
        let isStyledASS = (c == "ass" || c == "ssa")
        return isStyledASS && subPlacementMode != "speaker"
    }''',
r'''    private static func fileHasEmbeddedPositioning(_ path: String) -> Bool {
        guard !path.isEmpty, let handle = FileHandle(forReadingAtPath: path) else { return false }
        defer { try? handle.close() }
        let sample = handle.readData(ofLength: 262_144)
        guard !sample.isEmpty else { return false }
        let text = String(decoding: sample, as: UTF8.self)
        if text.contains("[Script Info]") || text.contains("{\\pos(") || text.contains("{\\an") || text.contains("{\\move(") {
            return true
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("WEBVTT")
            && (text.contains(" position:") || text.contains(" line:"))
    }

    /// Automatically renders ASS/SSA, PGS/VobSub, and positioned SRT/VTT tracks natively via mpv,
    /// overriding ML speaker positioning whenever native coordinates exist.
    private var currentTrackUsesMpvSubRenderer: Bool {
        guard let track = tracks.first(where: { $0.kind == "sub" && $0.id == captions }) else { return false }
        if track.isImage { return true }
        let c = track.codec.lowercased()
        if c == "ass" || c == "ssa" { return true }
        return positionedSubTracks.contains(track.id)
    }''', "playback native subtitle positioning override")

s = replace_exact(s,
r'''        let hasTextSubs = subsVisible && !captions.isEmpty && captions != "no" && !currentTrackIsImageSub''',
r'''        let hasTextSubs = subsVisible && !captions.isEmpty && captions != "no" && !currentTrackUsesMpvSubRenderer''',
"playback updateSpeakerTracking skip native pos")

s = replace_exact(s,
r'''    private func swresampleOption(for device: CoreAudioDevice?) -> String {
        // ITU-R BS.775 clean downmix: zero LFE clipping across all outputs, gentle center-channel dialogue clarity
        // on built-in MacBook or mono projector speakers, and pure neutral 0.707 center on headphones/DACs/HDMI.
        guard let device else { return "lfe_mix_level=0,center_mix_level=0.707,surround_mix_level=0.707" }
        let isSmallOrMonoSpeaker = (device.midiChannels == 1)
            || (!device.isDigitalVideoAudio && !device.isBluetooth && !device.isHeadphones && device.midiChannels <= 2)
        return isSmallOrMonoSpeaker
            ? "lfe_mix_level=0,center_mix_level=0.85,surround_mix_level=0.707"
            : "lfe_mix_level=0,center_mix_level=0.707,surround_mix_level=0.707"
    }

    /// Chooses an appropriate target contrast floor so SDR projectors avoid dark-scene shadow crush
    /// while OLED/XDR/EDR screens preserve true deep blacks.
    private func targetContrastValue(for output: DisplaySync.OutputProfile) -> String {
        switch output.displayClass {
        case .projector: return "1800"
        case .sdrExternal: return "2200"
        default: return "auto"
        }
    }''',
r'''    private static let hasSoxr: Bool = {
        FileManager.default.fileExists(atPath: "/opt/homebrew/opt/libsoxr/lib/libsoxr.dylib")
            || FileManager.default.fileExists(atPath: "/opt/homebrew/lib/libsoxr.dylib")
    }()

    private func swresampleOption(for device: CoreAudioDevice?) -> String {
        let soxr = Self.hasSoxr ? ",resampler=soxr,precision=28" : ""
        guard let device else { return "lfe_mix_level=0,center_mix_level=0.707,surround_mix_level=0.707" + soxr }
        let isSmallOrMonoSpeaker = (device.midiChannels == 1)
            || (!device.isDigitalVideoAudio && !device.isBluetooth && !device.isHeadphones && device.midiChannels <= 2)
        let base = isSmallOrMonoSpeaker
            ? "lfe_mix_level=0,center_mix_level=0.85,surround_mix_level=0.707"
            : "lfe_mix_level=0,center_mix_level=0.707,surround_mix_level=0.707"
        return base + soxr
    }

    private func spdifCodecs(for device: CoreAudioDevice?) -> String {
        device?.isClassicARC == true ? "ac3,dts,eac3" : "ac3,eac3,truehd"
    }

    private func shouldUseExclusiveDAC(device: CoreAudioDevice?, bitstream: Bool) -> Bool {
        guard !bitstream,
              defaults.object(forKey: "enableDACIntegerMode") as? Bool ?? true,
              let dev = device else { return false }
        return dev.transport == "USB" || dev.transport == "Thunderbolt"
    }

    private var isDSDSource: Bool {
        ["dsf", "dff"].contains(film.url.pathExtension.lowercased())
    }

    /// Chooses an appropriate target contrast floor so SDR projectors avoid dark-scene shadow crush
    /// while OLED/XDR/EDR screens preserve true deep blacks.
    private func targetContrastValue(for output: DisplaySync.OutputProfile) -> String {
        switch output.displayClass {
        case .projector: return "1800"
        case .sdrExternal: return "2200"
        case .oledTV, .xdrBuiltIn: return "auto"
        default: return "auto"
        }
    }''', "playback swresample/spdif/DAC/OLED helpers")

s = replace_exact(s,
r'''            bitstream = route.bitstream
            configureHDMIChannelLayout()
            surface.send(["set", "audio-swresample-o", swresampleOption(for: route.device)])
            surface.send(["set", "coreaudio-change-physical-format", route.matchMIDIFormat ? "yes" : "no"])
            surface.send(["set", "audio-stream-silence", route.bitstream ? "yes" : "no"])
            surface.send(["set", "audio-wait-open", route.bitstream ? "0.35" : "0"])
            let motionSmoothing = defaults.bool(forKey: "motionSmoothing")
            surface.send(["set", "video-sync", (!route.bitstream || motionSmoothing) ? "display-resample" : "audio"])
            surface.send(["set", "interpolation", (motionSmoothing || (autoCadencePacingActive && !route.bitstream)) ? "yes" : "no"])
            surface.send(["set", "audio-spdif", route.bitstream ? "ac3,dts,eac3,truehd,dts-hd" : ""])
            surface.send(["set", "audio-exclusive", route.bitstream ? "yes" : "no"])
            surface.send(["set", "audio-format", route.bitstream ? "no" : "float"])

            var selectedDevice = "auto"
            if let dev = route.device {
                for i in 0..<(Int(surface.read("audio-device-list/count")) ?? 0) {
                    let prefix = "audio-device-list/\(i)/"
                    let name = surface.read(prefix + "name")
                    let desc = surface.read(prefix + "description")
                    if name.hasPrefix("coreaudio/"), desc == dev.name || name.contains(dev.name) || name.contains(dev.uid) {
                        selectedDevice = route.bitstream
                            ? name.replacingOccurrences(of: "coreaudio/", with: "coreaudio_exclusive/")
                            : name
                        break
                    }
                }
            }
            surface.send(["set", "audio-device", selectedDevice])

            if defaults.object(forKey: "audiodelay." + film.key) == nil {
                audioDelay = route.device.map { defaults.double(forKey: "deviceAudioDelay." + $0.uid) } ?? 0
                surface.send(["set", "audio-delay", String(format: "%.3f", audioDelay)])
            }''',
r'''            bitstream = route.bitstream
            let exclusiveDAC = shouldUseExclusiveDAC(device: route.device, bitstream: route.bitstream)
            configureHDMIChannelLayout()
            surface.send(["set", "audio-swresample-o", swresampleOption(for: route.device)])
            surface.send(["set", "coreaudio-change-physical-format", (route.matchMIDIFormat || exclusiveDAC) ? "yes" : "no"])
            surface.send(["set", "audio-stream-silence", route.bitstream ? "yes" : "no"])
            surface.send(["set", "audio-wait-open", route.bitstream ? "0.35" : "0"])
            let motionSmoothing = defaults.bool(forKey: "motionSmoothing")
            surface.send(["set", "video-sync", (!route.bitstream || motionSmoothing) ? "display-resample" : "audio"])
            surface.send(["set", "interpolation", (motionSmoothing || (autoCadencePacingActive && !route.bitstream)) ? "yes" : "no"])
            let spdifVal = route.bitstream ? spdifCodecs(for: route.device) : (exclusiveDAC && isDSDSource && mpvSupportsDoP ? "dsd" : "")
            surface.send(["set", "audio-spdif", spdifVal])
            surface.send(["set", "audio-exclusive", (route.bitstream || exclusiveDAC) ? "yes" : "no"])
            surface.send(["set", "audio-format", (route.bitstream || exclusiveDAC) ? "no" : "float"])

            var selectedDevice = "auto"
            if let dev = route.device {
                for i in 0..<(Int(surface.read("audio-device-list/count")) ?? 0) {
                    let prefix = "audio-device-list/\(i)/"
                    let name = surface.read(prefix + "name")
                    let desc = surface.read(prefix + "description")
                    if name.hasPrefix("coreaudio/"), desc == dev.name || name.contains(dev.name) || name.contains(dev.uid) {
                        selectedDevice = (route.bitstream || exclusiveDAC)
                            ? name.replacingOccurrences(of: "coreaudio/", with: "coreaudio_exclusive/")
                            : name
                        break
                    }
                }
            }
            surface.send(["set", "audio-device", selectedDevice])

            let devBase = route.device.map { defaults.double(forKey: "deviceAudioDelay." + $0.uid) } ?? 0
            let movieOff = defaults.double(forKey: "movieAudioOffset." + film.key)
            audioDelay = ((devBase + movieOff) * 1000).rounded() / 1000
            surface.send(["set", "audio-delay", String(format: "%.3f", audioDelay)])''', "playback handleLiveAudioRouteChange")

s = replace_exact(s,
r'''    /// Engages bit-perfect CoreAudio Integer + Hog Mode automatically when playing to an external
    /// USB or Thunderbolt audiophile DAC, and releases cleanly on unplug or playback close.
    private func updateAudiophileDAC() {
        dacTask?.cancel()
        let enabled = defaults.object(forKey: "enableDACIntegerMode") as? Bool ?? true
        guard enabled, !bitstream, !spatialAudioActive, !finished,
              let dev = resolvedAudioDevice,
              (dev.transport == "USB" || dev.transport == "Thunderbolt") else {
            dacController.release()
            if !dacStatus.isEmpty {
                dacStatus = ""
                if showSpecs { refreshSpecs() }
            }
            return
        }

        let sourceRate = Double(surface.read("audio-params/samplerate"))
            ?? Double(surface.read("audio-out-params/samplerate"))
            ?? 48000.0
        let controller = dacController
        let devID = dev.deviceID
        dacTask = Task.detached(priority: .utility) { [weak self] in
            let result = controller.engage(deviceID: devID, preferredSampleRate: sourceRate)
            await MainActor.run {
                guard let self, !self.finished else { return }
                self.dacStatus = result.engaged ? result.summary : ""
                if self.showSpecs { self.refreshSpecs() }
            }
        }
    }''',
r'''    /// Reports bit-perfect Exclusive Integer / DoP status managed natively by libmpv's `coreaudio_exclusive`
    /// without double-hogging the USB/Thunderbolt DAC.
    private func updateAudiophileDAC() {
        dacTask?.cancel()
        dacController.release()
        guard shouldUseExclusiveDAC(device: resolvedAudioDevice, bitstream: bitstream),
              !spatialAudioActive, !finished else {
            if !dacStatus.isEmpty {
                dacStatus = ""
                if showSpecs { refreshSpecs() }
            }
            return
        }

        let outRate = Double(surface.read("audio-out-params/samplerate"))
            ?? Double(surface.read("audio-params/samplerate"))
            ?? 48000.0
        let rateStr = String(format: "%.1f kHz", outRate / 1000.0).replacingOccurrences(of: ".0 ", with: " ")
        let nextStatus = (isDSDSource && mpvSupportsDoP)
            ? "Exclusive DoP · \(rateStr)"
            : "Exclusive Integer · \(rateStr)"
        if dacStatus != nextStatus {
            dacStatus = nextStatus
            if showSpecs { refreshSpecs() }
        }
    }''', "playback updateAudiophileDAC conflict fix")

s = replace_exact(s,
r'''        var options: [String: String] = [
            "vo": "libmpv", "hwdec": "videotoolbox,videotoolbox-copy",
            "hwdec-codecs": "all", "hwdec-extra-frames": "8", "vd-lavc-threads": "0",''',
r'''        let av1HW = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1)
        let exclusiveDAC = shouldUseExclusiveDAC(device: route.device, bitstream: route.bitstream)
        var options: [String: String] = [
            "vo": "libmpv", "hwdec": "videotoolbox,videotoolbox-copy",
            "hwdec-codecs": av1HW ? "all" : "h264,hevc,vp9,prores,mpeg2video", "hwdec-extra-frames": "8", "vd-lavc-threads": "0",''',
"playback AV1 HW decode detection")

s = replace_exact(s,
r'''            "audio-exclusive": route.bitstream ? "yes" : "no",
            "coreaudio-change-physical-format": route.matchMIDIFormat ? "yes" : "no",''',
r'''            "audio-exclusive": (route.bitstream || exclusiveDAC) ? "yes" : "no",
            "coreaudio-change-physical-format": (route.matchMIDIFormat || exclusiveDAC) ? "yes" : "no",''',
"playback exclusive DAC options")

s = replace_exact(s,
r'''        if route.bitstream {
            options["audio-spdif"] = "ac3,dts,eac3,truehd,dts-hd"
        } else {
            // macOS 27 CoreAudio safety: force float PCM on non-bitstream outputs so mono/planar tracks never hit error -50.
            options["audio-format"] = "float"
        }''',
r'''        if route.bitstream {
            options["audio-spdif"] = spdifCodecs(for: route.device)
        } else if exclusiveDAC {
            options["audio-format"] = "no"
        } else {
            // macOS 27 CoreAudio safety: force float PCM on non-bitstream outputs so mono/planar tracks never hit error -50.
            options["audio-format"] = "float"
        }''', "playback spdif & DAC format")

s = replace_exact(s,
r'''        let targetName = (preferredDevice != "auto" || route.bitstream) ? route.device?.name : nil''',
r'''        let targetName = (preferredDevice != "auto" || route.bitstream || exclusiveDAC) ? route.device?.name : nil''',
"playback targetName exclusiveDAC")

s = replace_exact(s,
r'''    private func applyAudioFilterChain() {
        guard !bitstream, !spatialAudioActive else {
            surface.send(["set", "af", ""])
            return
        }
        var filters = [String]()''',
r'''    private func applyAudioFilterChain() {
        var sourceChannels = 0
        var sourceCodec = ""
        for i in 0..<(Int(surface.read("track-list/count")) ?? 0) {
            let prefix = "track-list/\(i)/"
            if surface.read(prefix + "type") == "audio", surface.read(prefix + "selected") == "yes" {
                sourceChannels = Int(surface.read(prefix + "demux-channel-count")) ?? 0
                sourceCodec = surface.read(prefix + "codec").lowercased()
                break
            }
        }

        if bitstream {
            let alreadyCompressed = ["ac3", "eac3", "dts"].contains(sourceCodec)
            if resolvedAudioDevice?.isClassicARC == true && sourceChannels >= 6 && !alreadyCompressed {
                surface.send(["set", "af", "lavcac3enc=yes:640:3"])
            } else {
                surface.send(["set", "af", ""])
            }
            return
        }
        guard !spatialAudioActive else {
            surface.send(["set", "af", ""])
            return
        }
        var filters = [String]()''', "playback Classic ARC bridge")

s = replace_exact(s,
r'''        switch audioProfile {
        case "dialogue":
            filters.append("highpass=f=120,equalizer=f=2400:width_type=q:width=1.2:g=4.5,acompressor=threshold=-20dB:ratio=2.5:attack=15:release=180")
        case "night":
            filters.append("dynaudnorm=f=150:g=15:p=0.9")
        default:
            break
        }''',
r'''        switch audioProfile {
        case "dialogue":
            if sourceChannels >= 6 && (resolvedAudioDevice?.midiChannels ?? 2) <= 2 {
                filters.append("pan=stereo|FL=0.50*FL+0.95*FC+0.35*BL+0.35*SL|FR=0.50*FR+0.95*FC+0.35*BR+0.35*SR,highpass=f=100")
            } else {
                filters.append("highpass=f=120,equalizer=f=2400:width_type=q:width=1.2:g=4.5,acompressor=threshold=-20dB:ratio=2.5:attack=15:release=180")
            }
        case "night":
            filters.append("lowshelf=f=90:g=-3,dynaudnorm=f=250:g=31:r=0.35:m=8:s=15:c=1")
        default:
            break
        }''', "playback pre-downmix Dialogue & RMS Night")

s = replace_exact(s,
r'''    func setAudioDelay(_ value: Double) {
        audioDelay = (value * 1000).rounded() / 1000
        defaults.set(audioDelay, forKey: "audiodelay." + film.key)
        surface.send(["set", "audio-delay", String(format: "%.3f", audioDelay)])
        if spatialAudioActive {
            spatialAudio.seek(to: max(0, time - audioDelay))
        }
    }

    func adjustAudioDelay(by delta: Double) {
        setAudioDelay(audioDelay + delta)
    }

    func resetAudioDelay() {
        setAudioDelay(0)
    }

    /// Saves the current Audio Sync (Lip-Sync) offset as the automatic baseline for the active audio device
    /// (e.g., HDMI soundbar, Epson projector, or Bluetooth headphones) across all future movies.
    func saveAudioDelayForCurrentDevice() {
        guard let dev = resolvedAudioDevice else { return }
        if abs(audioDelay) >= 0.005 {
            defaults.set(audioDelay, forKey: "deviceAudioDelay." + dev.uid)
            showSyncStatus(String(format: "Saved %+dms for %@", Int((audioDelay * 1000).rounded()), dev.name))
        } else {
            defaults.removeObject(forKey: "deviceAudioDelay." + dev.uid)
            showSyncStatus("Cleared default delay for \(dev.name)")
        }
    }''',
r'''    func setAudioDelay(_ value: Double) {
        audioDelay = (value * 1000).rounded() / 1000
        let devBase = resolvedAudioDevice.map { defaults.double(forKey: "deviceAudioDelay." + $0.uid) } ?? 0
        let movieDelta = ((audioDelay - devBase) * 1000).rounded() / 1000
        if abs(movieDelta) >= 0.005 {
            defaults.set(movieDelta, forKey: "movieAudioOffset." + film.key)
        } else {
            defaults.removeObject(forKey: "movieAudioOffset." + film.key)
        }
        defaults.removeObject(forKey: "audiodelay." + film.key)
        surface.send(["set", "audio-delay", String(format: "%.3f", audioDelay)])
        if spatialAudioActive {
            spatialAudio.seek(to: max(0, time - audioDelay))
        }
    }

    func adjustAudioDelay(by delta: Double) {
        setAudioDelay(audioDelay + delta)
    }

    func resetAudioDelay() {
        let devBase = resolvedAudioDevice.map { defaults.double(forKey: "deviceAudioDelay." + $0.uid) } ?? 0
        setAudioDelay(devBase)
    }

    /// Saves the current Audio Sync (Lip-Sync) offset as the automatic baseline for the active audio device
    /// (e.g., HDMI soundbar, Epson projector, or Bluetooth headphones) across all future movies.
    func saveAudioDelayForCurrentDevice() {
        guard let dev = resolvedAudioDevice else { return }
        defaults.removeObject(forKey: "movieAudioOffset." + film.key)
        defaults.removeObject(forKey: "audiodelay." + film.key)
        if abs(audioDelay) >= 0.005 {
            defaults.set(audioDelay, forKey: "deviceAudioDelay." + dev.uid)
            showSyncStatus(String(format: "Saved %+dms for %@", Int((audioDelay * 1000).rounded()), dev.name))
        } else {
            defaults.removeObject(forKey: "deviceAudioDelay." + dev.uid)
            showSyncStatus("Cleared default delay for \(dev.name)")
        }
    }''', "playback stacked lip-sync")

s = replace_exact(s,
r'''    private func applySavedSubtitleAndAudioDelay() {
        let savedAudioDelay: Double
        if defaults.object(forKey: "audiodelay." + film.key) != nil {
            savedAudioDelay = defaults.double(forKey: "audiodelay." + film.key)
        } else if let uid = resolvedAudioDevice?.uid {
            savedAudioDelay = defaults.double(forKey: "deviceAudioDelay." + uid)
        } else {
            savedAudioDelay = 0
        }''',
r'''    private func applySavedSubtitleAndAudioDelay() {
        let devBase = resolvedAudioDevice.map { defaults.double(forKey: "deviceAudioDelay." + $0.uid) } ?? 0
        let movieOff: Double
        if defaults.object(forKey: "movieAudioOffset." + film.key) != nil {
            movieOff = defaults.double(forKey: "movieAudioOffset." + film.key)
        } else if defaults.object(forKey: "audiodelay." + film.key) != nil {
            movieOff = defaults.double(forKey: "audiodelay." + film.key) - devBase
        } else {
            movieOff = 0
        }
        let savedAudioDelay = ((devBase + movieOff) * 1000).rounded() / 1000''', "playback applySavedSubtitleAndAudioDelay stacked")

s = replace_exact(s,
r'''        let speakerTag = (subPlacementMode == "speaker")
            ? (coreMLSpeakerActive ? "Speaker: CoreML ANE" : "Speaker: AV-Sync")
            : ""''',
r'''        let speakerTag = (subPlacementMode == "speaker")
            ? (currentTrackUsesMpvSubRenderer ? "Speaker: Native Sub Pos" : (coreMLSpeakerActive ? "Speaker: CoreML ANE" : "Speaker: AV-Sync"))
            : ""''', "playback refreshSpecs speakerTag")

s = replace_exact(s,
r'''        let spdifChoices = surface.read("option-info/audio-spdif/choices").lowercased()
        mpvSupportsDoP = spdifChoices.contains("dsd") || spdifChoices.contains("dop")
    }''',
r'''        let spdifChoices = surface.read("option-info/audio-spdif/choices").lowercased()
        mpvSupportsDoP = spdifChoices.contains("dsd") || spdifChoices.contains("dop")
        mpvSupportsSubHDRPeak = !surface.read("option-info/sub-hdr-peak/name").isEmpty
        if isDSDSource && mpvSupportsDoP && shouldUseExclusiveDAC(device: resolvedAudioDevice, bitstream: bitstream) {
            surface.send(["set", "audio-spdif", "dsd"])
        }
    }''', "playback inspectMpvTier3Capabilities")

s = replace_exact(s,
r'''            surface.send(["set", "target-contrast", targetContrastValue(for: output)])
            surface.send(["set", "blend-subtitles", hdrActive ? "video" : "no"])''',
r'''            surface.send(["set", "target-contrast", targetContrastValue(for: output)])
            surface.send(["set", "blend-subtitles", hdrActive ? "video" : "no"])
            if mpvSupportsSubHDRPeak {
                surface.send(["set", "sub-hdr-peak", (usePQEDR || useHLGEDR) ? "203" : "auto"])
            }
            if dynamicHDRTimeline.isEmpty {
                if usePQEDR || useHLGEDR {
                    let fall = dynamicHDRProfile?.maxFALL ?? 100.0
                    hdrSubtitleDimScale = fall < 60.0 ? 0.86 : 0.91
                } else {
                    hdrSubtitleDimScale = hdrActive ? 0.94 : 1.0
                }
            }''', "playback HDR sub-hdr-peak & static sub dimming")

s = replace_exact(s,
r'''                surface.send(["set", "tone-mapping-max-boost", hdrActive ? sdrTone.maxBoost : "1.0"])
                surface.send(["set", "hdr-compute-peak", hdrActive ? "yes" : "no"])''',
r'''                let hasDynamicMeta = dynamicHDRProfile?.hasHDR10Plus == true || dynamicHDRProfile?.hasDV_RPU == true
                surface.send(["set", "tone-mapping-max-boost", hdrActive ? sdrTone.maxBoost : "1.0"])
                surface.send(["set", "hdr-compute-peak", (hdrActive && !hasDynamicMeta) ? "yes" : "no"])''',
"playback hdr-compute-peak with RPU")

s = replace_exact(s,
r'''            let inset = cropInset
            let h = cropHeight
            prewarmTask = Task(priority: .utility) {
                await ThumbnailPreviewer.shared.prewarm(for: f, duration: dur, cropInset: inset, cropHeight: h)
            }''',
r'''            let inset = cropInset
            let h = cropHeight
            let hdrFlag = isHDR
            prewarmTask = Task(priority: .utility) {
                await ThumbnailPreviewer.shared.prewarm(for: f, duration: dur, cropInset: inset, cropHeight: h, isHDR: hdrFlag)
            }''', "playback prewarm isHDR")

s = replace_exact(s,
r'''        updateDynamicHDRForCurrentTime()
        if Date().timeIntervalSince(savedAt) >= 3 {''',
r'''        updateDynamicHDRForCurrentTime()
        if isHDR && Date().timeIntervalSince(lastEDRCheckAt) >= 2.0 {
            lastEDRCheckAt = Date()
            let winScreen = surface.window?.screen ?? NSApp.mainWindow?.screen ?? NSScreen.main
            let liveHeadroom = DisplaySync.resolveOutput(for: winScreen).edrHeadroom
            if abs(liveHeadroom - activeEDRMultiplier) >= 0.25 {
                checkDolbyVisionProfile5()
            }
        }
        if !creditsCompletedSent,
           let cred = segments.first(where: { $0.kind == .credits }),
           time >= cred.start {
            creditsCompletedSent = true
            report("credits", 100)
        }
        if Date().timeIntervalSince(savedAt) >= 3 {''', "playback live XDR poll & credits Trakt")

s = replace_exact(s,
r'''        if subsVisible && !currentTrackUsesMpvSubRenderer && captions != "no" && !captions.isEmpty {
            let text = surface.read("sub-text").trimmingCharacters(in: .whitespacesAndNewlines)
            if text != subtitleText { subtitleText = text }
        } else if !subtitleText.isEmpty {
            subtitleText = ""
        }''',
r'''        if subsVisible && !currentTrackUsesMpvSubRenderer && captions != "no" && !captions.isEmpty {
            let rawAss = surface.read("sub-text/ass")
            if rawAss.contains("{\\pos(") || rawAss.contains("{\\move(") || rawAss.contains("{\\an") {
                positionedSubTracks.insert(captions)
                subtitleText = ""
                syncNativeSubVisibility()
                updateSpeakerTracking()
            } else {
                let text = surface.read("sub-text").trimmingCharacters(in: .whitespacesAndNewlines)
                if text != subtitleText { subtitleText = text }
            }
        } else if !subtitleText.isEmpty {
            subtitleText = ""
        }''', "playback detect embedded positioned SRT/VTT tags")

s = replace_exact(s,
r'''            let forced = surface.read(key + "forced") == "yes"
            let isImage = surface.read(key + "image") == "yes"''',
r'''            let forced = surface.read(key + "forced") == "yes"
            let isImage = surface.read(key + "image") == "yes"
            if kind == "sub" && !isImage && !checkedSubPositionTracks.contains(id) {
                let extPath = surface.read(key + "external-filename")
                if !extPath.isEmpty {
                    checkedSubPositionTracks.insert(id)
                    if Self.fileHasEmbeddedPositioning(extPath) {
                        positionedSubTracks.insert(id)
                    }
                }
            }''', "playback refreshTracks check external positioned subs")

s = replace_exact(s,
r'''        let position = completed ? 100 : percent''',
r'''        let position = (completed || creditsCompletedSent) ? 100 : percent''', "playback close creditsCompletedSent")

s = replace_exact(s,
r'''private struct ScrubPreviewCard: View {
    let film: Film
    let time: Double
    let cropInset: Int
    let cropHeight: Int
    let chapter: String?''',
r'''private struct ScrubPreviewCard: View {
    let film: Film
    let time: Double
    let cropInset: Int
    let cropHeight: Int
    let isHDR: Bool
    let chapter: String?''', "playback ScrubPreviewCard isHDR prop")

s = replace_exact(s,
r'''            if let data = await ThumbnailPreviewer.shared.thumbnail(
                for: film, at: Double(bucket), cropInset: cropInset, cropHeight: cropHeight
            ), !Task.isCancelled {''',
r'''            if let data = await ThumbnailPreviewer.shared.thumbnail(
                for: film, at: Double(bucket), cropInset: cropInset, cropHeight: cropHeight, isHDR: isHDR
            ), !Task.isCancelled {''', "playback ScrubPreviewCard thumbnail call")

helpers_code = r'''/// Measures how much of a window is actually unobstructed on screen (0.0 = hidden/covered, 1.0 = whole window in view).
@MainActor
private enum WindowVisibilityHelper {
    static func visibleFraction(of window: NSWindow) -> Double {
        guard window.isVisible,
              !window.isMiniaturized,
              window.isOnActiveSpace,
              window.occlusionState.contains(.visible) else { return 0.0 }
        let frame = window.frame
        guard frame.width > 20, frame.height > 20,
              let primaryH = NSScreen.screens.first?.frame.height else { return 1.0 }
        let winQ = CGRect(x: frame.minX, y: primaryH - frame.maxY, width: frame.width, height: frame.height)
        guard let list = CGWindowListCopyWindowInfo(
            [.optionOnScreenAboveWindow, .excludeDesktopElements],
            CGWindowID(window.windowNumber)
        ) as? [[String: Any]] else { return 1.0 }

        let myPID = ProcessInfo.processInfo.processIdentifier
        var occluders = [CGRect]()
        for info in list {
            let layer = info[kCGWindowLayer as String] as? Int ?? 0
            let alpha = info[kCGWindowAlpha as String] as? Double ?? 1.0
            let pid = info[kCGWindowOwnerPID as String] as? pid_t ?? 0
            guard layer == 0, alpha > 0.05, pid != myPID,
                  let bDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bDict),
                  rect.intersects(winQ) else { continue }
            occluders.append(rect)
        }
        guard !occluders.isEmpty else { return 1.0 }

        let inset = winQ.insetBy(dx: 6, dy: 6)
        guard inset.width > 4, inset.height > 4 else { return 1.0 }
        var visiblePts = 0
        for row in 0..<5 {
            let py = inset.minY + (CGFloat(row) + 0.5) / 5.0 * inset.height
            for col in 0..<5 {
                let px = inset.minX + (CGFloat(col) + 0.5) / 5.0 * inset.width
                let pt = CGPoint(x: px, y: py)
                if !occluders.contains(where: { $0.contains(pt) }) {
                    visiblePts += 1
                }
            }
        }
        return Double(visiblePts) / 25.0
    }
}

/// Lazy chapter thumbnail cell used in the Chapter Picker popover.
private struct ChapterThumbView: View {
    let film: Film
    let time: Double
    let cropInset: Int
    let cropHeight: Int
    let isHDR: Bool
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.08))
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "film")
                    .font(.caption)
                    .foregroundStyle(.white.opacity(0.35))
            }
        }
        .frame(width: 72, height: 40)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: Int(time)) {
            guard film.url.isFileURL else { return }
            if let data = await ThumbnailPreviewer.shared.thumbnail(
                for: film, at: time, cropInset: cropInset, cropHeight: cropHeight, isHDR: isHDR
            ), !Task.isCancelled {
                image = NSImage(data: data)
            }
        }
    }
}

/// Interactive VisionKit Live Text overlay active only while paused; passes clicks through on non-text areas
/// so single-click HUD toggle and double-click fullscreen continue working seamlessly.
private struct PausedLiveTextOverlay: NSViewRepresentable {
    let mediaPath: String
    let time: Double
    let cropInset: Int
    let cropHeight: Int

    @MainActor
    final class HostView: NSView {
        let imageView = NSImageView()
        let overlay = ImageAnalysisOverlayView()
        var analyzeTask: Task<Void, Never>?
        var lastKey = ""

        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            imageView.imageScaling = .scaleAxesIndependently
            imageView.alphaValue = 0.001
            overlay.trackingImageView = imageView
            overlay.isSupplementaryInterfaceHidden = true
            addSubview(imageView)
            addSubview(overlay)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil {
                analyzeTask?.cancel()
                analyzeTask = nil
            }
        }

        override func layout() {
            super.layout()
            imageView.frame = bounds
            overlay.frame = bounds
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            let local = convert(point, from: superview)
            guard bounds.contains(local), overlay.analysis != nil else { return nil }
            if overlay.hasActiveTextSelection || overlay.analysisHasText(at: local) || overlay.hasInteractiveItem(at: local) {
                return overlay.hitTest(local)
            }
            return nil
        }

        func update(mediaPath: String, time: Double, cropInset: Int, cropHeight: Int) {
            guard ImageAnalyzer.isSupported else { return }
            let bucket = Int((time * 5.0).rounded())
            let key = "\(mediaPath)|\(bucket)|\(cropInset)"
            guard key != lastKey else { return }
            lastKey = key
            analyzeTask?.cancel()
            overlay.analysis = nil
            imageView.image = nil

            analyzeTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(160))
                guard !Task.isCancelled else { return }
                let img: (ns: NSImage, cg: CGImage)? = await Task.detached(priority: .utility) { () -> (NSImage, CGImage)? in
                    var vf = [String]()
                    if cropInset > 0 && cropHeight > cropInset * 2 {
                        vf.append("crop=iw:\(cropHeight - 2 * cropInset):0:\(cropInset)")
                    }
                    vf.append("scale=1280:-2:flags=bilinear")
                    let task = Process()
                    task.executableURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")
                    task.qualityOfService = .utility
                    task.arguments = [
                        "-nostdin", "-v", "error", "-an", "-sn", "-dn",
                        "-ss", String(format: "%.2f", max(0, time)),
                        "-i", mediaPath, "-frames:v", "1",
                        "-vf", vf.joined(separator: ","),
                        "-f", "image2pipe", "-vcodec", "png", "-"
                    ]
                    let pipe = Pipe()
                    task.standardOutput = pipe
                    task.standardError = FileHandle.nullDevice
                    do { try task.run() } catch { return nil }
                    let data = pipe.fileHandleForReading.readDataToEndOfFile()
                    task.waitUntilExit()
                    guard task.terminationStatus == 0,
                          let nsImg = NSImage(data: data),
                          let cgImg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
                    return (nsImg, cgImg)
                }.value

                guard !Task.isCancelled, let img else { return }
                let analyzer = ImageAnalyzer()
                let config = ImageAnalyzer.Configuration([.text])
                guard let analysis = try? await analyzer.analyze(img.cg, orientation: .up, configuration: config),
                      !Task.isCancelled else { return }
                await MainActor.run {
                    guard let self, self.lastKey == key else { return }
                    self.imageView.image = img.ns
                    self.overlay.analysis = analysis
                    self.overlay.preferredInteractionTypes = [.textSelection]
                    self.overlay.isSupplementaryInterfaceHidden = true
                }
            }
        }
    }

    func makeNSView(context: Context) -> HostView {
        let host = HostView(frame: .zero)
        host.update(mediaPath: mediaPath, time: time, cropInset: cropInset, cropHeight: cropHeight)
        return host
    }

    func updateNSView(_ host: HostView, context: Context) {
        host.update(mediaPath: mediaPath, time: time, cropInset: cropInset, cropHeight: cropHeight)
    }
}

'''

s = replace_exact(s,
r'''/// Locked per-cue speaker subtitle anchor so text never wobbles mid-sentence while reading.
private struct PinnedSpeakerPlacement: Equatable {''',
helpers_code + r'''/// Locked per-cue speaker subtitle anchor so text never wobbles mid-sentence while reading.
private struct PinnedSpeakerPlacement: Equatable {''', "playback inject helpers")

s = replace_exact(s,
r'''    @AppStorage("autoplayNextEpisode") private var autoplayNextEpisode = true''',
r'''    @AppStorage("autoplayNextEpisode") private var autoplayNextEpisode = true
    @AppStorage("autoPiPOnBackground") private var autoPiPOnBackground = false''', "Screening autoPiP AppStorage")

s = replace_exact(s,
r'''    @State private var containerSize: CGSize = .zero
    @State private var pinnedPlacement: PinnedSpeakerPlacement?''',
r'''    @State private var containerSize: CGSize = .zero
    @State private var pinnedPlacement: PinnedSpeakerPlacement?
    @State private var lockedCueText = ""
    @State private var enteredViaAutoPiP = false
    @State private var wholeWindowVisibleSince: Date?
    @State private var autoPiPTask: Task<Void, Never>?''', "Screening new State vars")

s = replace_exact(s,
r'''    private var chapterPopoverButton: some View {
        let currentIdx = player.chapterMarks.lastIndex { $0.time <= player.time + 1.5 } ?? 0
        return Button {
            audioOpen = false
            subOpen = false
            ambientOpen = false
            chaptersOpen.toggle()
        } label: {
            Image(systemName: "list.bullet").frame(width: 28, height: 28)
        }
        .help("Chapters (K)").accessibilityLabel("Chapters")
        .popover(isPresented: $chaptersOpen) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Chapters").font(.caption).foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(player.chapterMarks.enumerated()), id: \.element.id) { idx, mark in
                            let label = mark.title.trimmingCharacters(in: .whitespacesAndNewlines)
                            Button {
                                player.seek(to: mark.time)
                                chaptersOpen = false
                            } label: {
                                HStack(spacing: 10) {
                                    Text(clock(mark.time))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .frame(width: 48, alignment: .leading)
                                    Text(label.isEmpty ? "Chapter \(idx + 1)" : label)
                                        .lineLimit(1)
                                    Spacer()
                                    if idx == currentIdx {
                                        Image(systemName: "checkmark").foregroundStyle(.orange)
                                    }
                                }
                                .padding(.vertical, 4)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.trailing, 4)
                }
                .frame(height: min(CGFloat(max(1, player.chapterMarks.count)) * 30, 260))
            }
            .font(.subheadline)
            .padding(14)
            .frame(width: 270)
            .tint(.orange)
            .onHover { hovering in
                popoverHovered = hovering
                if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
            }
        }
    }''',
r'''    private var chapterPopoverContent: some View {
        let currentIdx = player.chapterMarks.lastIndex { $0.time <= player.time + 1.5 } ?? 0
        return VStack(alignment: .leading, spacing: 8) {
            Text("Chapters").font(.caption).foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(player.chapterMarks.enumerated()), id: \.element.id) { idx, mark in
                        let label = mark.title.trimmingCharacters(in: .whitespacesAndNewlines)
                        Button {
                            player.seek(to: mark.time)
                            chaptersOpen = false
                        } label: {
                            HStack(spacing: 10) {
                                ChapterThumbView(
                                    film: player.film,
                                    time: mark.time,
                                    cropInset: player.cropInset,
                                    cropHeight: player.cropHeight,
                                    isHDR: player.isHDR
                                )
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(label.isEmpty ? "Chapter \(idx + 1)" : label)
                                        .lineLimit(1)
                                    Text(clock(mark.time))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if idx == currentIdx {
                                    Image(systemName: "checkmark").foregroundStyle(.orange)
                                }
                            }
                            .padding(.vertical, 3)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.trailing, 4)
            }
            .frame(height: min(CGFloat(max(1, player.chapterMarks.count)) * 52, 300))
        }
        .font(.subheadline)
        .padding(14)
        .frame(width: 316)
        .tint(.orange)
        .onHover { hovering in
            popoverHovered = hovering
            if hovering { hideTask?.cancel() } else { scheduleAutoHide() }
        }
    }''', "Screening chapterPopoverContent with thumbnails")

s = replace_exact(s,
r'''                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    if player.chapters { chapterPopoverButton }
                    ambientPopoverButton''',
r'''                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    ambientPopoverButton''', "Screening remove chapters button from HUD")

s = replace_exact(s,
r'''            HStack(spacing: 10) {
                Text(clock(displayTime))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white.opacity(0.80))
                    .frame(minWidth: 44, alignment: .leading)''',
r'''            HStack(spacing: 10) {
                Group {
                    if player.chapters {
                        Button {
                            audioOpen = false
                            subOpen = false
                            ambientOpen = false
                            chaptersOpen.toggle()
                        } label: {
                            Text(clock(displayTime))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.white.opacity(0.86))
                                .frame(minWidth: 44, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("Chapters (K)")
                    } else {
                        Text(clock(displayTime))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.white.opacity(0.80))
                            .frame(minWidth: 44, alignment: .leading)
                    }
                }
                .popover(isPresented: $chaptersOpen) {
                    chapterPopoverContent
                }''', "Screening clickable timestamp chapter popover")

s = replace_exact(s,
r'''                    ScrubPreviewCard(
                        film: player.film,
                        time: preview.time,
                        cropInset: player.cropInset,
                        cropHeight: player.cropHeight,
                        chapter: chapterName(at: preview.time)
                    )''',
r'''                    ScrubPreviewCard(
                        film: player.film,
                        time: preview.time,
                        cropInset: player.cropInset,
                        cropHeight: player.cropHeight,
                        isHDR: player.isHDR,
                        chapter: chapterName(at: preview.time)
                    )''', "Screening ScrubPreviewCard isHDR")

m = re.search(
    r"    private func resolveSpeakerPosition\(.*?\n    private func updateNextCountdown\(\) \{",
    s,
    flags=re.DOTALL,
)
assert m is not None, "resolveSpeakerPosition..updateNextCountdown block not found"

new_speaker_block = r'''    private func resolveSpeakerPosition(container: CGSize,
                                        videoFrame: CGRect,
                                        text: String,
                                        layout: SpeakerLayout,
                                        speaker: ActiveSpeaker,
                                        preferredSlot: Int?) -> PinnedSpeakerPlacement? {
        let maxW = min(container.width * 0.44, max(240, videoFrame.width * 0.42))
        let est = estimateSubtitleSize(text: text, maxWidth: maxW)

        let sideMargin: CGFloat = 28
        let topMargin: CGFloat = player.secondarySubtitleText.isEmpty ? 64 : 132
        let bottomMargin: CGFloat = 32

        let minCX = sideMargin + est.width / 2
        let maxCX = max(minCX, container.width - sideMargin - est.width / 2)
        let minCY = topMargin + est.height / 2
        let maxCY = max(minCY, container.height - bottomMargin - est.height / 2)

        func clampPoint(_ p: CGPoint) -> CGPoint {
            CGPoint(x: min(maxCX, max(minCX, p.x)), y: min(maxCY, max(minCY, p.y)))
        }

        func toHeadRect(_ norm: CGRect) -> CGRect {
            let base = CGRect(
                x: videoFrame.minX + norm.minX * videoFrame.width,
                y: videoFrame.minY + norm.minY * videoFrame.height,
                width: norm.width * videoFrame.width,
                height: norm.height * videoFrame.height
            )
            let padX = max(18, base.width * 0.22)
            let padTop = max(22, base.height * 0.42)
            let padBot = max(20, base.height * 0.26)
            return CGRect(
                x: base.minX - padX,
                y: base.minY - padTop,
                width: base.width + padX * 2,
                height: base.height + padTop + padBot
            )
        }

        let speakerHead = toHeadRect(speaker.speakerBox)
        let allHeadRects = layout.allFaceBoxes.map(toHeadRect)
        let mouthPt = CGPoint(
            x: videoFrame.minX + speaker.mouthPoint.x * videoFrame.width,
            y: videoFrame.minY + speaker.mouthPoint.y * videoFrame.height
        )

        let leftSpace = speakerHead.minX - sideMargin
        let rightSpace = (container.width - sideMargin) - speakerHead.maxX
        let openSideRight = rightSpace >= leftSpace
        let sideOffset = speakerHead.width * 0.5 + est.width * 0.5 + 14

        let rawCandidates: [(slot: Int, pt: CGPoint)] = [
            (0, CGPoint(x: mouthPt.x, y: speakerHead.maxY + est.height * 0.5 + 10)),
            (1, CGPoint(x: openSideRight ? speakerHead.midX + sideOffset : speakerHead.midX - sideOffset, y: mouthPt.y + 16)),
            (2, CGPoint(x: openSideRight ? speakerHead.midX - sideOffset : speakerHead.midX + sideOffset, y: mouthPt.y + 16)),
            (3, CGPoint(x: mouthPt.x, y: speakerHead.maxY + est.height * 0.5 + 46)),
            (4, CGPoint(x: openSideRight ? speakerHead.midX + sideOffset : speakerHead.midX - sideOffset, y: speakerHead.maxY + est.height * 0.4)),
            (5, CGPoint(x: openSideRight ? speakerHead.midX - sideOffset : speakerHead.midX + sideOffset, y: speakerHead.maxY + est.height * 0.4)),
            (6, CGPoint(x: speakerHead.midX, y: speakerHead.minY - est.height * 0.5 - 12))
        ]

        func overlapsAnyHead(_ center: CGPoint) -> Bool {
            let subRect = CGRect(x: center.x - est.width / 2, y: center.y - est.height / 2, width: est.width, height: est.height)
            return allHeadRects.contains { $0.intersects(subRect) }
        }

        if let preferredSlot,
           let pref = rawCandidates.first(where: { $0.slot == preferredSlot }) {
            let clamped = clampPoint(pref.pt)
            if !overlapsAnyHead(clamped) {
                return PinnedSpeakerPlacement(
                    center: clamped, maxWidth: maxW, estSize: est,
                    slot: preferredSlot, speakerID: speaker.speakerID,
                    speakerCenter: CGPoint(x: speakerHead.midX, y: speakerHead.midY)
                )
            }
        }

        for cand in rawCandidates {
            let clamped = clampPoint(cand.pt)
            if !overlapsAnyHead(clamped) {
                return PinnedSpeakerPlacement(
                    center: clamped, maxWidth: maxW, estSize: est,
                    slot: cand.slot, speakerID: speaker.speakerID,
                    speakerCenter: CGPoint(x: speakerHead.midX, y: speakerHead.midY)
                )
            }
        }

        return nil
    }

    private func refreshPinnedPlacement(forceRelock: Bool) {
        let text = player.subtitleText
        guard subPlacementMode == "speaker",
              !text.isEmpty,
              containerSize.width > 100, containerSize.height > 100 else {
            lockedCueText = ""
            if pinnedPlacement != nil { pinnedPlacement = nil }
            return
        }

        if !forceRelock && text == lockedCueText {
            return
        }
        lockedCueText = text

        guard !isDualSpeakerCue(text),
              let layout = player.speakerLayout,
              let speaker = layout.activeSpeaker else {
            pinnedPlacement = nil
            return
        }

        let vFrame = videoRect(in: containerSize)
        let preferredSlot = (pinnedPlacement?.speakerID == speaker.speakerID) ? pinnedPlacement?.slot : nil
        pinnedPlacement = resolveSpeakerPosition(
            container: containerSize,
            videoFrame: vFrame,
            text: text,
            layout: layout,
            speaker: speaker,
            preferredSlot: preferredSlot
        )
    }

    private func evaluateAutoPiP() {
        guard autoPiPOnBackground,
              player.ready,
              !player.inAirPlayVideo,
              let win = player.surface.window ?? NSApp.mainWindow else {
            wholeWindowVisibleSince = nil
            return
        }

        let visibleFrac = WindowVisibilityHelper.visibleFraction(of: win)
        if !player.inPiP {
            wholeWindowVisibleSince = nil
            let leavingView = !NSApp.isActive || !win.isOnActiveSpace || win.isMiniaturized || !win.occlusionState.contains(.visible)
            if !player.paused && leavingView && visibleFrac < 0.25 {
                enteredViaAutoPiP = true
                player.togglePiP()
            }
        } else if enteredViaAutoPiP {
            let wholeInView = visibleFrac >= 0.99
            if wholeInView {
                if let since = wholeWindowVisibleSince {
                    if Date().timeIntervalSince(since) >= 1.1 {
                        enteredViaAutoPiP = false
                        wholeWindowVisibleSince = nil
                        player.togglePiP()
                    }
                } else {
                    wholeWindowVisibleSince = Date()
                }
            } else {
                wholeWindowVisibleSince = nil
            }
        }
    }

    private func updateNextCountdown() {'''

s = s[:m.start()] + new_speaker_block + s[m.end():]

s = replace_exact(s,
r'''                if player.inPiP {
                    pipOverlay''',
r'''                if player.paused && player.ready && !player.inPiP && !player.inAirPlayVideo && player.film.url.isFileURL && vFrame.width > 60 && vFrame.height > 60 {
                    PausedLiveTextOverlay(
                        mediaPath: player.liveTextMediaPath,
                        time: player.time,
                        cropInset: player.cropInset,
                        cropHeight: player.cropHeight
                    )
                    .frame(width: vFrame.width, height: vFrame.height)
                    .position(x: vFrame.midX, y: vFrame.midY)
                }

                if player.inPiP {
                    pipOverlay''', "Screening PausedLiveTextOverlay")

s = replace_exact(s,
r'''        .onChange(of: player.paused) { _, isPaused in
            if isPaused { showHUD() } else { scheduleAutoHide() }
            updateNextCountdown()
            refreshPinnedPlacement(forceRelock: true)
        }
        .onChange(of: hudVisible) { _, _ in
            refreshPinnedPlacement(forceRelock: true)
        }
        .onChange(of: player.subtitleText) { _, _ in
            refreshPinnedPlacement(forceRelock: true)
        }
        .onChange(of: player.speakerLayout) { _, _ in
            refreshPinnedPlacement(forceRelock: false)
        }''',
r'''        .onChange(of: player.paused) { _, isPaused in
            if isPaused { showHUD() } else { scheduleAutoHide() }
            updateNextCountdown()
        }
        .onChange(of: player.inPiP) { _, active in
            if !active {
                enteredViaAutoPiP = false
                wholeWindowVisibleSince = nil
            }
        }
        .onChange(of: player.subtitleText) { _, _ in
            refreshPinnedPlacement(forceRelock: true)
        }''', "Screening strict per-cue lock onChange")

s = replace_exact(s,
r'''        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            player.updateDisplayEffects()
        }''',
r'''        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didChangeScreenParametersNotification)) { _ in
            player.updateDisplayEffects()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            evaluateAutoPiP()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            evaluateAutoPiP()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification)) { _ in
            evaluateAutoPiP()
        }''', "Screening Auto-PiP notifications")

s = replace_exact(s,
r'''        .task {
            focused = true
            scheduleAutoHide()''',
r'''        .task {
            focused = true
            scheduleAutoHide()
            if autoPiPTask == nil {
                autoPiPTask = Task {
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .milliseconds(250))
                        guard !Task.isCancelled else { break }
                        evaluateAutoPiP()
                    }
                }
            }''', "Screening Auto-PiP polling task")

s = replace_exact(s,
r'''            hideTask?.cancel()
            countdownTask?.cancel()''',
r'''            autoPiPTask?.cancel()
            autoPiPTask = nil
            hideTask?.cancel()
            countdownTask?.cancel()''', "Screening cleanup autoPiPTask")

pb.write_text(s)
print("Patched playback.swift")
EOF