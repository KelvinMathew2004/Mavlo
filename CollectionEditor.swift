import SwiftUI

struct CollectionEditor: View {
    @ObservedObject var library: Library
    let memberKeys: Set<String>?
    let onOpen: (UUID) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var editing: UUID?
    @State private var pendingDelete: CustomCollection?
    @State private var issue: String?
    @FocusState private var nameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(memberKeys == nil ? "Collections" : "Add to Collections").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            HStack {
                TextField(editing == nil ? "New collection name" : "Collection name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .focused($nameFocused)
                    .onSubmit(saveName)
                Button(editing == nil ? "Create" : "Rename", action: saveName)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if editing != nil {
                    Button("Cancel", action: resetName)
                }
            }
            if let issue {
                Text(issue).font(.caption).foregroundStyle(.secondary)
            }
            if library.collections.items.isEmpty {
                ContentUnavailableView("No Collections", systemImage: "square.stack",
                                       description: Text("Create a collection to organize titles in your library."))
            } else {
                List(library.collections.items) { collection in
                    if let memberKeys {
                        Toggle(collection.name, isOn: Binding(
                            get: { memberKeys.isSubset(of: collection.members) },
                            set: { included in
                                library.editCollections { $0.setMembership(memberKeys, included: included, in: collection.id) }
                            }
                        ))
                    } else {
                        CollectionEditorRow(collection: collection, open: {
                            dismiss()
                            onOpen(collection.id)
                        }, rename: {
                            editing = collection.id
                            name = collection.name
                            issue = nil
                            nameFocused = true
                        }, remove: {
                            pendingDelete = collection
                        })
                    }
                }
                .listStyle(.plain)
            }
        }
        .padding(20)
        .frame(width: 470, height: 380)
        .onChange(of: library.activeProfileID) { _, _ in dismiss() }
        .confirmationDialog("Delete collection?", isPresented: Binding(
            get: { pendingDelete != nil },
            set: { if !$0 { pendingDelete = nil } }
        ), presenting: pendingDelete) { collection in
            Button("Delete Collection", role: .destructive) {
                library.editCollections { $0.remove(collection.id) }
                if editing == collection.id { resetName() }
            }
        } message: { collection in
            Text("“\(collection.name)” will be removed. Your media files will stay in the library.")
        }
    }

    private func saveName() {
        do {
            try library.editCollections { collections in
                if let editing {
                    try collections.rename(editing, to: name)
                } else {
                    try collections.create(name: name, members: memberKeys ?? [])
                }
            }
            resetName()
        } catch {
            issue = error.localizedDescription
        }
    }

    private func resetName() {
        name = ""
        editing = nil
        issue = nil
    }
}

private struct CollectionEditorRow: View {
    let collection: CustomCollection
    let open: () -> Void
    let rename: () -> Void
    let remove: () -> Void

    var body: some View {
        HStack {
            Button(action: open) {
                Label(collection.name, systemImage: "square.stack")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            Menu {
                Button("Rename", action: rename)
                Button("Delete Collection", role: .destructive, action: remove)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuIndicator(.hidden)
            .menuStyle(.borderlessButton)
            .accessibilityLabel("Options for \(collection.name)")
        }
    }
}
