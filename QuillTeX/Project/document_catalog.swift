import Foundation
import Combine
import Darwin

/// Where the document library sidebar points: every document, starred documents,
/// one library folder (nil is the built-in Unsorted group) or one tag.
/// Drag payload for moving a library document into a sidebar folder. The entry
/// is referenced by UUID so a drop never depends on a stale row value.
enum LibraryEntryDragPayload {
    static let prefix = "quilltex-library-entry:"

    static func string(for id: UUID) -> String {
        prefix + id.uuidString
    }

    static func entryID(from payload: String) -> UUID? {
        guard payload.hasPrefix(prefix) else { return nil }
        return UUID(uuidString: String(payload.dropFirst(prefix.count)))
    }
}

/// Drag payload for manually reordering library folders in the sidebar.
enum LibraryFolderDragPayload {
    static let prefix = "quilltex-library-folder:"

    static func string(for id: UUID) -> String {
        prefix + id.uuidString
    }

    static func folderID(from payload: String) -> UUID? {
        guard payload.hasPrefix(prefix) else { return nil }
        return UUID(uuidString: String(payload.dropFirst(prefix.count)))
    }
}

enum LibrarySelection: Hashable {
    case all
    case starred
    case templates
    case newTab
    case folder(UUID?)
    case tag(String)
}

enum LibraryEntryKind: String, Codable {
    /// A folder-based LaTeX project with a selectable main .tex file.
    case project
    /// A single local .tex file linked into the library.
    case file
}

/// Accent used by a library folder in the sidebar. Existing snapshots have no
/// colour and keep the old positional palette until the user picks one.
enum LibraryFolderColor: String, Codable, CaseIterable, Identifiable {
    case blue, pink, orange, gray, green, purple
    var id: String { rawValue }
    var title: String {
        switch self {
        case .blue: "Blue"
        case .pink: "Pink"
        case .orange: "Orange"
        case .gray: "Gray"
        case .green: "Green"
        case .purple: "Purple"
        }
    }
}

struct LibraryFolder: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    var name: String
    var createdAt: Date = Date()
    var color: LibraryFolderColor?
    /// nil for a top-level folder; set to the containing folder for a subfolder.
    var parentID: UUID? = nil
    /// The order this folder's documents are shown in. nil means the folder has
    /// never been sorted and follows the manual order stored in `entries`.
    var sortOrder: LibrarySortOrder? = nil
}

/// A link to a local document. The library never owns or moves the file: it only
/// remembers the path plus the user's organisation (folder, star, tags).
struct LibraryEntry: Codable, Identifiable, Equatable {
    var id: UUID = UUID()
    /// Absolute path of the main .tex file.
    var path: String
    var displayName: String
    var kind: LibraryEntryKind = .file
    /// nil means the entry is in Unsorted.
    var folderID: UUID?
    var tags: [String] = []
    var starred: Bool = false
    var addedAt: Date = Date()
    var lastViewedAt: Date = Date()
    /// Main file modification date, refreshed from disk.
    var updatedAt: Date?
    /// Folder/project creation date on disk, refreshed from disk.
    var createdOnDiskAt: Date?
    /// The project folder, independent of the main file's location.
    var projectDirectoryPath: String?

    var url: URL { URL(fileURLWithPath: path) }
    var folderURL: URL {
        projectDirectoryPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? url.deletingLastPathComponent()
    }
}

struct LibraryDateGroup: Identifiable {
    var id: String { title }
    let title: String
    let entries: [LibraryEntry]
}

enum LibrarySortOrder: String, Codable, CaseIterable, Identifiable {
    case manual
    case name
    case kind
    case lastViewed
    case added
    case created
    case updated
    var id: String { rawValue }

    var defaultAscending: Bool {
        self == .manual || self == .name || self == .kind
    }

    var title: String {
        switch self {
        case .manual: "Manual"
        case .name: "Name"
        case .kind: "Kind"
        case .lastViewed: "Last Viewed"
        case .added: "Date Added"
        case .created: "Date Created"
        case .updated: "Date Updated"
        }
    }
}

/// Calendar groups shared by the document and template browsers. The caller
/// supplies already-sorted items, so both groups and rows follow its direction.
enum LibraryDateGrouping {
    static func groups<Item>(_ items: [Item], date: (Item) -> Date, ascending: Bool = false,
                             now: Date = Date(), calendar: Calendar = .current) -> [(title: String, items: [Item])] {
        let today = calendar.startOfDay(for: now)
        let boundaries = [0, -1, -7, -30].map {
            calendar.date(byAdding: .day, value: $0, to: today) ?? today
        }
        var buckets = Array(repeating: [Item](), count: 5)
        for item in items {
            let value = date(item)
            let index = boundaries.firstIndex { value >= $0 } ?? 4
            buckets[index].append(item)
        }
        let titles = ["Today", "Yesterday", "Last 7 Days", "Last 30 Days", "Earlier"]
        let indices = ascending ? Array(titles.indices.reversed()) : Array(titles.indices)
        return indices.compactMap { index in
            buckets[index].isEmpty ? nil : (titles[index], buckets[index])
        }
    }
}

/// Resolve the same output location as compilation before considering PDFs from
/// an earlier configuration. This is also used by library thumbnails and export.
enum LibraryPDFLocator {
    static func pdfURL(for entry: LibraryEntry, outputDirectory: String) -> URL? {
        let configured = (outputDirectory as NSString).expandingTildeInPath
        let sourceFolder = entry.url.deletingLastPathComponent()
        let output = configured.hasPrefix("/")
            ? URL(fileURLWithPath: configured, isDirectory: true)
            : sourceFolder.appendingPathComponent(configured.isEmpty ? "." : configured, isDirectory: true)
        let fileName = entry.url.deletingPathExtension().lastPathComponent + ".pdf"
        var candidates = [output.appendingPathComponent(fileName), sourceFolder.appendingPathComponent(fileName)]
        if entry.folderURL.path == sourceFolder.path {
            candidates.append(sourceFolder.deletingLastPathComponent().appendingPathComponent(fileName))
        }
        candidates.append(sourceFolder.appendingPathComponent("build").appendingPathComponent(fileName))
        var seen = Set<String>()
        for candidate in candidates {
            let url = candidate.standardizedFileURL
            guard seen.insert(url.path).inserted,
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            return url
        }
        return nil
    }
}

struct LibrarySnapshot: Codable {
    var version: Int = 1
    var folders: [LibraryFolder] = []
    var entries: [LibraryEntry] = []
    /// Unsorted has no LibraryFolder record, so its sort lives on the snapshot.
    var unsortedSortOrder: LibrarySortOrder? = nil
}

/// The previous history format owned by `DocumentLibrary`, decoded locally so the
/// catalog never has to depend on that store. Dates use the default JSON encoder
/// representation, matching how `RecentDocument` is written.
private struct LegacyRecentDocument: Decodable {
    let path: String
    let openedAt: Date
}

/// The user's document library. All local files stay where they are; this store
/// only records links and the organisation around them.
@MainActor
final class DocumentCatalog: ObservableObject {
    static let shared = DocumentCatalog()
    static let unsortedTitle = "Unsorted"

    let directory: URL
    var storageURL: URL { directory.appendingPathComponent("DocumentCatalog.json") }
    var legacyHistoryURL: URL { directory.appendingPathComponent("RecentDocuments.json") }

    @Published private(set) var folders: [LibraryFolder] = []
    @Published private(set) var entries: [LibraryEntry] = []
    @Published private(set) var unsortedSortOrder: LibrarySortOrder?
    @Published private(set) var storageError: String?

    /// False only when the snapshot file exists but cannot be decoded. Mutations
    /// must then fail instead of replacing the user's unreadable file.
    private var storageReadable = true

    private let errorDomain = "QuillTeX.DocumentCatalog"

    init(directory: URL? = nil) {
        let isolated = ProcessInfo.processInfo.environment["QUILLTEX_DATA_DIRECTORY"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        let target = directory ?? isolated
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("QuillTeX", isDirectory: true)
        self.directory = target
        do {
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        } catch {
            storageError = error.localizedDescription
        }
        loadInitialSnapshot()
    }

    // MARK: - Persistence

    private func loadInitialSnapshot() {
        if FileManager.default.fileExists(atPath: storageURL.path) {
            loadSnapshotFromDisk()
        } else {
            migrateLegacyHistoryIfNeeded()
        }
    }

    private func loadSnapshotFromDisk() {
        do {
            let data = try Data(contentsOf: storageURL)
            let snapshot = try JSONDecoder().decode(LibrarySnapshot.self, from: data)
            folders = snapshot.folders
            entries = snapshot.entries
            unsortedSortOrder = snapshot.unsortedSortOrder
            storageError = nil
            storageReadable = true
            backfillDiskDates()
        } catch {
            // The file may belong to a newer version or be damaged. Keep the user's
            // bytes on disk and refuse to write over them until it is fixed.
            folders = []
            entries = []
            storageError = error.localizedDescription
            storageReadable = false
        }
    }

    /// Older snapshots only knew when a document was linked. Fill the real file
    /// creation/update dates once so Created never shows the import time.
    private func backfillDiskDates() {
        var changed = false
        for index in entries.indices {
            let metadata = diskMetadata(for: entries[index])
            if entries[index].createdOnDiskAt == nil, let created = metadata.createdOnDiskAt {
                entries[index].createdOnDiskAt = created
                changed = true
            }
            if entries[index].updatedAt == nil, let updated = metadata.updatedAt {
                entries[index].updatedAt = updated
                changed = true
            }
        }
        if changed { persistIfPossible() }
    }

    /// One-time import of `DocumentLibrary`'s old recent-document list. The old
    /// history file is left alone so the previous store keeps working.
    private func migrateLegacyHistoryIfNeeded() {
        guard FileManager.default.fileExists(atPath: legacyHistoryURL.path) else { return }
        guard let data = try? Data(contentsOf: legacyHistoryURL),
              let legacy = try? JSONDecoder().decode([LegacyRecentDocument].self, from: data) else { return }
        var seen = Set<String>()
        var imported: [LibraryEntry] = []
        for item in legacy {
            let url = URL(fileURLWithPath: item.path).standardizedFileURL
            guard seen.insert(url.path).inserted else { continue }
            let kind: LibraryEntryKind = url.lastPathComponent == "main.tex" ? .project : .file
            var entry = LibraryEntry(
                path: url.path,
                displayName: kind == .project ? url.deletingLastPathComponent().lastPathComponent
                                             : url.deletingPathExtension().lastPathComponent,
                kind: kind
            )
            entry.addedAt = item.openedAt
            entry.lastViewedAt = item.openedAt
            imported.append(entry)
        }
        folders = []
        entries = imported
        storageReadable = true
        do {
            try persist()
        } catch {
            storageError = error.localizedDescription
        }
    }

    private func requireReadableStorage() throws {
        guard storageReadable else { throw CocoaError(.fileReadCorruptFile) }
    }

    private func encodedSnapshot(entries: [LibraryEntry]? = nil) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(LibrarySnapshot(folders: folders, entries: entries ?? self.entries,
                                                   unsortedSortOrder: unsortedSortOrder))
    }

    private func persist() throws {
        try requireReadableStorage()
        try encodedSnapshot().write(to: storageURL, options: .atomic)
    }

    /// Non-throwing mutations use this: a corrupt snapshot is never overwritten,
    /// and ordinary write failures are reported without undoing in-memory state.
    private func persistIfPossible() {
        guard storageReadable else { return }
        do {
            try persist()
        } catch {
            storageError = error.localizedDescription
        }
    }

    // MARK: - Queries

    func folder(id: UUID) -> LibraryFolder? {
        folders.first { $0.id == id }
    }

    /// Top-level folders, in creation order. A folder whose parent no longer
    /// exists is treated as top-level so it can never drop out of the sidebar.
    var rootFolders: [LibraryFolder] {
        let ids = Set(folders.map(\.id))
        return folders.filter { folder in
            guard let parentID = folder.parentID else { return true }
            return !ids.contains(parentID)
        }
    }

    /// Folders directly inside `parentID` (nil = top level), in creation order.
    func childFolders(of parentID: UUID?) -> [LibraryFolder] {
        folders.filter { $0.parentID == parentID }
    }

    /// Every folder below `id`, parents before children.
    func descendantFolders(of id: UUID) -> [LibraryFolder] {
        var result: [LibraryFolder] = []
        func append(_ parent: UUID) {
            for child in childFolders(of: parent) {
                result.append(child)
                append(child.id)
            }
        }
        append(id)
        return result
    }

    /// Folders in sidebar order with their nesting depth (depth-first).
    func foldersInTreeOrder() -> [(folder: LibraryFolder, depth: Int)] {
        var result: [(LibraryFolder, Int)] = []
        func append(_ folder: LibraryFolder, depth: Int) {
            result.append((folder, depth))
            for child in childFolders(of: folder.id) { append(child, depth: depth + 1) }
        }
        for folder in rootFolders { append(folder, depth: 0) }
        return result
    }

    func entry(id: UUID) -> LibraryEntry? {
        entries.first { $0.id == id }
    }

    func entry(forMainFile url: URL) -> LibraryEntry? {
        let path = url.standardizedFileURL.path
        return entries.first { $0.path == path }
    }

    func project(in directory: URL) -> LibraryEntry? {
        let path = directory.standardizedFileURL.path
        return entries.first { $0.kind == .project && $0.folderURL.standardizedFileURL.path == path }
    }

    func entries(inFolder id: UUID?) -> [LibraryEntry] {
        entries.filter { $0.folderID == id }
    }

    var starredEntries: [LibraryEntry] { entries.filter(\.starred) }

    var allTags: [String] {
        Self.normalizedTags(entries.flatMap(\.tags))
    }

    var unsortedEntries: [LibraryEntry] { entries(inFolder: nil) }

    func entries(in selection: LibrarySelection) -> [LibraryEntry] {
        switch selection {
        case .all:
            return entries
        case .starred:
            return starredEntries
        case .templates, .newTab:
            return []
        case .folder(let id):
            guard let id else { return unsortedEntries }
            var folderIDs = Set(descendantFolders(of: id).map(\.id))
            folderIDs.insert(id)
            return entries.filter { entry in
                guard let folderID = entry.folderID else { return false }
                return folderIDs.contains(folderID)
            }
        case .tag(let tag):
            let key = tag.lowercased()
            return entries.filter { entry in
                entry.tags.contains { $0.lowercased() == key }
            }
        }
    }

    func sorted(_ entries: [LibraryEntry], by order: LibrarySortOrder, ascending: Bool? = nil) -> [LibraryEntry] {
        let result: [LibraryEntry] = switch order {
        case .manual: entries
        case .lastViewed: entries.sorted { $0.lastViewedAt > $1.lastViewedAt }
        case .added: entries.sorted { $0.addedAt > $1.addedAt }
        case .created: entries.sorted { ($0.createdOnDiskAt ?? $0.addedAt) > ($1.createdOnDiskAt ?? $1.addedAt) }
        case .updated: entries.sorted { ($0.updatedAt ?? $0.addedAt) > ($1.updatedAt ?? $1.addedAt) }
        case .name: entries.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        case .kind:
            entries.sorted {
                if $0.kind.rawValue == $1.kind.rawValue {
                    return $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
                }
                return $0.kind.rawValue.localizedStandardCompare($1.kind.rawValue) == .orderedAscending
            }
        }
        guard order != .manual, let ascending, ascending != order.defaultAscending else { return result }
        return Array(result.reversed())
    }

    /// The folder's chosen order; folders that were never sorted follow the
    /// manual order of the catalog, which is what a Finder-style manual sort is.
    func sortOrder(in folderID: UUID?) -> LibrarySortOrder {
        if let folderID {
            return folders.first { $0.id == folderID }?.sortOrder ?? .manual
        }
        return unsortedSortOrder ?? .manual
    }

    func setSortOrder(_ order: LibrarySortOrder, in folderID: UUID?) {
        guard storageReadable else { return }
        if let folderID, let index = folders.firstIndex(where: { $0.id == folderID }) {
            folders[index].sortOrder = order
        } else if folderID == nil {
            unsortedSortOrder = order
        } else {
            return
        }
        persistIfPossible()
    }

    /// Dragging a document is a manual act: the affected folder drops whatever
    /// automatic order it had and keeps the hand-made order from now on.
    private func markManualSort(for folderID: UUID?) {
        if let folderID, let index = folders.firstIndex(where: { $0.id == folderID }) {
            folders[index].sortOrder = .manual
        } else if folderID == nil {
            unsortedSortOrder = .manual
        }
    }

    /// Finder-style date grouping by the entry's created date (`addedAt`).
    func grouped(_ entries: [LibraryEntry], now: Date = Date(), calendar: Calendar = .current) -> [LibraryDateGroup] {
        let startOfToday = calendar.startOfDay(for: now)
        let startOfYesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday) ?? startOfToday
        let startOfLast7Days = calendar.date(byAdding: .day, value: -7, to: startOfToday) ?? startOfYesterday
        let startOfLast30Days = calendar.date(byAdding: .day, value: -30, to: startOfToday) ?? startOfLast7Days

        var buckets: [[LibraryEntry]] = Array(repeating: [], count: 5)
        for entry in entries {
            let created = entry.createdOnDiskAt ?? entry.addedAt
            if created >= startOfToday {
                buckets[0].append(entry)
            } else if created >= startOfYesterday {
                buckets[1].append(entry)
            } else if created >= startOfLast7Days {
                buckets[2].append(entry)
            } else if created >= startOfLast30Days {
                buckets[3].append(entry)
            } else {
                buckets[4].append(entry)
            }
        }

        let titles = ["Today", "Yesterday", "Last 7 Days", "Last 30 Days", "Earlier"]
        var groups: [LibraryDateGroup] = []
        for (index, title) in titles.enumerated() where !buckets[index].isEmpty {
            groups.append(LibraryDateGroup(title: title, entries: buckets[index]))
        }
        return groups
    }

    func isMissing(_ entry: LibraryEntry) -> Bool {
        var info = stat()
        guard stat(entry.path, &info) != 0 else { return false }
        return errno == ENOENT || errno == ENOTDIR
    }

    // MARK: - Mutations

    @discardableResult
    func link(_ url: URL, displayName: String? = nil, projectDirectory: URL? = nil) throws -> LibraryEntry {
        try requireReadableStorage()
        let standardized = url.standardizedFileURL
        if let projectDirectory, let project = project(in: projectDirectory), project.path != standardized.path {
            return project
        }
        guard FileManager.default.fileExists(atPath: standardized.path) else {
            throw libraryError("The document could not be found at \(standardized.path).")
        }
        let existing = entry(forMainFile: standardized)
        let folder = projectDirectory ?? existing?.projectDirectoryPath.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let kind: LibraryEntryKind = folder != nil || existing?.kind == .project || standardized.lastPathComponent == "main.tex" ? .project : .file
        let name = resolvedDisplayName(displayName, for: standardized, kind: kind, projectDirectory: folder)

        if let index = entries.firstIndex(where: { $0.path == standardized.path }) {
            var entry = entries[index]
            // Relinking refreshes presentation and disk facts but keeps the user's
            // position in the library: identity, date added, folder, star, tags and
            // the last-viewed stamp are all preserved.
            if let displayName, !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                entry.displayName = name
            }
            entry.kind = kind
            entry.projectDirectoryPath = folder?.standardizedFileURL.path
            let metadata = diskMetadata(for: entry)
            entry.updatedAt = metadata.updatedAt
            entry.createdOnDiskAt = metadata.createdOnDiskAt
            entries[index] = entry
            try persist()
            return entry
        }

        var entry = LibraryEntry(path: standardized.path, displayName: name, kind: kind)
        entry.projectDirectoryPath = folder?.standardizedFileURL.path
        let metadata = diskMetadata(for: entry)
        entry.updatedAt = metadata.updatedAt
        entry.createdOnDiskAt = metadata.createdOnDiskAt
        entries.append(entry)
        try persist()
        return entry
    }

    /// Retarget the existing library item while preserving its organization.
    func changeMainFile(from previous: URL, to main: URL, in directory: URL) throws {
        try requireReadableStorage()
        var next = entries
        let current = entry(forMainFile: previous) ?? project(in: directory)
        if let linked = entry(forMainFile: main), linked.id != current?.id {
            throw libraryError("“\(main.lastPathComponent)” is already linked as a separate library item.")
        }
        var entry = current ?? LibraryEntry(path: previous.path, displayName: directory.lastPathComponent)
        entry.path = main.path
        entry.kind = .project
        entry.projectDirectoryPath = directory.standardizedFileURL.path
        let metadata = diskMetadata(for: entry)
        entry.updatedAt = metadata.updatedAt
        entry.createdOnDiskAt = metadata.createdOnDiskAt
        if let index = next.firstIndex(where: { $0.id == entry.id }) {
            next[index] = entry
        } else {
            next.append(entry)
        }
        try encodedSnapshot(entries: next).write(to: storageURL, options: .atomic)
        entries = next
    }

    func touch(_ id: UUID) {
        guard storageReadable, let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].lastViewedAt = Date()
        persistIfPossible()
    }

    func setStarred(_ id: UUID, _ starred: Bool) {
        guard storageReadable, let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].starred = starred
        persistIfPossible()
    }

    func toggleStar(_ id: UUID) {
        setStarred(id, !(entry(id: id)?.starred ?? false))
    }

    func setFolder(_ id: UUID, folderID: UUID?) {
        guard storageReadable, let index = entries.firstIndex(where: { $0.id == id }) else { return }
        // Unknown folders (for example one deleted on another screen) become Unsorted.
        let resolved = folderID.flatMap { folder(id: $0) != nil ? $0 : nil }
        let previous = entries[index].folderID
        entries[index].folderID = resolved
        markManualSort(for: previous)
        markManualSort(for: resolved)
        persistIfPossible()
    }

    func setTags(_ id: UUID, tags: [String]) throws {
        try requireReadableStorage()
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].tags = Self.normalizedTags(tags)
        try persist()
    }

    /// Keep the library entry attached to its file after a disk rename. Only an
    /// unchanged default label follows the new file name; a custom display name
    /// stays put.
    func relocate(_ id: UUID, to path: String, displayName: String? = nil) throws {
        try requireReadableStorage()
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        entries[index].path = path
        if let displayName { entries[index].displayName = displayName }
        try persist()
    }

    func rename(_ id: UUID, to name: String) throws {
        try requireReadableStorage()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw libraryError("The document name cannot be empty.")
        }
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        // Only the library label changes; the file on disk keeps its name.
        entries[index].displayName = trimmed
        try persist()
    }

    func removeEntry(_ id: UUID) {
        guard storageReadable else { return }
        entries.removeAll { $0.id == id }
        persistIfPossible()
    }

    @discardableResult
    func createFolder(named name: String, color: LibraryFolderColor? = nil,
                      parentID: UUID? = nil) throws -> LibraryFolder {
        try requireReadableStorage()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw libraryError("The folder name cannot be empty.")
        }
        if let parentID, folder(id: parentID) == nil {
            throw libraryError("The containing folder could not be found.")
        }
        // Sibling folders cannot share a name; the same name may be reused in
        // different parents, just like folders on disk.
        guard !folders.contains(where: {
            $0.parentID == parentID && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
        }) else {
            throw libraryError("A folder named \"\(trimmed)\" already exists here.")
        }
        let folder = LibraryFolder(name: trimmed, color: color, parentID: parentID)
        folders.append(folder)
        try persist()
        return folder
    }

    /// Changes only the folder's accent. The folder identity, documents and
    /// ordering stay untouched.
    func setFolderColor(_ id: UUID, color: LibraryFolderColor?) {
        guard storageReadable, let index = folders.firstIndex(where: { $0.id == id }) else { return }
        guard folders[index].color != color else { return }
        folders[index].color = color
        persistIfPossible()
    }

    func renameFolder(_ id: UUID, to name: String) throws {
        try requireReadableStorage()
        guard let index = folders.firstIndex(where: { $0.id == id }) else {
            throw libraryError("The folder could not be found.")
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw libraryError("The folder name cannot be empty.")
        }
        let parentID = folders[index].parentID
        guard !folders.contains(where: {
            $0.id != id && $0.parentID == parentID && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
        }) else {
            throw libraryError("A folder named \"\(trimmed)\" already exists here.")
        }
        folders[index].name = trimmed
        try persist()
    }

    func deleteFolder(_ id: UUID) {
        guard storageReadable, folders.contains(where: { $0.id == id }) else { return }
        // Deleting a folder removes the subfolders that live inside it as well.
        var doomed: Set<UUID> = [id]
        var added = true
        while added {
            added = false
            for folder in folders where folder.parentID.map({ doomed.contains($0) }) == true
                                      && !doomed.contains(folder.id) {
                doomed.insert(folder.id)
                added = true
            }
        }
        folders.removeAll { doomed.contains($0.id) }
        // Deleting a folder never deletes documents; they fall back to Unsorted.
        for entryIndex in entries.indices where entries[entryIndex].folderID.map({ doomed.contains($0) }) == true {
            entries[entryIndex].folderID = nil
        }
        persistIfPossible()
    }

    /// Manual sidebar ordering: put `id` immediately before `targetID` among the
    /// target's siblings. A nil target files the folder at the end of the top
    /// level (used when dropping onto Unsorted).
    func moveFolder(_ id: UUID, before targetID: UUID?) {
        guard storageReadable, let dragged = folder(id: id) else { return }
        guard targetID != id else { return }
        if let targetID, let target = folder(id: targetID) {
            // Never file a folder inside itself: reject a target in its subtree.
            guard !descendantFolders(of: id).contains(where: { $0.id == targetID }) else { return }
            folders.removeAll { $0.id == id }
            var moved = dragged
            moved.parentID = target.parentID
            if let index = folders.firstIndex(where: { $0.id == targetID }) {
                folders.insert(moved, at: index)
            } else {
                folders.append(moved)
            }
        } else {
            folders.removeAll { $0.id == id }
            var moved = dragged
            moved.parentID = nil
            folders.append(moved)
        }
        persistIfPossible()
    }

    /// Manual sidebar ordering for documents: put `id` immediately before the
    /// target document inside the same folder. A nil target appends it to its
    /// current folder.
    func moveEntry(_ id: UUID, before targetID: UUID?) {
        guard storageReadable, let entryIndex = entries.firstIndex(where: { $0.id == id }) else { return }
        guard targetID != id else { return }
        var moved = entries.remove(at: entryIndex)
        if let targetID, let target = entry(id: targetID) {
            moved.folderID = target.folderID
            let insertIndex = entries.firstIndex(where: { $0.id == targetID }) ?? entries.endIndex
            entries.insert(moved, at: insertIndex)
        } else {
            entries.append(moved)
        }
        markManualSort(for: moved.folderID)
        persistIfPossible()
    }

    func refreshMetadata() {
        guard storageReadable else { return }
        // Refresh in one pass and publish once so every library view sees the
        // same entries, with the sidebar's manual order preserved.
        let refreshed = entries.compactMap { entry -> LibraryEntry? in
            guard !isMissing(entry) else { return nil }
            var entry = entry
            let metadata = diskMetadata(for: entry)
            if let updated = metadata.updatedAt {
                entry.updatedAt = updated
            }
            if let created = metadata.createdOnDiskAt {
                entry.createdOnDiskAt = created
            }
            return entry
        }
        guard refreshed != entries else { return }
        entries = refreshed
        persistIfPossible()
    }

    func reload() {
        guard FileManager.default.fileExists(atPath: storageURL.path) else {
            folders = []
            entries = []
            storageError = nil
            storageReadable = true
            return
        }
        loadSnapshotFromDisk()
    }

    // MARK: - Helpers

    private func resolvedDisplayName(_ given: String?, for url: URL, kind: LibraryEntryKind,
                                     projectDirectory: URL?) -> String {
        if let given {
            let trimmed = given.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        if kind == .project {
            return (projectDirectory ?? url.deletingLastPathComponent()).lastPathComponent
        }
        return url.deletingPathExtension().lastPathComponent
    }

    private func diskMetadata(for entry: LibraryEntry) -> (updatedAt: Date?, createdOnDiskAt: Date?) {
        let modified = (try? entry.url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
        let createdURL = entry.kind == .project ? entry.folderURL : entry.url
        let created = (try? createdURL.resourceValues(forKeys: [.creationDateKey]))?.creationDate
        return (modified, created)
    }

    private func libraryError(_ message: String) -> NSError {
        NSError(domain: errorDomain, code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    /// Trim, drop empty tags, dedupe case-insensitively (keeping the first spelling)
    /// and sort for display.
    private static func normalizedTags(_ tags: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in tags {
            let tag = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tag.isEmpty else { continue }
            guard seen.insert(tag.lowercased()).inserted else { continue }
            result.append(tag)
        }
        return result.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}

/// Default location for new documents, configurable in Settings.
@MainActor
final class LibraryPreferences: ObservableObject {
    static let shared = LibraryPreferences()
    static var defaultDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("QuillTeX", isDirectory: true)
    }

    private let defaults: UserDefaults
    private let key = "quilltex.newDocumentDirectory"
    private let lastDirectoryKey = "quilltex.lastNewDocumentDirectory"
    @Published var newDocumentDirectory: URL

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.string(forKey: key).map { URL(fileURLWithPath: $0, isDirectory: true) }
        newDocumentDirectory = stored ?? Self.defaultDirectory
    }

    /// The folder chosen the last time a document was created. It is offered
    /// first in the New Document sheet, independently of the Settings default.
    var lastDocumentDirectory: URL? {
        guard let path = defaults.string(forKey: lastDirectoryKey) else { return nil }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return nil }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    var newDocumentStartDirectory: URL {
        lastDocumentDirectory ?? newDocumentDirectory
    }

    func rememberLastDocumentDirectory(_ url: URL) {
        defaults.set(url.path, forKey: lastDirectoryKey)
    }

    func setDirectory(_ url: URL) {
        newDocumentDirectory = url
        defaults.set(url.path, forKey: key)
    }

    func resetToDefault() {
        defaults.removeObject(forKey: key)
        newDocumentDirectory = Self.defaultDirectory
    }
}

/// Creates the on-disk shape of a new document: one folder named after the
/// document containing a same-named main .tex file.
enum LibraryDocumentCreator {
    /// Make a user-provided name safe for a single file/folder component.
    static func sanitizedName(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return "Untitled" }

        name = name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .replacingOccurrences(of: "\u{0}", with: "-")

        while name.hasPrefix(".") {
            name.removeFirst()
        }
        name = trimmingTrailingDotsAndSpaces(name)
        guard !name.isEmpty else { return "Untitled" }

        if name.count > 120 {
            name = String(name.prefix(120))
            name = trimmingTrailingDotsAndSpaces(name)
        }
        return name.isEmpty ? "Untitled" : name
    }

    private static func trimmingTrailingDotsAndSpaces(_ name: String) -> String {
        var result = name
        while let last = result.last, last == "." || last == " " {
            result.removeLast()
        }
        return result
    }

    @discardableResult
    static func create(named rawName: String, templateSource: String, in directory: URL,
                       fileManager: FileManager = .default) throws -> URL {
        let name = sanitizedName(rawName)
        // The parent may not exist yet for a brand-new preference directory.
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        // Never overwrite an existing file or folder: "Name", "Name 2", "Name 3", …
        var folderURL = directory.appendingPathComponent(name, isDirectory: true)
        var suffix = 2
        while fileManager.fileExists(atPath: folderURL.path) {
            folderURL = directory.appendingPathComponent("\(name) \(suffix)", isDirectory: true)
            suffix += 1
        }
        try fileManager.createDirectory(at: folderURL, withIntermediateDirectories: true)

        let folderName = folderURL.lastPathComponent
        let mainURL = folderURL.appendingPathComponent(folderName + ".tex", isDirectory: false)
        do {
            try templateSource.write(to: mainURL, atomically: true, encoding: .utf8)
        } catch {
            // A half-created document would be confusing; leave no empty folder behind.
            try? fileManager.removeItem(at: folderURL)
            throw error
        }
        return mainURL
    }
}
