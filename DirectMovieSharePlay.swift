import AppKit
import Combine
import CryptoKit
import Foundation
import GroupActivities
import Security

struct DirectMovieActivity: GroupActivity {
    static let activityIdentifier = "com.kelvinmathew.mavlo.original-movie"
    let shareID: UUID
    let title: String
    let format: String
    let hostKey: Data

    var metadata: GroupActivityMetadata {
        var value = GroupActivityMetadata()
        value.type = .watchTogether
        value.title = title
        value.subtitle = "Original movie from the host’s Mac"
        return value
    }
}

private struct DirectMovieDescription: Codable, Sendable {
    let shareID: UUID
    let type: String
    let sdp: String
    var signature: Data?

    func signedBytes(recipient: UUID) -> Data {
        Data("\(shareID.uuidString)\n\(recipient.uuidString)\n\(type)\n\(sdp)".utf8)
    }
}

@MainActor
final class DirectMovieSharePlay: ObservableObject {
    @Published private(set) var hosting = false

    private struct Host {
        let activity: DirectMovieActivity
        let file: URL
        let key: P256.Signing.PrivateKey
        let state: () -> MovieStreamState?
    }

    private var preparedHost: Host?
    private var session: GroupSession<DirectMovieActivity>?
    private var messenger: GroupSessionMessenger?
    private var listener: Task<Void, Never>?
    private var incoming: Task<Void, Never>?
    private var transfer: Task<Void, Never>?
    private var deadline: Task<Void, Never>?
    private var lifetime = Set<AnyCancellable>()
    private var hostPeers: [Participant: DirectMoviePeer] = [:]
    private var connectedPeers = Set<Participant>()
    private var guest: DirectMoviePeer?
    private var guestToken: String?
    private var guestOffer: DirectMovieDescription?
    private var guestPort: UInt16?
    private var guestConnected = false
    private var guestOpened = false
    private var haveAnswer = false
    private var isLocalHost = false
    private var lastState: MovieStreamState?

    var onPlay: ((MovieStreamInvite) async throws -> Void)?
    var onGuestEnd: (() -> Void)?
    var onStatus: ((String) -> Void)?

    func listen() {
        guard listener == nil else { return }
        listener = Task { [weak self] in
            for await newSession in DirectMovieActivity.sessions() {
                self?.configure(newSession)
            }
        }
    }

    func start(file: URL, state: @escaping () -> MovieStreamState?) async throws {
        guard let task = SecTaskCreateFromSelf(nil),
              (SecTaskCopyValueForEntitlement(task, "com.apple.developer.group-session" as CFString, nil) as? Bool) == true,
              let initial = state(), initial.isValid,
              MovieStreamInvite.formats.contains(file.pathExtension.lowercased()) else { throw DirectMovieError.unavailable }
        stop()
        listen()
        let key = P256.Signing.PrivateKey()
        let activity = DirectMovieActivity(shareID: UUID(), title: initial.title,
                                           format: file.pathExtension.lowercased(), hostKey: key.publicKey.x963Representation)
        preparedHost = Host(activity: activity, file: file, key: key, state: state)
        switch await activity.prepareForActivation() {
        case .activationPreferred:
            do {
                if try await activity.activate() { return }
            } catch {
                preparedHost = nil
                throw error
            }
            preparedHost = nil
        case .activationDisabled:
            guard let presenter = NSApp.keyWindow?.contentViewController ?? NSApp.mainWindow?.contentViewController else {
                preparedHost = nil
                throw DirectMovieError.unavailable
            }
            do { try presenter.presentAsSheet(GroupActivitySharingController(activity)) }
            catch { preparedHost = nil; throw error }
        case .cancelled:
            preparedHost = nil
        @unknown default:
            preparedHost = nil
        }
    }

    func stop() {
        reset(endHostSession: true)
        preparedHost = nil
    }

    func guestPlaybackClosed() {
        guard session != nil, !isLocalHost, guestOpened else { return }
        guestOpened = false
        reset(endHostSession: false)
    }

    private func reset(endHostSession: Bool) {
        incoming?.cancel()
        transfer?.cancel()
        deadline?.cancel()
        incoming = nil
        transfer = nil
        deadline = nil
        lifetime.removeAll()
        let activeSession = session
        session = nil
        if isLocalHost && endHostSession { activeSession?.end() }
        else { activeSession?.leave() }
        messenger = nil
        hosting = false
        isLocalHost = false
        hostPeers.values.forEach { $0.stop() }
        hostPeers.removeAll()
        connectedPeers.removeAll()
        guest?.stop()
        guest = nil
        guestToken = nil
        guestPort = nil
        guestOffer = nil
        guestConnected = false
        haveAnswer = false
        lastState = nil
        if guestOpened {
            guestOpened = false
            onGuestEnd?()
        }
    }

    private func configure(_ newSession: GroupSession<DirectMovieActivity>) {
        guard session?.id != newSession.id else { return }
        reset(endHostSession: true)
        session = newSession
        let newMessenger = GroupSessionMessenger(session: newSession, deliveryMode: .reliable)
        messenger = newMessenger
        isLocalHost = preparedHost?.activity.shareID == newSession.activity.shareID
        hosting = isLocalHost
        if !isLocalHost { preparedHost = nil }

        incoming = Task { [weak self] in
            for await (description, context) in newMessenger.messages(of: DirectMovieDescription.self) {
                guard let self, self.session?.id == newSession.id else { return }
                self.receive(description, from: context.source)
            }
        }
        newSession.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                guard let self, self.session?.id == newSession.id else { return }
                switch state {
                case .joined:
                    if self.isLocalHost {
                        self.onStatus?("Original movie ready to share")
                        self.publishHostState()
                    } else if self.guest == nil {
                        self.startGuest()
                    }
                case .invalidated:
                    self.reset(endHostSession: false)
                    self.preparedHost = nil
                    self.onStatus?("Original Movie SharePlay ended")
                default: break
                }
            }.store(in: &lifetime)

        newSession.$activeParticipants
            .receive(on: RunLoop.main)
            .sink { [weak self] participants in
                guard let self, self.session?.id == newSession.id else { return }
                if self.isLocalHost {
                    for participant in self.hostPeers.keys.filter({ !participants.contains($0) }) {
                        self.connectedPeers.remove(participant)
                        self.hostPeers.removeValue(forKey: participant)?.stop()
                    }
                } else if !self.haveAnswer, let offer = self.guestOffer {
                    self.send(offer)
                }
            }.store(in: &lifetime)
        newSession.join()
    }

    private func send(_ desc: DirectMovieDescription, to participant: Participant? = nil) {
        guard let messenger else { return }
        Task {
            if let participant { try? await messenger.send(desc, to: .only([participant])) }
            else { try? await messenger.send(desc) }
        }
    }

    private func receive(_ desc: DirectMovieDescription, from participant: Participant) {
        guard let session, session.activity.shareID == desc.shareID,
              participant != session.localParticipant, session.activeParticipants.contains(participant),
              !desc.sdp.isEmpty, desc.sdp.utf8.count <= 96 * 1024, !desc.sdp.contains(" typ relay") else { return }
        if isLocalHost {
            guard desc.type == "offer", hostPeers.count < 4, hostPeers[participant] == nil,
                  let host = preparedHost, let state = host.state() else { return }
            do {
                let peer = try DirectMoviePeer(start: .init(kind: "start", role: "host", path: host.file.path, state: state)) {
                    [weak self] event in self?.handleHost(event, participant: participant, activity: host.activity)
                }
                hostPeers[participant] = peer
                peer.send(.init(kind: "description", type: "offer", sdp: desc.sdp))
            } catch { onStatus?("Couldn’t start the original movie stream") }
        } else {
            guard desc.type == "answer", !haveAnswer, let guest, let signature = desc.signature,
                  let publicKey = try? P256.Signing.PublicKey(x963Representation: session.activity.hostKey),
                  let parsed = try? P256.Signing.ECDSASignature(derRepresentation: signature),
                  publicKey.isValidSignature(parsed, for: desc.signedBytes(recipient: session.localParticipant.id)) else { return }
            haveAnswer = true
            guest.send(.init(kind: "description", type: "answer", sdp: desc.sdp))
        }
    }

    private func handleHost(_ event: DirectMovieSignal, participant: Participant, activity: DirectMovieActivity) {
        guard session?.activity.shareID == activity.shareID, let host = preparedHost else { return }
        switch event.kind {
        case "description":
            guard event.type == "answer", let sdp = event.sdp else { return }
            var desc = DirectMovieDescription(shareID: activity.shareID, type: "answer", sdp: sdp)
            desc.signature = try? host.key.signature(for: desc.signedBytes(recipient: participant.id)).derRepresentation
            guard desc.signature != nil else { return }
            send(desc, to: participant)
        case "connected":
            connectedPeers.insert(participant)
            if let state = host.state() { hostPeers[participant]?.send(.init(kind: "state", state: state)) }
            onStatus?("Guest connected directly")
        case "failed":
            connectedPeers.remove(participant)
            hostPeers.removeValue(forKey: participant)?.stop()
            onStatus?("Couldn’t connect directly to a guest")
        default: break
        }
    }

    private func startGuest() {
        guard let session, MovieStreamInvite.formats.contains(session.activity.format),
              session.activity.hostKey.count == 65, onPlay != nil else { guestFailed(); return }
        let activity = session.activity
        do {
            let token = try DirectMoviePeer.playerToken()
            guestToken = token
            guest = try DirectMoviePeer(start: .init(kind: "start", role: "guest", key: token, format: activity.format)) {
                [weak self] event in self?.handleGuest(event, activity: activity)
            }
        } catch { guestFailed(); return }
        deadline = Task { [weak self] in
            try? await Task.sleep(for: .seconds(32))
            guard !Task.isCancelled, let self, !self.guestOpened else { return }
            self.guestFailed()
        }
    }

    private func handleGuest(_ event: DirectMovieSignal, activity: DirectMovieActivity) {
        guard session?.activity.shareID == activity.shareID else { return }
        switch event.kind {
        case "listener":
            guestPort = event.port
        case "description":
            guard event.type == "offer", let sdp = event.sdp else { return }
            let offer = DirectMovieDescription(shareID: activity.shareID, type: "offer", sdp: sdp)
            guestOffer = offer
            send(offer)
        case "connected":
            guestConnected = true
        case "failed":
            guestFailed()
            return
        default: break
        }
        guard !guestOpened, guestConnected, haveAnswer, let port = guestPort, let key = guestToken,
              let invite = MovieStreamInvite.directPlayer(port: port, token: key, format: activity.format) else { return }
        guestOpened = true
        deadline?.cancel()
        transfer = Task { [weak self] in
            do { try await self?.onPlay?(invite) }
            catch {
                guard let self, self.session?.activity.shareID == activity.shareID else { return }
                self.guestFailed(error: error)
            }
        }
    }

    private func guestFailed(error: Error = DirectMovieError.noDirectPath) {
        reset(endHostSession: false)
        NSApp.presentError(error)
    }

    private func publishHostState() {
        guard transfer == nil else { return }
        transfer = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, let state = self.preparedHost?.state() else { self?.stop(); return }
                if self.lastState != state {
                    for participant in self.connectedPeers {
                        self.hostPeers[participant]?.send(.init(kind: "state", state: state))
                    }
                    self.lastState = state
                }
                try? await Task.sleep(for: .milliseconds(180))
            }
        }
    }
}
