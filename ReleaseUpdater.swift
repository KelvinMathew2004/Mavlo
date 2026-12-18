import AppKit
import SwiftUI

@MainActor
final class ReleaseUpdater: ObservableObject {
    static let automaticKey = "automaticallyCheckForUpdates"
    private let lastCheckedKey = "lastGitHubUpdateCheck"
    private let lastOfferedKey = "lastGitHubUpdateOffered"

    @Published private(set) var status = ""
    @Published private(set) var available: SignedRelease?
    @Published private(set) var checking = false
    @Published private(set) var downloading = false
    @Published private(set) var automaticOffer: String?
    private var downloadTask: Task<Void, Never>?

    var installedVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
    }

    func checkIfDue() async {
        guard UserDefaults.standard.bool(forKey: Self.automaticKey) else { return }
        let elapsed = Date().timeIntervalSince1970 - UserDefaults.standard.double(forKey: lastCheckedKey)
        guard elapsed >= 24 * 3600 || elapsed < 0 else { return }
        await check(automatic: true)
    }

    func acknowledgeOffer() {
        if let automaticOffer { UserDefaults.standard.set(automaticOffer, forKey: lastOfferedKey) }
        automaticOffer = nil
    }

    func check(automatic: Bool = false) async {
        guard !checking, !downloading else { return }
        checking = true
        status = "Checking GitHub…"
        defer { checking = false }

        // Record the attempt to avoid repeated requests on every window activation.
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastCheckedKey)
        do {
            var request = URLRequest(url: SignedRelease.latestURL, timeoutInterval: 20)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("Mavlo/\(installedVersion)", forHTTPHeaderField: "User-Agent")
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  http.url?.scheme == "https", http.url?.host == "api.github.com", data.count < 4 * 1024 * 1024 else {
                throw URLError(.badServerResponse)
            }
            let update = try SignedRelease.latest(from: data, installedVersion: installedVersion)
            available = update
            status = update.map { "Mavlo \($0.version) is available." } ?? "You’re on the latest stable release."
            if automatic, UserDefaults.standard.bool(forKey: Self.automaticKey),
               let update, UserDefaults.standard.string(forKey: lastOfferedKey) != update.version {
                automaticOffer = update.version
            }
        } catch {
            status = (error as? SignedRelease.ManifestError)?.errorDescription ?? "Couldn’t check GitHub for updates. Try again later."
        }
    }

    func downloadAndOpen() {
        guard !checking, !downloading, let release = available else { return }
        downloading = true
        status = "Downloading Mavlo \(release.version)…"
        downloadTask = Task { [weak self] in
            guard let self else { return }
            defer { self.downloading = false; self.downloadTask = nil }
            var downloadedFile: URL?
            var verified = false
            defer { if !verified, let downloadedFile { try? FileManager.default.removeItem(at: downloadedFile) } }
            do {
                let file = try await Self.download(release)
                downloadedFile = file
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: file)
                    return
                }
                status = "Verifying Developer ID and release integrity…"
                try await Task.detached(priority: .utility) {
                    try SignedReleaseVerifier.verify(file, release: release)
                }.value
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: file)
                    return
                }
                verified = true
                status = "Verified Mavlo \(release.version). Drag Mavlo into Applications and replace the older copy after quitting."
                if !NSWorkspace.shared.open(file) {
                    NSWorkspace.shared.activateFileViewerSelecting([file])
                }
            } catch {
                status = Task.isCancelled ? "Update download cancelled." :
                    ((error as? SignedReleaseVerifier.Failure)?.errorDescription ?? "Couldn’t download or verify the update.")
            }
        }
    }

    func cancelDownload() { downloadTask?.cancel() }

    private static func download(_ release: SignedRelease) async throws -> URL {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 1800
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let (temporary, response) = try await session.download(from: release.url)
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              SignedRelease.validDownloadResponse(http.url),
              !Task.isCancelled else { throw URLError(.badServerResponse) }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let directory = support.appendingPathComponent("Mavlo/Updates/" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent(release.filename)
        do {
            try FileManager.default.moveItem(at: temporary, to: file)
            return file
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }
}

struct ReleaseUpdateView: View {
    @ObservedObject var updater: ReleaseUpdater
    @Environment(\.dismiss) private var dismiss
    @AppStorage(ReleaseUpdater.automaticKey) private var automaticallyCheck = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Software Updates").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Form {
                Section {
                    LabeledContent("Installed Version", value: updater.installedVersion)
                    Toggle("Automatically Check for Updates", isOn: $automaticallyCheck)
                    Text("Checks GitHub about once a day when Mavlo is open. Installation requires your approval.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section {
                    if !updater.status.isEmpty {
                        Text(updater.status).font(.callout)
                    }
                    if updater.checking || updater.downloading {
                        ProgressView().controlSize(.small)
                    }
                    if let release = updater.available {
                        Button("Download and Open Update…", systemImage: "arrow.down.circle") {
                            updater.downloadAndOpen()
                        }
                        .disabled(updater.checking || updater.downloading)
                        Text(ByteCountFormatter.string(fromByteCount: release.size, countStyle: .file))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if updater.downloading {
                        Button("Cancel Download", role: .cancel) { updater.cancelDownload() }
                    }
                    Button("Check Now") { Task { await updater.check() } }
                        .disabled(updater.checking || updater.downloading)
                    Link("View GitHub Releases", destination: SignedRelease.releasesURL)
                }
            }
            .formStyle(.grouped)
        }
        .padding(20)
        .frame(width: 490, height: 370)
        .onChange(of: automaticallyCheck) { _, enabled in
            if enabled { Task { await updater.checkIfDue() } }
            else { updater.acknowledgeOffer() }
        }
    }
}
