import SwiftUI

struct HomeLayoutSettings: View {
    @ObservedObject var library: Library

    var body: some View {
        let layout = library.homeLayout
        Section {
            Toggle("Customize Home Sections", isOn: Binding(
                get: { library.homeLayout.usesCustomSections },
                set: { enabled in library.editHomeLayout { $0.usesCustomSections = enabled } }
            ))
            if layout.usesCustomSections {
                Toggle("Show Featured Title", isOn: Binding(
                    get: { library.homeLayout.showsFeaturedTitle },
                    set: { enabled in library.editHomeLayout { $0.showsFeaturedTitle = enabled } }
                ))
                ForEach(layout.order) { section in
                    HomeSectionSettingRow(
                        section: section,
                        visible: Binding(
                            get: { library.homeLayout.sections.contains(section) },
                            set: { visible in library.editHomeLayout { $0.setVisible(section, visible) } }
                        ),
                        canMoveUp: layout.order.first != section,
                        canMoveDown: layout.order.last != section,
                        move: { offset in library.editHomeLayout { $0.move(section, by: offset) } }
                    )
                }
            }
            if layout != HomeLayout() {
                Button("Restore Default Home") { library.editHomeLayout { $0 = HomeLayout() } }
            }
        } header: {
            Text("Home Layout")
        } footer: {
            Text("The default Home uses the featured title and one continuous poster strip. Custom Home uses separate shelves and hides shelves with no titles.")
        }
    }
}

private struct HomeSectionSettingRow: View {
    let section: HomeSection
    @Binding var visible: Bool
    let canMoveUp: Bool
    let canMoveDown: Bool
    let move: (Int) -> Void

    var body: some View {
        HStack {
            Toggle(section.label, isOn: $visible)
            Spacer()
            Button { move(-1) } label: { Image(systemName: "arrow.up") }
                .buttonStyle(.borderless)
                .disabled(!canMoveUp)
                .accessibilityLabel("Move \(section.label) up")
            Button { move(1) } label: { Image(systemName: "arrow.down") }
                .buttonStyle(.borderless)
                .disabled(!canMoveDown)
                .accessibilityLabel("Move \(section.label) down")
        }
    }
}
