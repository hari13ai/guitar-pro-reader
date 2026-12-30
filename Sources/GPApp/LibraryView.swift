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
                .font(.caption.monospacedDigit())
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
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Theme.secondaryText)
                TextField(language.t(.librarySearch), text: $search)
                    .textFieldStyle(.plain)
            }
            .padding(.horizontal, 8)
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
            VStack(spacing: 10) {
                Image(systemName: "music.note.list")
                    .font(.system(size: 34))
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
                                .font(.caption.bold())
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
        HStack(spacing: 10) {
            Button {
                store.library.toggleFavorite(hash: entry.id)
            } label: {
                Image(systemName: entry.favorite ? "star.fill" : "star")
                    .foregroundStyle(entry.favorite
                                     ? Theme.chord : Theme.secondaryText)
            }
            .buttonStyle(.plain)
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
                    .font(.caption2)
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
