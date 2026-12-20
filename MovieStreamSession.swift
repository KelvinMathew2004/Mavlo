import AppKit
import Foundation
import SwiftUI

@MainActor
final class MovieStreamHost: ObservableObject {
    @Published private(set) var invite: MovieStreamInvite?
    @Published private(set) var starting = false
    @Published private(set) var error: String?
    private var server: MovieStreamServer?

    func start(file: URL, address: String, state: MovieStreamState) async {
        guard server == nil, !starting else { return }
        error = nil
        starting = true
        do {
            let candidate = try MovieStreamServer(file: file, address: address, initialState: state)
            server = candidate
            do {
                let invitation = try await candidate.start()
                guard server === candidate else { return }
                invite = invitation
                starting = false
            } catch {
                guard server === candidate else { return }
                server = nil
                starting = false
                self.error = error.localizedDescription
            }
        } catch {
            starting = false
            self.error = error.localizedDescription
        }
    }

    func publish(_ state: @autoclosure () -> MovieStreamState) {
        server?.publish(state())
    }

    func stop() {
        server?.stop()
        server = nil
        invite = nil
        starting = false
        error = nil
    }
}

private final class MovieStreamRedirectPolicy: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct MovieStreamGuest: Sendable {
    enum ConnectionError: LocalizedError {
        case unavailable
        var errorDescription: String? { "Could not reach the movie. Check that the host is still sharing and that both Macs can reach each other." }
    }

    let invite: MovieStreamInvite

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 6
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config, delegate: MovieStreamRedirectPolicy(), delegateQueue: nil)
    }()

    func connect() async throws -> (state: MovieStreamState, latency: TimeInterval) {
        let sent = ProcessInfo.processInfo.systemUptime
        let (bytes, response) = try await Self.session.bytes(from: invite.stateURL)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              http.url == invite.stateURL, (1...4096).contains(http.expectedContentLength) else {
            throw ConnectionError.unavailable
        }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 4096 else { throw ConnectionError.unavailable }
            data.append(byte)
        }
        let state = try JSONDecoder().decode(MovieStreamState.self, from: data)
        guard state.isValid else { throw ConnectionError.unavailable }
        return (state, (ProcessInfo.processInfo.systemUptime - sent) / 2)
    }
}

struct MovieStreamHostView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var host: MovieStreamHost
    let start: (String) async -> Void
    @State private var addresses = MovieStreamServer.addresses
    @State private var selectedAddress = ""
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Share Movie", systemImage: "play.rectangle.on.rectangle")
                    .font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let invite = host.invite {
                Text("Anyone with this invite on the selected network can stream the original file until you stop sharing or close playback.")
                    .foregroundStyle(.secondary)
                HStack {
                    Button(copied ? "Copied" : "Copy Invite") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(invite.link, forType: .string)
                        copied = true
                    }
                    .buttonStyle(.borderedProminent)
                    Button("Stop Sharing", role: .destructive) {
                        if NSPasteboard.general.string(forType: .string) == invite.link { NSPasteboard.general.clearContents() }
                        host.stop()
                        copied = false
                    }
                }
            } else if addresses.isEmpty {
                ContentUnavailableView("No Private Network", systemImage: "network.slash",
                                       description: Text("Connect to Wi-Fi, Ethernet, or a private VPN."))
                Button("Refresh") { refreshAddresses() }
            } else {
                Picker("Network", selection: $selectedAddress) {
                    ForEach(addresses) { address in Text(address.label).tag(address.id) }
                }
                Text(MovieStreamInvite.isOverlay(selectedAddress)
                     ? "Your guest needs access to this Mac over the same private VPN."
                     : "Use a trusted local network. For guests outside your home, select a private VPN.")
                    .foregroundStyle(.secondary)
                Button(host.starting ? "Starting…" : "Start Sharing") {
                    Task { await start(selectedAddress) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(host.starting || selectedAddress.isEmpty)
            }
            if let error = host.error { Text(error).foregroundStyle(.red) }
        }
        .padding(24)
        .frame(width: 460)
        .onAppear { refreshAddresses() }
    }

    private func refreshAddresses() {
        addresses = MovieStreamServer.addresses
        if !addresses.contains(where: { $0.id == selectedAddress }) { selectedAddress = addresses.first?.id ?? "" }
    }
}
