import SwiftUI

struct BrowseHeaderMenu: Identifiable {
    enum ID: Hashable {
        case sort
        case filters
        case folderOrder
    }

    let id: ID
    let title: LocalizedStringResource
    let symbol: String
    let entries: [BrowseHeaderMenuEntry]
}

enum BrowseHeaderMenuEntry {
    case command(Text, enabled: Bool = true, action: () -> Void)
    case toggle(Text, Binding<Bool>)
    case selection(submenu: LocalizedStringResource?, options: [Text], selectedIndex: Binding<Int?>)
    case separator

    static func choices<Value: Equatable & Sendable>(
        _ values: [Value], selection: Binding<Value>, submenu: LocalizedStringResource? = nil, title: (Value) -> Text
    ) -> Self {
        let selectedIndex = Binding<Int?> {
            values.firstIndex(of: selection.wrappedValue)
        } set: { index in
            if let index, values.indices.contains(index) {
                selection.wrappedValue = values[index]
            }
        }
        return .selection(submenu: submenu, options: values.map(title), selectedIndex: selectedIndex)
    }
}

struct BrowseHeaderMenus: View {
    let menus: [BrowseHeaderMenu]

    var body: some View {
        HStack(spacing: BrowseLayout.headerActionSpacing) {
            ForEach(menus) { menu in
                Menu {
                    ForEach(menu.entries.indices, id: \.self) { index in
                        item(menu.entries[index])
                    }
                } label: {
                    Label(menu.title, systemImage: menu.symbol)
                        .labelStyle(.titleAndIcon)
                }
                .menuStyle(.button)
                .buttonStyle(GlassHoverButtonStyle.action(showsMenuIndicator: true))
                .menuIndicator(.hidden)
                .menuOrder(.fixed)
            }
        }
    }

    @ViewBuilder
    private func item(_ entry: BrowseHeaderMenuEntry) -> some View {
        switch entry {
        case let .command(title, enabled, action):
            Button(action: action) { title }
                .disabled(!enabled)
        case let .toggle(title, isOn):
            Toggle(isOn: isOn) { title }
        case let .selection(submenu, options, selectedIndex):
            let picker = Picker(selection: selectedIndex) {
                ForEach(options.indices, id: \.self) { index in
                    options[index].tag(Optional(index))
                }
            } label: {
                if let submenu { Text(submenu) }
            }
            if submenu == nil {
                picker.pickerStyle(.inline)
            } else {
                picker.pickerStyle(.menu)
            }
        case .separator:
            Divider()
        }
    }
}
