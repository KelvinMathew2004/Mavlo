import AppKit
import AVFoundation
import Combine
import CoreMedia
import Foundation
#if canImport(GroupActivities)
import GroupActivities
#endif

#if canImport(GroupActivities)
@available(macOS 12.0, *)
struct MavloSharePlayActivity: GroupActivity {
    static let activityIdentifier = "com.kelvinmathew.mavlo.watchtogether"

    let itemID: String
    let title: String
    let subtitle: String

    var metadata: GroupActivityMetadata {
        var meta = GroupActivityMetadata()
        meta.title = title
        meta.subtitle = subtitle.isEmpty ? "Mavlo Watch Party" : subtitle
        meta.type = .watchTogether
        meta.fallbackURL = URL(string: "https://github.com/KelvinMathew2004")
        return meta
    }
}

@available(macOS 12.0, *)
private struct SharePlayCatchupMessage: Codable, Sendable {
    let time: Double
    let paused: Bool
    let speed: Double
    let sentAt: TimeInterval
}
#endif

@available(macOS 12.0, *)
private final class MavloPlaybackControlDelegate: NSObject, AVPlaybackCoordinatorPlaybackControlDelegate, @unchecked Sendable {
    var onPlay: ((Float, CMTime, CMTime, Bool, @escaping () -> Void) -> Void)?
    var onPause: ((Bool, @escaping () -> Void) -> Void)?
    var onSeek: ((CMTime, Bool, @escaping () -> Void) -> Void)?
    var onBuffer: ((@escaping () -> Void) -> Void)?

    func playbackCoordinator(
        _ coordinator: AVDelegatingPlaybackCoordinator,
        didIssue playCommand: AVDelegatingPlaybackCoordinatorPlayCommand,
        completionHandler: @escaping () -> Void
    ) {
        let rate = playCommand.rate
        let itemTime = playCommand.itemTime
        let hostClockTime = playCommand.hostClockTime
        let isRemote = playCommand.originator != nil
        DispatchQueue.main.async { [weak self] in
            guard let onPlay = self?.onPlay else {
                completionHandler()
                return
            }
            onPlay(rate, itemTime, hostClockTime, isRemote, completionHandler)
        }
    }

    func playbackCoordinator(
        _ coordinator: AVDelegatingPlaybackCoordinator,
        didIssue pauseCommand: AVDelegatingPlaybackCoordinatorPauseCommand,
        completionHandler: @escaping () -> Void
    ) {
        let isRemote = pauseCommand.originator != nil
        DispatchQueue.main.async { [weak self] in
            guard let onPause = self?.onPause else {
                completionHandler()
                return
            }
            onPause(isRemote, completionHandler)
        }
    }

    func playbackCoordinator(
        _ coordinator: AVDelegatingPlaybackCoordinator,
        didIssue seekCommand: AVDelegatingPlaybackCoordinatorSeekCommand,
        completionHandler: @escaping () -> Void
    ) {
        let itemTime = seekCommand.itemTime
        let isRemote = seekCommand.originator != nil
        DispatchQueue.main.async { [weak self] in
            guard let onSeek = self?.onSeek else {
                completionHandler()
                return
            }
            onSeek(itemTime, isRemote, completionHandler)
        }
    }

    func playbackCoordinator(
        _ coordinator: AVDelegatingPlaybackCoordinator,
        didIssue bufferingCommand: AVDelegatingPlaybackCoordinatorBufferingCommand,
        completionHandler: @escaping () -> Void
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let onBuffer = self?.onBuffer else {
                completionHandler()
                return
            }
            onBuffer(completionHandler)
        }
    }
}

@MainActor
final class SharePlayController: ObservableObject {
    @Published private(set) var isActive = false
    @Published private(set) var participantCount = 0
    @Published private(set) var statusLabel = ""

    var onRemoteSync: ((Double, Bool, Double, Bool) -> Void)?
    var onStatusToast: ((String) -> Void)?
    var currentStateProvider: (() -> (time: Double, paused: Bool, speed: Double))?

    #if canImport(GroupActivities)
    private let groupStateObserver = GroupStateObserver()
    private var session: GroupSession<MavloSharePlayActivity>?
    private var messenger: GroupSessionMessenger?
    private var playbackDelegate: MavloPlaybackControlDelegate?
    private var playbackCoordinator: AVDelegatingPlaybackCoordinator?
    private var timebase: CMTimebase?
    private var tasks = Set<Task<Void, Never>>()
    private var subscriptions = Set<AnyCancellable>()
    private var sessionListenerTask: Task<Void, Never>?
    private var suppressBroadcastUntil: Date = .distantPast
    private var suppressLocalEchoUntil: Date = .distantPast
    private var lastBroadcastTime: Double = -1
    private var lastBroadcastPaused: Bool?
    private var lastBroadcastSpeed: Double = 1.0
    private var lastParticipantCount: Int = 0
    #endif

    var isEligibleForGroupSession: Bool {
        #if canImport(GroupActivities)
        return groupStateObserver.isEligibleForGroupSession
        #else
        return false
        #endif
    }

    var isSuppressingEcho: Bool {
        #if canImport(GroupActivities)
        return Date() < suppressBroadcastUntil
        #else
        return false
        #endif
    }

    static var hasGroupSessionEntitlement: Bool {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "provisionprofile")
            ?? Bundle.main.bundleURL.appendingPathComponent("Contents/embedded.provisionprofile") as URL?,
              FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url),
              let raw = String(data: data, encoding: .isoLatin1) else {
            return false
        }
        return raw.contains("com.apple.developer.group-session")
    }

    func startListening() {
        #if canImport(GroupActivities)
        guard #available(macOS 12.0, *), sessionListenerTask == nil else { return }
        sessionListenerTask = Task { [weak self] in
            for await newSession in MavloSharePlayActivity.sessions() {
                self?.configure(session: newSession)
            }
        }
        #endif
    }

    func stopListening() {
        #if canImport(GroupActivities)
        sessionListenerTask?.cancel()
        sessionListenerTask = nil
        #endif
    }

    func start(itemID: String, title: String, subtitle: String = "") {
        #if canImport(GroupActivities)
        guard #available(macOS 12.0, *) else {
            onStatusToast?("SharePlay requires macOS 12 or later")
            return
        }
        guard Self.hasGroupSessionEntitlement else {
            onStatusToast?("Drop your Developer ID .provisionprofile in the Mavlo folder and rebuild to enable SharePlay")
            return
        }
        startListening()
        let activity = MavloSharePlayActivity(itemID: itemID, title: title, subtitle: subtitle)

        Task { [weak self] in
            guard let self else { return }
            let prep = await activity.prepareForActivation()
            switch prep {
            case .activationPreferred:
                do {
                    _ = try await activity.activate()
                    self.onStatusToast?("SharePlay active · syncing over FaceTime")
                } catch {
                    self.presentSharingSheet(for: activity)
                }
            case .activationDisabled:
                self.presentSharingSheet(for: activity)
            case .cancelled:
                break
            @unknown default:
                break
            }
        }
        #else
        onStatusToast?("SharePlay is unavailable in this build")
        #endif
    }

    #if canImport(GroupActivities)
    private func presentSharingSheet(for activity: MavloSharePlayActivity) {
        if #available(macOS 13.0, *) {
            do {
                let controller = try GroupActivitySharingController(activity)
                if let hostVC = NSApp.keyWindow?.contentViewController ?? NSApp.mainWindow?.contentViewController {
                    hostVC.presentAsSheet(controller)
                    return
                }
            } catch {
                onStatusToast?("SharePlay picker failed: \(error.localizedDescription)")
                return
            }
        }
        onStatusToast?("Start a FaceTime call or Messages chat to use SharePlay")
    }
    #endif

    func leave() {
        #if canImport(GroupActivities)
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        subscriptions.removeAll()
        session?.leave()
        session = nil
        messenger = nil
        playbackCoordinator = nil
        playbackDelegate = nil
        timebase = nil
        lastBroadcastTime = -1
        lastBroadcastPaused = nil
        lastBroadcastSpeed = 1.0
        lastParticipantCount = 0
        #endif
        isActive = false
        participantCount = 0
        statusLabel = ""
    }

    func broadcastLocalAction(time: Double, paused: Bool, speed: Double) {
        #if canImport(GroupActivities)
        guard isActive, !isSuppressingEcho, let coordinator = playbackCoordinator else { return }
        let safeTime = max(0, time)
        let safeSpeed = speed > 0 ? speed : 1.0

        suppressLocalEchoUntil = Date().addingTimeInterval(0.85)
        updateTimebase(time: safeTime, paused: paused, speed: safeSpeed)

        let didSeek = lastBroadcastTime < 0 || abs(safeTime - lastBroadcastTime) > 1.25
        let didRateChange = (lastBroadcastPaused == nil)
            || (paused != lastBroadcastPaused)
            || (!paused && abs(safeSpeed - lastBroadcastSpeed) > 0.01)

        if didSeek {
            coordinator.coordinateSeek(
                to: CMTime(seconds: safeTime, preferredTimescale: 600),
                options: []
            )
        }
        if didRateChange {
            coordinator.coordinateRateChange(
                to: paused ? 0.0 : Float(safeSpeed),
                options: []
            )
        }

        lastBroadcastTime = safeTime
        lastBroadcastPaused = paused
        lastBroadcastSpeed = safeSpeed
        #endif
    }

    #if canImport(GroupActivities)
    private func updateTimebase(time: Double, paused: Bool, speed: Double) {
        guard let tb = timebase else { return }
        CMTimebaseSetTime(tb, time: CMTime(seconds: max(0, time), preferredTimescale: 600))
        CMTimebaseSetRate(tb, rate: paused ? 0.0 : max(0.25, speed))
    }

    @available(macOS 12.0, *)
    private func configure(session newSession: GroupSession<MavloSharePlayActivity>) {
        leave()
        session = newSession
        let newMessenger = GroupSessionMessenger(session: newSession)
        messenger = newMessenger

        var tb: CMTimebase?
        if CMTimebaseCreateWithSourceClock(
            allocator: kCFAllocatorDefault,
            sourceClock: CMClockGetHostTimeClock(),
            timebaseOut: &tb
        ) == noErr, let createdTB = tb {
            timebase = createdTB
            if let st = currentStateProvider?() {
                updateTimebase(time: st.time, paused: st.paused, speed: st.speed)
            }
        }

        let delegate = MavloPlaybackControlDelegate()
        delegate.onPlay = { [weak self] rate, itemTime, hostClockTime, isRemote, done in
            guard let self else { done(); return }
            if !isRemote && Date() < self.suppressLocalEchoUntil {
                done()
                return
            }
            let cur = self.currentStateProvider?()
            var targetTime = cur?.time ?? 0
            if itemTime.isNumeric {
                targetTime = max(0, itemTime.seconds)
                if hostClockTime.isNumeric {
                    let nowHost = CMClockGetTime(CMClockGetHostTimeClock())
                    let elapsed = CMTimeSubtract(nowHost, hostClockTime).seconds
                    if elapsed.isFinite && abs(elapsed) < 5.0 {
                        targetTime = max(0, targetTime + elapsed * Double(rate > 0 ? rate : 1.0))
                    }
                }
            }
            let targetSpeed = Double(rate > 0 ? rate : 1.0)
            self.suppressBroadcastUntil = Date().addingTimeInterval(0.75)
            self.updateTimebase(time: targetTime, paused: false, speed: targetSpeed)
            self.lastBroadcastTime = targetTime
            self.lastBroadcastPaused = false
            self.lastBroadcastSpeed = targetSpeed
            self.onRemoteSync?(targetTime, false, targetSpeed, false)
            done()
        }
        delegate.onPause = { [weak self] isRemote, done in
            guard let self else { done(); return }
            if !isRemote && Date() < self.suppressLocalEchoUntil {
                done()
                return
            }
            let cur = self.currentStateProvider?()
            let t = cur?.time ?? 0
            let sp = cur?.speed ?? 1.0
            self.suppressBroadcastUntil = Date().addingTimeInterval(0.75)
            self.updateTimebase(time: t, paused: true, speed: sp)
            self.lastBroadcastTime = t
            self.lastBroadcastPaused = true
            self.lastBroadcastSpeed = sp
            self.onRemoteSync?(t, true, sp, false)
            done()
        }
        delegate.onSeek = { [weak self] itemTime, isRemote, done in
            guard let self else { done(); return }
            if !isRemote && Date() < self.suppressLocalEchoUntil {
                done()
                return
            }
            if itemTime.isNumeric {
                let cur = self.currentStateProvider?()
                let t = max(0, itemTime.seconds)
                let paused = cur?.paused ?? false
                let sp = cur?.speed ?? 1.0
                self.suppressBroadcastUntil = Date().addingTimeInterval(0.75)
                self.updateTimebase(time: t, paused: paused, speed: sp)
                self.lastBroadcastTime = t
                self.lastBroadcastPaused = paused
                self.lastBroadcastSpeed = sp
                self.onRemoteSync?(t, paused, sp, false)
            }
            done()
        }
        delegate.onBuffer = { done in
            done()
        }

        let coordinator = AVDelegatingPlaybackCoordinator(playbackControlDelegate: delegate)
        coordinator.transitionToItem(
            withIdentifier: newSession.activity.itemID,
            proposingInitialTimingBasedOn: timebase
        )
        coordinator.coordinateWithSession(newSession)
        playbackDelegate = delegate
        playbackCoordinator = coordinator

        newSession.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                guard let self else { return }
                switch state {
                case .joined:
                    self.isActive = true
                    self.updateStatusLabel()
                    self.onStatusToast?("SharePlay connected")
                case .invalidated:
                    self.leave()
                    self.onStatusToast?("SharePlay ended")
                default:
                    break
                }
            }
            .store(in: &subscriptions)

        newSession.$activeParticipants
            .receive(on: RunLoop.main)
            .sink { [weak self] participants in
                guard let self else { return }
                let prev = self.lastParticipantCount
                self.participantCount = participants.count
                self.lastParticipantCount = participants.count
                self.updateStatusLabel()
                if prev > 0 && participants.count > prev, let st = self.currentStateProvider?() {
                    let msg = SharePlayCatchupMessage(
                        time: st.time,
                        paused: st.paused,
                        speed: st.speed,
                        sentAt: Date().timeIntervalSince1970
                    )
                    Task { try? await newMessenger.send(msg) }
                }
            }
            .store(in: &subscriptions)

        let catchupTask = Task { [weak self] in
            for await (msg, _) in newMessenger.messages(of: SharePlayCatchupMessage.self) {
                guard let self else { break }
                let age = max(0, Date().timeIntervalSince1970 - msg.sentAt)
                let compensated = msg.paused ? msg.time : msg.time + min(age, 2.0) * msg.speed
                self.suppressBroadcastUntil = Date().addingTimeInterval(0.75)
                self.updateTimebase(time: compensated, paused: msg.paused, speed: msg.speed)
                self.lastBroadcastTime = compensated
                self.lastBroadcastPaused = msg.paused
                self.lastBroadcastSpeed = msg.speed
                self.onRemoteSync?(compensated, msg.paused, msg.speed, false)
            }
        }
        tasks.insert(catchupTask)

        newSession.join()
    }

    private func updateStatusLabel() {
        statusLabel = "SharePlay (\(max(1, participantCount)))"
    }
    #endif
}
