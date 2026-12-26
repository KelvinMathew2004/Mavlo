import SwiftUI

enum PlaybackHUDMode: String, CaseIterable {
    static let storageKey = "playbackHUDMode"

    case compact
    case native

    var label: String {
        switch self {
        case .compact: return "Compact"
        case .native: return "Native"
        }
    }
}

extension EnvironmentValues {
    @Entry var nativePlaybackHUD = false
}

struct PlaybackHUDSettings: View {
    @AppStorage(PlaybackHUDLayout.storageKey) private var stored = Data()
    @Environment(\.dismiss) private var dismiss
    @State private var notice: String?
    @State private var dropTarget: PlaybackHUDItem?

    private let tileWidth: CGFloat = 28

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
                remove(item)
                return true
            }
            HStack {
                Button("Restore Defaults") { stored = Data(); notice = nil }
                Spacer()
                Text(notice ?? "Drag to reorder. Drop controls in Available Controls to remove them.")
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
        let rightAligned = zone != .leading
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(zone.title).font(.caption.weight(.semibold))
                Spacer()
                Text("\(items.count)/\(zone.limit)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                if rightAligned { dropSpace(in: zone, before: items.first, isEmpty: items.isEmpty) }
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    Image(systemName: item.symbol)
                        .frame(width: tileWidth, height: 30)
                        .background(dropTarget == item ? Color.accentColor.opacity(0.22) : .clear,
                                    in: RoundedRectangle(cornerRadius: 6))
                        .contentShape(Rectangle())
                        .draggable(item.rawValue)
                        .dropDestination(for: String.self) { (incoming: [String], location: CGPoint) -> Bool in
                            let anchor = location.x < tileWidth / 2 ? item : items.dropFirst(index + 1).first
                            return drop(incoming, in: zone, before: anchor)
                        } isTargeted: { targeted in
                            if targeted { dropTarget = item }
                            else if dropTarget == item { dropTarget = nil }
                        }
                        .contextMenu {
                            Button("Remove") { remove(item) }
                        }
                        .accessibilityLabel(item.label)
                        .accessibilityActions {
                            if index > 0 { Button("Move Earlier") { move(item, in: zone, by: -1) } }
                            if index < items.count - 1 { Button("Move Later") { move(item, in: zone, by: 1) } }
                            Button("Remove") { remove(item) }
                        }
                        .help(item.label)
                }
                if !rightAligned { dropSpace(in: zone, before: nil, isEmpty: items.isEmpty) }
            }
            .padding(6)
            .background(.quaternary.opacity(0.44), in: RoundedRectangle(cornerRadius: 9))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func dropSpace(in zone: PlaybackHUDZone, before anchor: PlaybackHUDItem?, isEmpty: Bool) -> some View {
        Rectangle()
            .fill(.clear)
            .frame(minWidth: 22, maxWidth: .infinity, minHeight: 30)
            .overlay {
                if isEmpty { Text("Drop controls here").font(.caption).foregroundStyle(.secondary) }
            }
            .contentShape(Rectangle())
            .dropDestination(for: String.self) { (incoming: [String], _: CGPoint) -> Bool in
                drop(incoming, in: zone, before: anchor)
            }
    }

    private func place(_ item: PlaybackHUDItem, in zone: PlaybackHUDZone, before anchor: PlaybackHUDItem?) -> Bool {
        var updated = layout
        guard updated.place(item, in: zone, before: anchor) else {
            notice = item.zones.contains(zone) ? "This row has room for \(zone.limit) controls." : "\(item.label) belongs in \(item.zones[0].title)."
            return false
        }
        if updated != layout { save(updated) }
        else { notice = nil }
        return true
    }

    private func drop(_ incoming: [String], in zone: PlaybackHUDZone, before anchor: PlaybackHUDItem?) -> Bool {
        guard let raw = incoming.first, let item = PlaybackHUDItem(rawValue: raw) else { return false }
        return place(item, in: zone, before: anchor)
    }

    private func remove(_ item: PlaybackHUDItem) {
        var updated = layout
        updated.remove(item)
        save(updated)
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
