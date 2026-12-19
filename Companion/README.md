# Mavlo Companion prototype

The Apple TV prototype uses SwiftUI and the native AVKit player, including the system's Siri Remote playback controls. The same source builds for iPad and iPhone. It accepts direct HTTPS video and HLS URLs, reports unsupported or unreachable media, and resumes a previously entered finite video on that device. It stores a SHA-256 URL digest and a position in preferences. Entered addresses and query tokens stay in session memory.

## Build and run

From the repository root, with Xcode 27 installed on an Apple silicon Mac:

```sh
bash Companion/build-simulator.sh tvos
bash Companion/build-simulator.sh ios
swiftc PlaybackResume.swift Companion/MediaAddress.swift Tests/CompanionMediaTests.swift -o /tmp/mavlo-companion-tests
/tmp/mavlo-companion-tests
```

The builds create independent simulator bundles in `.build/companion-tvos` and `.build/companion-ios`. Boot the relevant simulator and install the matching bundle with `xcrun simctl install booted <path-to-app>`. Launch it with `xcrun simctl launch booted local.Mavlo.Companion`. A physical-device build still needs an Xcode target, signing and provisioning for the intended platform.

## Verification

The shared source compiled and the simulator bundles passed ad-hoc code-signature verification for tvOS and iOS 27. The iPhone 18 Pro and iPad Pro 13-inch (M5) simulator smoke tests launched the app and displayed its opening controls. The URL and resume policy tests passed. The iPhone also played Apple’s public HLS test stream. The persisted position was about 24.8 seconds, and after terminating and relaunching the app the stream resumed past 30 seconds. The tvOS 27 simulator played the same HLS stream and resumed at about 27 seconds after relaunching from a saved position near 23 seconds. Siri Remote and output verification still require Apple TV hardware.

## Platform evaluation

| Platform | Prototype | Follow-up |
| --- | --- | --- |
| Apple TV | Native focus, system player and HTTPS/HLS playback path | Exercise Siri Remote, HDR/Dolby audio, accessibility, and storage behavior on real hardware. |
| iPad | Shared SwiftUI and AVKit source | Add library browsing, file imports, split layouts and downloads with mobile background transfer. |
| iPhone | Shared SwiftUI and AVKit source | Test compact interactions, rotation, interruptions and cellular transfer behavior. |

Native AVKit playback is limited to the formats and audio paths available on each platform. The Mac's libmpv, CoreAudio exclusive mode, Atmos FourCC patch, server catalogues, offline downloads, and continuity cannot be assumed to work on these devices. A production companion needs a shared authenticated catalogue, stable provider/edition identifiers, and a platform-specific playback capability model before it can participate in Mavlo's cross-device watch-state reconciliation. Test those paths with media servers and representative hardware before describing format or Atmos parity.
