import SwiftUI

/// Score library sheet: search, favorites / recent filters, artist
/// grouping, batch import entry points. Opening an entry restores
/// that song's remembered speed/loop/mixer state (DocumentStore).
struct LibraryView: View {
    @ObservedObject var store: DocumentStore
    @EnvironmentObject private var language: LanguageStore
    @Environment(\.dismiss) private var dismiss

    @State private var search = ""
    @State private var filter: LibraryFilter = .all

    var onImportFiles: () -> Void
    var onImportFolder: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // Header + controls are one chrome container (controlBar)
            // with a single hairline above the list — no double strip.
            header
            controls
            hairline
            list
        }
        .background(Theme.background)
        .foregroundStyle(Theme.text)
        #if os(macOS)
        .frame(minWidth: 640, minHeight: 520)
        #endif
    }

    private var hairline: some View {
        Rectangle().fill(Theme.hairline).frame(height: 1)
    }

    private var header: some View {
        HStack {
            Text(language.t(.library))
                .font(.headline)
            Text("\(store.library.entries.count)")
                .font(Theme.controlLabelSmall.monospacedDigit())
                .foregroundStyle(Theme.secondaryText)
            Spacer()
            Button(language.t(.importScores)) { onImportFiles() }
                .buttonStyle(.bordered)
                .controlSize(.small)
            Button(language.t(.importFolder)) { onImportFolder() }
                .buttonStyle(.bordered)
                .controlSize(.small)
            Button(language.t(.close)) { dismiss() }
                .buttonStyle(.bordered)
                .controlSize(.small)
        }
        .padding(.horizontal, Theme.stripPaddingH)
        .padding(.top, Theme.panelPadding)
        .padding(.bottom, Theme.panelSpacing - 4)
        .background(Theme.controlBar)
    }

    private var controls: some View {
        HStack(spacing: Theme.panelSpacing) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Theme.secondaryText)
                TextField(language.t(.librarySearch), text: $search)
                    .textFieldStyle(.plain)
            }
            .padding(.horizontal, LayoutGrid.gap)
            .padding(.vertical, 5)
            .insetCard()
            Picker("", selection: $filter) {
                Text(language.t(.libraryAll)).tag(LibraryFilter.all)
                Text(language.t(.libraryFavorites))
                    .tag(LibraryFilter.favorites)
                Text(language.t(.libraryRecent)).tag(LibraryFilter.recent)
            }
            .pickerStyle(.segmented)
            .frame(width: 260)
            .labelsHidden()
        }
        .padding(.horizontal, Theme.stripPaddingH)
        .padding(.bottom, Theme.panelPadding)
        .background(Theme.controlBar)
    }

    @ViewBuilder
    private var list: some View {
        let filtered = store.library.filtered(search: search,
                                              filter: filter)
        if filtered.isEmpty {
            VStack(spacing: Theme.panelSpacing) {
                Image(systemName: "music.note.list")
                    .font(.largeTitle)
                    .foregroundStyle(Theme.secondaryText)
                Text(language.t(.libraryEmpty))
                    .font(.callout)
                    .foregroundStyle(Theme.secondaryText)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(24)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if store.library.groupByArtist {
                        ForEach(store.library.groupedByArtist(
                            filtered,
                            unknownLabel: language.t(.unknownArtist)),
                                id: \.artist) { group in
                            Text(group.artist)
                                .font(Theme.sectionHeader)
                                .foregroundStyle(Theme.secondaryText)
                                .padding(.horizontal,
                                         Theme.stripPaddingH)
                                .padding(.top, 14)
                                .padding(.bottom, 4)
                            ForEach(group.entries) { entry in
                                row(entry)
                            }
                        }
                    } else {
                        ForEach(filtered) { entry in
                            row(entry)
                        }
                    }
                }
                .padding(.bottom, 12)
            }
        }
    }

    private func row(_ entry: LibraryEntry) -> some View {
        HStack(spacing: Theme.panelSpacing) {
            Button {
                store.library.toggleFavorite(hash: entry.id)
            } label: {
                Image(systemName: entry.favorite ? "star.fill" : "star")
                    .foregroundStyle(entry.favorite
                                     ? Theme.chord : Theme.secondaryText)
            }
            .buttonStyle(.plain)
            .touchHitArea()
            .accessibilityLabel(language.t(entry.favorite
                                           ? .unfavorite : .favorite))
            .hoverTip(language.t(entry.favorite
                             ? .tipUnfavorite : .tipFavorite))
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.title)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .hoverTip(entry.title)
                Text(rowSubtitle(entry))
                    .font(Theme.metadata)
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer()
            if entry.id == store.currentHash {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Theme.playGreen)
            }
            Button(language.t(.openInLibrary)) {
                store.openLibraryEntry(entry)
                dismiss()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, Theme.stripPaddingH)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .onTapGesture {
            store.openLibraryEntry(entry)
            dismiss()
        }
        .contextMenu {
            Button(language.t(entry.favorite
                              ? .unfavorite : .favorite)) {
                store.library.toggleFavorite(hash: entry.id)
            }
            Button(language.t(.removeFromLibrary), role: .destructive) {
                store.library.remove(hash: entry.id)
            }
        }
    }

    private func rowSubtitle(_ entry: LibraryEntry) -> String {
        var parts: [String] = []
        if !entry.album.isEmpty { parts.append(entry.album) }
        parts.append("\(entry.measureCount) \(language.t(.measures))")
        parts.append("\(entry.trackCount) \(language.t(.tracksShort))")
        if let opened = entry.lastOpenedAt {
            let formatter = DateFormatter()
            formatter.dateStyle = .short
            formatter.timeStyle = .short
            parts.append(language.t(.lastOpened) + " "
                         + formatter.string(from: opened))
        } else {
            parts.append(language.t(.neverOpened))
        }
        return parts.joined(separator: " · ")
    }
}

/// Right-inspector library tab (GP mySongBook folders + Fretline
/// drag-in): opened songs auto-register (DocumentStore.open),
/// files/folders drop in, folders organize, search filters.
/// Single or double click opens and restores the song state.
struct LibraryPanelView: View {
    @ObservedObject var store: DocumentStore
    @EnvironmentObject private var language: LanguageStore
    @State private var search = ""
    @State private var filter: LibraryFilter = .all
    /// nil folder selection = all; .some(nil) = unfiled.
    @State private var folderSelection: String?? = nil
    @State private var dropTargeted = false
    @State private var newFolderName = ""
    @State private var showNewFolder = false
    @State private var renaming: LibraryFolder?
    @State private var renameText = ""

    private var visible: [LibraryEntry] {
        var list = store.library.filtered(search: search, filter: filter)
        if let selected = folderSelection {
            list = list.filter { $0.folderID == selected }
        }
        return list
    }

    var body: some View {
        VStack(alignment: .leading, spacing: LayoutGrid.gap) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Theme.secondaryText)
                TextField(language.t(.librarySearch), text: $search)
                    .textFieldStyle(.plain)
                Button {
                    newFolderName = ""
                    showNewFolder = true
                } label: {
                    Image(systemName: "folder.badge.plus")
                }
                .buttonStyle(.plain)
                .hoverTip(language.t(.tipNewFolder))
            }
            .padding(.horizontal, LayoutGrid.gap).padding(.vertical, 5)
            .insetCard()
            Picker("", selection: $filter) {
                Text(language.t(.libraryAll)).tag(LibraryFilter.all)
                Text(language.t(.libraryFavorites))
                    .tag(LibraryFilter.favorites)
                Text(language.t(.libraryRecent)).tag(LibraryFilter.recent)
            }
            .pickerStyle(.segmented).labelsHidden()
            folderChips
            Text(language.t(.libraryDropHint))
                .font(Theme.hint).foregroundStyle(Theme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
            if visible.isEmpty {
                Text(language.t(.libraryEmpty))
                    .font(Theme.controlLabelSmall).foregroundStyle(Theme.secondaryText)
            } else {
                ForEach(visible) { entry in row(entry) }
            }
        }
        .padding(LayoutGrid.mediumGap)
        .panelCard()
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: Theme.panelRadius)
                    .stroke(Theme.selection, lineWidth: 2)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            handleDrop(providers)
        }
        .alert(language.t(.newFolder), isPresented: $showNewFolder) {
            TextField(language.t(.folderName), text: $newFolderName)
            Button(language.t(.ok)) {
                if let folder = store.library
                    .createFolder(name: newFolderName) {
                    folderSelection = .some(folder.id)
                }
            }
            Button(language.t(.cancel), role: .cancel) {}
        }
        .alert(language.t(.renameFolder),
               isPresented: Binding(get: { renaming != nil },
                                    set: { if !$0 { renaming = nil } })) {
            TextField(language.t(.folderName), text: $renameText)
            Button(language.t(.ok)) {
                if let folder = renaming {
                    store.library.renameFolder(id: folder.id,
                                               name: renameText)
                }
                renaming = nil
            }
            Button(language.t(.cancel), role: .cancel) { renaming = nil }
        }
    }

    private var folderChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                chip(language.t(.libraryAll), selected: folderSelection == nil) {
                    folderSelection = nil
                }
                chip(language.t(.unfiled),
                     selected: folderSelection == .some(nil)) {
                    folderSelection = .some(nil)
                }
                ForEach(store.library.folders) { folder in
                    chip(folder.name,
                         selected: folderSelection == .some(folder.id)) {
                        folderSelection = .some(folder.id)
                    }
                    .contextMenu {
                        Button(language.t(.renameFolder)) {
                            renameText = folder.name
                            renaming = folder
                        }
                        Button(language.t(.deleteFolder),
                               role: .destructive) {
                            store.library.deleteFolder(id: folder.id)
                            if folderSelection == .some(folder.id) {
                                folderSelection = nil
                            }
                        }
                    }
                }
            }
        }
    }

    private func chip(_ title: String, selected: Bool,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: LayoutGrid.tightGap) {
                Image(systemName: "folder").font(Theme.metadata)
                Text(title).font(Theme.controlLabelSmall).lineLimit(1)
            }
            .padding(.horizontal, LayoutGrid.gap).padding(.vertical, 4)
            .background(selected ? Theme.selection.opacity(0.25)
                                 : Theme.inset)
            .clipShape(RoundedRectangle(cornerRadius: Theme.panelRadius))
        }
        .buttonStyle(.plain)
    }

    private func row(_ entry: LibraryEntry) -> some View {
        HStack(spacing: LayoutGrid.gap) {
            Button {
                store.library.toggleFavorite(hash: entry.id)
            } label: {
                Image(systemName: entry.favorite ? "star.fill" : "star")
                    .foregroundStyle(entry.favorite
                                     ? Theme.chord : Theme.secondaryText)
            }
            .buttonStyle(.plain)
            .hoverTip(language.t(entry.favorite
                             ? .tipUnfavorite : .tipFavorite))
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.title).font(.callout).lineLimit(1)
                    .truncationMode(.tail).hoverTip(entry.title)
                Text(subtitle(entry)).font(Theme.metadata)
                    .foregroundStyle(Theme.secondaryText)
                    .lineLimit(1).truncationMode(.tail)
            }
            Spacer()
            if entry.id == store.currentHash {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Theme.playGreen)
            }
        }
        .contentShape(Rectangle())
        // Single click opens immediately; double click lands on the
        // same open (state restore is idempotent), matching DAW
        // browser behaviour without a click-delay.
        .onTapGesture { store.openLibraryEntry(entry) }
        .contextMenu {
            Menu(language.t(.moveToFolder)) {
                Button(language.t(.unfiled)) {
                    store.library.moveEntry(hash: entry.id, toFolder: nil)
                }
                ForEach(store.library.folders) { folder in
                    Button(folder.name) {
                        store.library.moveEntry(hash: entry.id,
                                                toFolder: folder.id)
                    }
                }
            }
            Button(language.t(entry.favorite
                              ? .unfavorite : .favorite)) {
                store.library.toggleFavorite(hash: entry.id)
            }
            Button(language.t(.removeFromLibrary), role: .destructive) {
                store.library.remove(hash: entry.id)
            }
        }
    }

    private func subtitle(_ entry: LibraryEntry) -> String {
        var parts: [String] = []
        if !entry.artist.isEmpty { parts.append(entry.artist) }
        parts.append("\(entry.measureCount) \(language.t(.measures))")
        if let opened = entry.lastOpenedAt {
            let formatter = DateFormatter()
            formatter.dateStyle = .short
            formatter.timeStyle = .short
            parts.append(formatter.string(from: opened))
        }
        return parts.joined(separator: " · ")
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        var urls: [URL] = []
        let group = DispatchGroup()
        for provider in providers {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url { urls.append(url) }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            if !urls.isEmpty { store.importToLibrary(urls: urls) }
        }
        return true
    }
}
