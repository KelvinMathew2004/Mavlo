import SwiftUI

struct PlaybackHUDSettings: View {
    @AppStorage(PlaybackHUDLayout.storageKey) private var stored = Data()
    @Environment(\.dismiss) private var dismiss
    @State private var notice: String?

    private var layout: PlaybackHUDLayout { PlaybackHUDLayout(data: stored) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Customize Playback Controls").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            shelf(.tools)
            HStack(alignment: .top, spacing: 12) {
                shelf(.leading)
                VStack(spacing: 6) {
                    Text("Fixed").font(.caption).foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        Image(systemName: "gobackward.10")
                        Image(systemName: "playpause.fill")
                        Image(systemName: "goforward.10")
                    }
                    .font(.title3)
                    Text("Playback").font(.caption)
                }
                .frame(minWidth: 88)
                shelf(.trailing)
            }
            Divider()
            Text("Available Controls").font(.headline)
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 126), spacing: 8)], spacing: 8) {
                    ForEach(layout.hidden) { item in
                        Menu {
                            ForEach(item.zones) { zone in
                                Button("Add to \(zone.title)") { _ = place(item, in: zone, before: nil) }
                                    .disabled(layout[zone].count >= zone.limit)
                            }
                        } label: {
                            Label(item.label, systemImage: item.symbol).font(.caption)
                        }
                        .draggable(item.rawValue)
                        .help("Drag to a row or use the menu to add \(item.label)")
                    }
                }
                .padding(6)
            }
            .dropDestination(for: String.self) { (items: [String], _: CGPoint) -> Bool in
                guard let raw = items.first, let item = PlaybackHUDItem(rawValue: raw), !layout.hidden.contains(item) else { return false }
                var updated = layout
                updated.remove(item)
                save(updated)
                return true
            }
            HStack {
                Button("Restore Defaults") { stored = Data(); notice = nil }
                Spacer()
                Text(notice ?? "Drag controls into a row, drag to reorder, or drag them back here to remove.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.trailing)
            }
        }
        .padding(20)
        .frame(width: 640, height: 430)
    }

    private func shelf(_ zone: PlaybackHUDZone) -> some View {
        let items = layout[zone]
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(zone.title).font(.caption.weight(.semibold))
                Spacer()
                Text("\(items.count)/\(zone.limit)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    Menu {
                        Button("Move Earlier") { move(item, in: zone, by: -1) }.disabled(index == 0)
                        Button("Move Later") { move(item, in: zone, by: 1) }.disabled(index == items.count - 1)
                        Divider()
                        Button("Remove") {
                            var updated = layout
                            updated.remove(item)
                            save(updated)
                        }
                    } label: {
                        Image(systemName: item.symbol)
                            .frame(width: 22, height: 22)
                    }
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel(item.label)
                    .help(item.label)
                    .draggable(item.rawValue)
                    .dropDestination(for: String.self) { (incoming: [String], _: CGPoint) -> Bool in
                        drop(incoming, in: zone, before: item)
                    }
                }
                Rectangle()
                    .fill(.clear)
                    .frame(minWidth: 22, minHeight: 30)
                    .overlay {
                        if items.isEmpty { Text("Drop controls here").font(.caption).foregroundStyle(.secondary) }
                    }
                    .contentShape(Rectangle())
                    .dropDestination(for: String.self) { (incoming: [String], _: CGPoint) -> Bool in
                        drop(incoming, in: zone, before: nil)
                    }
            }
            .padding(6)
            .background(.quaternary.opacity(0.44), in: RoundedRectangle(cornerRadius: 9))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func place(_ item: PlaybackHUDItem, in zone: PlaybackHUDZone, before anchor: PlaybackHUDItem?) -> Bool {
        var updated = layout
        guard updated.place(item, in: zone, before: anchor) else {
            notice = item.zones.contains(zone) ? "This row has room for \(zone.limit) controls." : "\(item.label) belongs in \(item.zones[0].title)."
            return false
        }
        save(updated)
        return true
    }

    private func drop(_ incoming: [String], in zone: PlaybackHUDZone, before anchor: PlaybackHUDItem?) -> Bool {
        guard let raw = incoming.first, let item = PlaybackHUDItem(rawValue: raw) else { return false }
        return place(item, in: zone, before: anchor)
    }

    private func move(_ item: PlaybackHUDItem, in zone: PlaybackHUDZone, by amount: Int) {
        var updated = layout
        updated.move(item, in: zone, by: amount)
        save(updated)
    }

    private func save(_ layout: PlaybackHUDLayout) {
        stored = layout.data
        notice = nil
    }
}
