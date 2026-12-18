import SwiftUI

struct SmartFilterEditor: View {
    @ObservedObject var library: Library
    let snapshot: LibraryFilterSnapshot
    let apply: (SmartLibraryFilter) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var editing: UUID?
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Smart Filters").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Text("Save your current library filters and sort order. Results update with the library.")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                TextField("Filter name", text: $name).textFieldStyle(.roundedBorder).onSubmit(save)
                Button(editing == nil ? "Save Current Filters" : "Rename", action: save)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if editing != nil {
                    Button("Cancel") { name = ""; editing = nil; issue = nil }
                }
            }
            if let issue { Text(issue).font(.caption).foregroundStyle(.secondary) }
            if library.smartFilters.items.isEmpty {
                ContentUnavailableView("No Saved Filters", systemImage: "line.3.horizontal.decrease.circle")
            } else {
                List(library.smartFilters.items) { filter in
                    HStack {
                        Button {
                            dismiss()
                            apply(filter)
                        } label: {
                            Label(filter.name, systemImage: "line.3.horizontal.decrease.circle")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        Menu {
                            Button("Rename") { editing = filter.id; name = filter.name; issue = nil }
                            Button("Replace with Current Filters") {
                                library.editSmartFilters { $0.update(filter.id, using: snapshot) }
                            }
                            Button("Delete Saved Filter", role: .destructive) {
                                library.editSmartFilters { $0.remove(filter.id) }
                                if editing == filter.id { name = ""; editing = nil; issue = nil }
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .accessibilityLabel("Options for \(filter.name)")
                    }
                }
                .listStyle(.plain)
            }
        }
        .padding(20)
        .frame(width: 490, height: 380)
        .onChange(of: library.activeProfileID) { _, _ in dismiss() }
    }

    private func save() {
        do {
            try library.editSmartFilters { filters in
                if let editing { try filters.rename(editing, to: name) }
                else { try filters.create(name: name, filters: snapshot) }
            }
            name = ""
            editing = nil
            issue = nil
        } catch {
            issue = error.localizedDescription
        }
    }
}
