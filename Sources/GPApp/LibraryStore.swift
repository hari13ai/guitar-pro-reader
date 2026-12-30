import Foundation
import CryptoKit

/// Per-song practice state, keyed by the score file's content hash so
/// renaming or moving the original file never loses it (Smart Beat's
/// hash-keyed mixer memory, extended to speed/loop/track/backing).
struct SongState: Codable, Equatable, Sendable {
    var speed: Double = 1
    var loopEnabled: Bool = false
    var loopStartMeasure: Int = 0
    var loopEndMeasure: Int = 3
    var selectedTrackIndex: Int = 0
    var mutedTracks: [Int] = []
    var soloTracks: [Int] = []
    var volumes: [Double] = []
    var pans: [Double] = []
    /// ToneSettings by track index as a string key (JSON-safe).
    var tones: [String: ToneSettings] = [:]
    var transpose: Int = 0
    var capoSimulation: Int = 0
    var zoom: Double = 1
    var cursorMode: String = CursorMode.beatLine.rawValue
    var backingFileName: String? = nil
    var backingOffsetMs: Double = 0
    var backingVolume: Double = 0.9
    var backingMuted: Bool = false
    var synthMuted: Bool = false
}

struct LibraryEntry: Codable, Equatable, Identifiable, Sendable {
    /// SHA-256 hex of the file contents; also the stored file name.
    var id: String
    var title: String
    var artist: String
    var album: String
    var fileName: String
    var sourceFormat: String
    var measureCount: Int
    var trackCount: Int
    var importedAt: Date
    var lastOpenedAt: Date?
    var favorite: Bool
    /// User folder (mySongBook-style); nil = unfiled. Optional so
    /// pre-folder library.json files decode unchanged.
    var folderID: String? = nil
}

/// User-created library folder; entries reference it by id, so
/// renaming never touches entries and deleting unfiles them.
struct LibraryFolder: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var createdAt: Date
}

enum LibraryFilter: String, CaseIterable {
    case all, favorites, recent
}

/// Library sort order (settings page). Title is the long-standing
/// default; a saved choice wins and is never reset at launch.
enum LibrarySortOrder: String, CaseIterable, Sendable {
    case title, artist, recent, imported
}

/// Local score library: imported files are copied into the app
/// sandbox (Application Support/GuitarProReader/Library) with a JSON
/// metadata index, so the library survives the originals moving and
/// works identically on macOS and iPadOS. Batch import accepts files
/// and whole folders (recursive).
@MainActor
final class LibraryStore: ObservableObject {
    /// Last persistence failure (index/state/folder write, corrupt
    /// index, missing score file). DocumentStore surfaces it;
    /// writes never silently report success anymore.
    @Published private(set) var persistenceError: String? = nil
    @Published private(set) var entries: [LibraryEntry] = []
    @Published private(set) var folders: [LibraryFolder] = []
    @Published var sortOrder: LibrarySortOrder = .title {
        didSet {
            UserDefaults.standard.set(sortOrder.rawValue,
                                      forKey: "librarySortOrder")
        }
    }
    /// Group the library list by artist (default) or show one
    /// flat list in the chosen sort order.
    @Published var groupByArtist: Bool = true {
        didSet {
            UserDefaults.standard.set(groupByArtist,
                                      forKey: "libraryGroupByArtist")
        }
    }

    private var states: [String: SongState] = [:]

    nonisolated static var scoreExtensions: Set<String> {
        ["gp", "gpx", "gp5", "gp4", "gp3", "gtp", "gpif"]
    }
    nonisolated static var audioExtensions: Set<String> {
        ["mp3", "wav", "m4a", "aac", "flac", "aiff", "caf"]
    }

    private var rootURL: URL { Self.rootURL }

    nonisolated static var rootURL: URL {
        let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("GuitarProReader/Library",
                                           isDirectory: true)
    }

    nonisolated static var scoresDirectoryURL: URL {
        rootURL.appendingPathComponent("Scores", isDirectory: true)
    }
    private var scoresURL: URL {
        rootURL.appendingPathComponent("Scores", isDirectory: true)
    }
    private var backingURL: URL {
        rootURL.appendingPathComponent("Backing", isDirectory: true)
    }
    private var indexURL: URL {
        rootURL.appendingPathComponent("library.json")
    }
    private var foldersURL: URL {
        rootURL.appendingPathComponent("folders.json")
    }
    private var statesURL: URL {
        rootURL.appendingPathComponent("states.json")
    }

    init() {
        ensureDirectories()
        loadIndex()
        loadFolders()
        loadStates()
        // Saved preferences win over defaults; assigning in init
        // does not fire didSet, so nothing is written back.
        let defaults = UserDefaults.standard
        if let saved = LibrarySortOrder(
            rawValue: defaults.string(forKey: "librarySortOrder")
                ?? "") {
            sortOrder = saved
        }
        if defaults.object(forKey: "libraryGroupByArtist") != nil {
            groupByArtist = defaults.bool(forKey: "libraryGroupByArtist")
        }
    }

    @discardableResult
    private func ensureDirectories() -> Bool {
        for url in [rootURL, scoresURL, backingURL] {
            do {
                try FileManager.default.createDirectory(
                    at: url, withIntermediateDirectories: true)
            } catch {
                persistenceError = "library-directory: "
                    + error.localizedDescription
                return false
            }
        }
        return true
    }

    private func reportPersistence(_ message: String) {
        if persistenceError != message {
            persistenceError = message
        }
    }

    /// Loads a JSON file; a present-but-undecodable file is moved
    /// aside (never silently overwritten by the next save) and
    /// reported, instead of looking like an empty library.
    private func loadJSON<T: Decodable>(_ type: T.Type,
                                        from url: URL,
                                        label: String) -> T? {
        guard FileManager.default.fileExists(atPath: url.path)
        else { return nil }
        do {
            let data = try Data(contentsOf: url)
            return try JSONDecoder().decode(type, from: data)
        } catch {
            let backup = url.appendingPathExtension(
                "corrupt-\(Int(Date().timeIntervalSince1970))")
            try? FileManager.default.moveItem(at: url, to: backup)
            reportPersistence(
                "library-\(label)-corrupt: "
                    + error.localizedDescription)
            return nil
        }
    }

    @discardableResult
    private func saveJSON<T: Encodable>(_ value: T, to url: URL,
                                        label: String) -> Bool {
        guard ensureDirectories() else { return false }
        do {
            let data = try JSONEncoder().encode(value)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            reportPersistence("library-\(label)-save: "
                + error.localizedDescription)
            return false
        }
    }

    // MARK: Hashing

    nonisolated static func contentHash(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }
            .joined()
    }

    // MARK: Index / state persistence

    private func loadIndex() {
        guard let decoded = loadJSON([LibraryEntry].self,
                                     from: indexURL,
                                     label: "index") else { return }
        // Index entries whose score file is gone are dropped and
        // reported, not left as tappable dead entries.
        let present = decoded.filter {
            FileManager.default.fileExists(
                atPath: storedURL(for: $0).path)
        }
        entries = present
        if present.count != decoded.count {
            reportPersistence(
                "library-missing-files: "
                    + "\(decoded.count - present.count)")
            saveIndex()
        }
    }

    @discardableResult
    private func saveIndex() -> Bool {
        saveJSON(entries, to: indexURL, label: "index")
    }

    private func loadStates() {
        guard let decoded = loadJSON([String: SongState].self,
                                     from: statesURL,
                                     label: "states") else { return }
        states = decoded
    }

    @discardableResult
    private func saveStates() -> Bool {
        saveJSON(states, to: statesURL, label: "states")
    }

    func state(forHash hash: String) -> SongState? {
        states[hash]
    }

    func saveState(_ state: SongState, forHash hash: String) {
        guard states[hash] != state else { return }
        states[hash] = state
        saveStates()
    }

    // MARK: Import

    /// Copies one score into the library (or refreshes its metadata)
    /// and returns its hash. Parsing happens here so the index always
    /// carries real title/artist; unparseable data returns nil.
    @discardableResult
    func register(data: Data, filename: String,
                  score: Score? = nil) -> String? {
        guard data.count
                <= ZipArchive.maxTotalUncompressedBytes else {
            reportPersistence("library-file-too-large: \(filename)")
            return nil
        }
        let parsed: Score
        if let score {
            parsed = score
        } else if let attempt = try? ScoreIO.parse(data: data,
                                                   filename: filename) {
            parsed = attempt
        } else {
            return nil
        }
        let hash = Self.contentHash(of: data)
        guard ensureDirectories() else { return nil }
        let ext = (filename as NSString).pathExtension.lowercased()
        let storedName = hash + (ext.isEmpty ? ".gp" : "." + ext)
        let destination = scoresURL.appendingPathComponent(storedName)
        if !FileManager.default.fileExists(atPath: destination.path) {
            do {
                try data.write(to: destination, options: .atomic)
            } catch {
                // No file, no index entry, no success report.
                reportPersistence("library-score-save: "
                    + error.localizedDescription)
                return nil
            }
        }
        let title = parsed.title.isEmpty
            ? (filename as NSString).deletingPathExtension : parsed.title
        let previousEntries = entries
        if let index = entries.firstIndex(where: { $0.id == hash }) {
            entries[index].title = title
            entries[index].artist = parsed.artist
            entries[index].album = parsed.album
            entries[index].fileName = filename
            entries[index].sourceFormat = parsed.sourceFormat
            entries[index].measureCount = parsed.measureCount
            entries[index].trackCount = parsed.tracks.count
        } else {
            entries.append(LibraryEntry(
                id: hash, title: title, artist: parsed.artist,
                album: parsed.album, fileName: filename,
                sourceFormat: parsed.sourceFormat,
                measureCount: parsed.measureCount,
                trackCount: parsed.tracks.count,
                importedAt: Date(), lastOpenedAt: nil, favorite: false))
        }
        guard saveIndex() else {
            entries = previousEntries
            return nil
        }
        return hash
    }

    /// Batch import of files and/or folders (folders recurse).
    /// Returns (imported, skipped). Runs file IO on the caller's
    /// task; the UI calls it from a detached task for big folders.
    func importURLs(_ urls: [URL]) -> (imported: Int, skipped: Int) {
        var imported = 0
        var skipped = 0
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(
                atPath: url.path, isDirectory: &isDirectory) else {
                skipped += 1
                continue
            }
            if isDirectory.boolValue {
                let enumerator = FileManager.default.enumerator(
                    at: url, includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles])
                while let child = enumerator?.nextObject() as? URL {
                    guard Self.scoreExtensions.contains(
                        child.pathExtension.lowercased()) else { continue }
                    if importFile(child) { imported += 1 }
                    else { skipped += 1 }
                }
            } else if importFile(url) {
                imported += 1
            } else {
                skipped += 1
            }
        }
        return (imported, skipped)
    }

    /// Off-main-actor batch import: parses and copies files, returns
    /// index entries for `mergeImported`. Safe from a detached task.
    nonisolated static func importFiles(urls: [URL])
        -> (entries: [LibraryEntry], imported: Int, skipped: Int) {
        try? FileManager.default.createDirectory(
            at: scoresDirectoryURL, withIntermediateDirectories: true)
        var collected: [LibraryEntry] = []
        var imported = 0
        var skipped = 0
        func handle(_ url: URL) {
            let fileSize = (try? url.resourceValues(
                forKeys: [.fileSizeKey]))?.fileSize ?? Int.max
            guard scoreExtensions.contains(
                url.pathExtension.lowercased()),
                  fileSize <= ZipArchive.maxTotalUncompressedBytes,
                  let data = try? Data(contentsOf: url),
                  let parsed = try? ScoreIO.parse(
                    data: data, filename: url.lastPathComponent)
            else {
                skipped += 1
                return
            }
            let hash = contentHash(of: data)
            let ext = url.pathExtension.lowercased()
            let destination = scoresDirectoryURL.appendingPathComponent(
                hash + "." + ext)
            if !FileManager.default.fileExists(atPath: destination.path) {
                do {
                    try data.write(to: destination, options: .atomic)
                } catch {
                    // Copy failed: not imported, no index entry
                    // pointing at a missing file.
                    skipped += 1
                    return
                }
            }
            let title = parsed.title.isEmpty
                ? url.deletingPathExtension().lastPathComponent
                : parsed.title
            collected.append(LibraryEntry(
                id: hash, title: title, artist: parsed.artist,
                album: parsed.album, fileName: url.lastPathComponent,
                sourceFormat: parsed.sourceFormat,
                measureCount: parsed.measureCount,
                trackCount: parsed.tracks.count,
                importedAt: Date(), lastOpenedAt: nil, favorite: false))
            imported += 1
        }
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(
                atPath: url.path, isDirectory: &isDirectory) {
                if isDirectory.boolValue {
                    let enumerator = FileManager.default.enumerator(
                        at: url, includingPropertiesForKeys: nil,
                        options: [.skipsHiddenFiles])
                    while let child = enumerator?.nextObject() as? URL {
                        if scoreExtensions.contains(
                            child.pathExtension.lowercased()) {
                            handle(child)
                        }
                    }
                } else {
                    handle(url)
                }
            } else {
                skipped += 1
            }
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        return (collected, imported, skipped)
    }

    /// Merges detached-import entries, preserving favorite/recent
    /// flags of songs already in the library.
    @discardableResult
    func mergeImported(_ imported: [LibraryEntry]) -> Int {
        var dropped = 0
        for entry in imported {
            guard FileManager.default.fileExists(
                atPath: storedURL(for: entry).path) else {
                dropped += 1
                continue
            }
            if let index = entries.firstIndex(where: { $0.id == entry.id }) {
                let favorite = entries[index].favorite
                let lastOpened = entries[index].lastOpenedAt
                let folderID = entries[index].folderID
                entries[index] = entry
                entries[index].favorite = favorite
                entries[index].lastOpenedAt = lastOpened
                entries[index].folderID = folderID
            } else {
                entries.append(entry)
            }
        }
        if dropped > 0 {
            reportPersistence("library-missing-files: \(dropped)")
        }
        saveIndex()
        return dropped
    }

    private func importFile(_ url: URL) -> Bool {
        guard Self.scoreExtensions.contains(
            url.pathExtension.lowercased()),
              let data = try? Data(contentsOf: url) else { return false }
        return register(data: data, filename: url.lastPathComponent) != nil
    }

    // MARK: Lookup / mutation

    func entry(forHash hash: String) -> LibraryEntry? {
        entries.first { $0.id == hash }
    }

    func storedURL(for entry: LibraryEntry) -> URL {
        let ext = (entry.fileName as NSString).pathExtension.lowercased()
        return scoresURL.appendingPathComponent(
            entry.id + (ext.isEmpty ? ".gp" : "." + ext))
    }

    func data(for entry: LibraryEntry) -> Data? {
        try? Data(contentsOf: storedURL(for: entry))
    }

    func markOpened(hash: String) {
        guard let index = entries.firstIndex(where: { $0.id == hash })
        else { return }
        entries[index].lastOpenedAt = Date()
        saveIndex()
    }

    func toggleFavorite(hash: String) {
        guard let index = entries.firstIndex(where: { $0.id == hash })
        else { return }
        entries[index].favorite.toggle()
        saveIndex()
    }

    func remove(hash: String) {
        if let entry = entry(forHash: hash) {
            do {
                try FileManager.default.removeItem(
                    at: storedURL(for: entry))
            } catch {
                reportPersistence("library-remove: "
                    + error.localizedDescription)
            }
        }
        entries.removeAll { $0.id == hash }
        states[hash] = nil
        saveIndex()
        saveStates()
    }

    // MARK: Folders

    private func loadFolders() {
        guard let decoded = loadJSON([LibraryFolder].self,
                                     from: foldersURL,
                                     label: "folders") else { return }
        folders = decoded
    }

    @discardableResult
    private func saveFolders() -> Bool {
        saveJSON(folders, to: foldersURL, label: "folders")
    }

    @discardableResult
    func createFolder(name: String) -> LibraryFolder? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let folder = LibraryFolder(id: UUID().uuidString,
                                   name: trimmed, createdAt: Date())
        folders.append(folder)
        saveFolders()
        return folder
    }

    func renameFolder(id: String, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty,
              let index = folders.firstIndex(where: { $0.id == id })
        else { return }
        folders[index].name = trimmed
        saveFolders()
    }

    /// Deletes the folder only; its songs become unfiled.
    func deleteFolder(id: String) {
        folders.removeAll { $0.id == id }
        for index in entries.indices
        where entries[index].folderID == id {
            entries[index].folderID = nil
        }
        saveFolders()
        saveIndex()
    }

    func moveEntry(hash: String, toFolder folderID: String?) {
        guard let index = entries.firstIndex(where: { $0.id == hash })
        else { return }
        entries[index].folderID = folderID
        saveIndex()
    }

    func entries(inFolder folderID: String?) -> [LibraryEntry] {
        entries.filter { $0.folderID == folderID }
    }

    // MARK: Search / grouping

    func filtered(search: String, filter: LibraryFilter) -> [LibraryEntry] {
        var result = entries
        switch filter {
        case .all:
            break
        case .favorites:
            result = result.filter(\.favorite)
        case .recent:
            result = result.filter { $0.lastOpenedAt != nil }
                .sorted {
                    ($0.lastOpenedAt ?? .distantPast)
                        > ($1.lastOpenedAt ?? .distantPast)
                }
        }
        let query = search.trimmingCharacters(in: .whitespaces)
            .lowercased()
        if !query.isEmpty {
            result = result.filter {
                $0.title.lowercased().contains(query)
                    || $0.artist.lowercased().contains(query)
                    || $0.album.lowercased().contains(query)
                    || $0.fileName.lowercased().contains(query)
            }
        }
        if filter != .recent {
            switch sortOrder {
            case .title:
                result.sort {
                    $0.title.localizedCaseInsensitiveCompare($1.title)
                        == .orderedAscending
                }
            case .artist:
                result.sort {
                    let byArtist = $0.artist
                        .localizedCaseInsensitiveCompare($1.artist)
                    if byArtist != .orderedSame {
                        return byArtist == .orderedAscending
                    }
                    return $0.title
                        .localizedCaseInsensitiveCompare($1.title)
                        == .orderedAscending
                }
            case .recent:
                result.sort {
                    ($0.lastOpenedAt ?? .distantPast)
                        > ($1.lastOpenedAt ?? .distantPast)
                }
            case .imported:
                result.sort { $0.importedAt > $1.importedAt }
            }
        }
        return result
    }

    /// Entries grouped by artist (empty artist last, under a
    /// caller-provided label so grouping stays language-neutral).
    func groupedByArtist(_ list: [LibraryEntry],
                         unknownLabel: String)
        -> [(artist: String, entries: [LibraryEntry])] {
        var groups: [String: [LibraryEntry]] = [:]
        for entry in list {
            let key = entry.artist.isEmpty ? unknownLabel : entry.artist
            groups[key, default: []].append(entry)
        }
        return groups.keys.sorted {
            if $0 == unknownLabel { return false }
            if $1 == unknownLabel { return true }
            return $0.localizedCaseInsensitiveCompare($1)
                == .orderedAscending
        }.map { (artist: $0, entries: groups[$0] ?? []) }
    }

    // MARK: Backing audio storage

    /// Copies a backing audio file next to the library, keyed by the
    /// song hash, and returns the stored URL.
    func storeBacking(data: Data, filename: String,
                      forHash hash: String) -> URL? {
        ensureDirectories()
        let ext = (filename as NSString).pathExtension.lowercased()
        let name = hash + (ext.isEmpty ? ".mp3" : "." + ext)
        let destination = backingURL.appendingPathComponent(name)
        do {
            try data.write(to: destination, options: .atomic)
            return destination
        } catch {
            reportPersistence("library-backing-save: "
                + error.localizedDescription)
            return nil
        }
    }

    func backingURL(forHash hash: String, fileName: String) -> URL? {
        let ext = (fileName as NSString).pathExtension.lowercased()
        let url = backingURL.appendingPathComponent(
            hash + (ext.isEmpty ? ".mp3" : "." + ext))
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func removeBacking(forHash hash: String, fileName: String?) {
        guard let fileName,
              let url = backingURL(forHash: hash, fileName: fileName)
        else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
