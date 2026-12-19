import SwiftUI
import UniformTypeIdentifiers

struct PlaybackQueueView: View {
    @ObservedObject var library: Library
    @Environment(\.dismiss) private var dismiss
    @State private var playlistName = ""
    @State private var renaming: SavedPlaybackPlaylist?
    @State private var editingName = false
    @State private var pendingDelete: SavedPlaybackPlaylist?
    @State private var notice: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Playback Queue").font(.title2.bold())
                Spacer()
                Menu {
                    Button("Import Playlist…") { importPlaylist() }
                    Button("Export Queue as M3U…") { exportQueue() }.disabled(library.upNextQueue.isEmpty)
                    Button("Save Queue as Playlist…") { openNameEditor() }.disabled(library.upNextQueue.isEmpty)
                } label: {
                    Label("Playlist Actions", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }
                .menuIndicator(.hidden)
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            List {
                Section("Up Next") {
                    if library.upNextQueue.isEmpty {
                        Text("The queue is empty.").foregroundStyle(.secondary)
                    }
                    ForEach(Array(library.upNextQueue.enumerated()), id: \.element.id) { index, film in
                        queueRow(film, index: index)
                    }
                }
                if !library.savedPlaylists.items.isEmpty {
                    Section("Saved Playlists") {
                        ForEach(library.savedPlaylists.items) { playlist in
                            playlistRow(playlist)
                        }
                    }
                }
            }
            .listStyle(.inset)
            HStack {
                Button("Play Queue", systemImage: "play.fill") {
                    dismiss()
                    library.playQueue()
                }
                .disabled(library.upNextQueue.isEmpty || library.playing)
                Button("Shuffle", systemImage: "shuffle", action: library.shuffleQueue)
                    .disabled(library.upNextQueue.count < 2)
                Picker("Repeat", selection: $library.queueRepeat) {
                    ForEach(QueueRepeat.allCases) { mode in Text(mode.title).tag(mode) }
                }
                .labelsHidden()
                .fixedSize()
                Spacer()
                Button("Clear", action: library.clearQueue).disabled(library.upNextQueue.isEmpty)
            }
            if let notice { Text(notice).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(20)
        .frame(width: 560, height: 430)
        .onChange(of: library.activeProfileID) { _, _ in dismiss() }
        .alert(renaming == nil ? "Save Playlist" : "Rename Playlist", isPresented: $editingName) {
            TextField("Name", text: $playlistName)
            Button("Save", action: saveName)
            Button("Cancel", role: .cancel) {}
        }
        .confirmationDialog("Delete this playlist?", isPresented: Binding(
            get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }
        ), presenting: pendingDelete) { playlist in
            Button("Delete Playlist", role: .destructive) { library.removePlaylist(playlist.id) }
        }
    }

    private func queueRow(_ film: Film, index: Int) -> some View {
        let title = library.info[film.id]?.title ?? film.title
        return HStack {
            Button {
                dismiss()
                library.playQueue(film)
            } label: {
                Label(title, systemImage: "play")
                    .lineLimit(1)
            }
            .buttonStyle(.plain)
            .disabled(library.playing)
            Spacer()
            Button { library.moveInQueue(film, by: -1) } label: {
                Image(systemName: "chevron.up")
            }
            .accessibilityLabel("Move \(title) up")
            .disabled(index == 0)
            Button { library.moveInQueue(film, by: 1) } label: {
                Image(systemName: "chevron.down")
            }
            .accessibilityLabel("Move \(title) down")
            .disabled(index == library.upNextQueue.count - 1)
            Button { library.removeFromQueue(film) } label: { Image(systemName: "xmark") }
                .accessibilityLabel("Remove \(title) from queue")
        }
        .buttonStyle(.borderless)
    }

    private func playlistRow(_ playlist: SavedPlaybackPlaylist) -> some View {
        HStack {
            Label(playlist.name, systemImage: "list.bullet")
            Spacer()
            Menu {
                Button("Add to Queue") { library.enqueuePlaylist(playlist, shuffle: false) }
                Button("Shuffle into Queue") { library.enqueuePlaylist(playlist, shuffle: true) }
                Button("Rename…") { openNameEditor(playlist) }
                Button("Delete Playlist…", role: .destructive) { pendingDelete = playlist }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuIndicator(.hidden)
                .accessibilityLabel("Options for \(playlist.name)")
        }
    }

    private func openNameEditor(_ playlist: SavedPlaybackPlaylist? = nil) {
        renaming = playlist
        playlistName = playlist?.name ?? ""
        editingName = true
    }

    private func saveName() {
        do {
            if let renaming { try library.renamePlaylist(renaming.id, name: playlistName) }
            else {
                let count = try library.saveQueue(named: playlistName)
                if count < library.upNextQueue.count {
                    notice = "Saved \(count) library titles. Private titles and session links were skipped."
                    return
                }
            }
            notice = nil
        } catch { notice = error.localizedDescription }
    }

    private func importPlaylist() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = PlaylistFile.extensions.compactMap { UTType(filenameExtension: $0) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try library.importPlaylist(url); notice = nil }
        catch { notice = error.localizedDescription }
    }

    private func exportQueue() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "m3u8") ?? .plainText]
        panel.nameFieldStringValue = "Mavlo Queue.m3u8"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try library.exportQueue(to: url); notice = nil }
        catch { notice = error.localizedDescription }
    }
}
