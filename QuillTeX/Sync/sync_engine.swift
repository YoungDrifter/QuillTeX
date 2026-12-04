import Foundation

struct SyncSummary: Equatable {
    var uploadedPDFs: Int
    var uploadedIndex: Bool
    var projectCount: Int
    var missingPDFs: Int
    var revision: Int

    var message: String {
        if uploadedPDFs == 0 && !uploadedIndex {
            return missingPDFs > 0 ? "Already up to date · \(missingPDFs) without PDF" : "Already up to date"
        }
        var parts: [String] = []
        if uploadedPDFs > 0 {
            parts.append("\(uploadedPDFs) PDF\(uploadedPDFs == 1 ? "" : "s")")
        }
        if uploadedIndex {
            parts.append("library data")
        }
        var text = "Synced " + parts.joined(separator: " and ")
        if missingPDFs > 0 {
            text += " · \(missingPDFs) without PDF"
        }
        return text
    }
}

private struct StagedPDF: Sendable {
    var url: URL
    var hash: String
    var bytes: Int
    var modified: Double
}

/// One-way publisher: local library → WebDAV `index.json` + immutable PDF blobs.
/// A scoped publish reads the existing index so entries outside the selection
/// stay published. The remote index is never applied to the local library.
@MainActor
final class SyncEngine {
    private let catalog: DocumentCatalog
    private let ledgerStore: SyncLedgerStore
    private let transport: WebDAVTransport
    private let configuration: SyncConfiguration
    private let outputDirectory: String
    private var ledger: SyncLedger
    private var directoriesReady = false

    init(catalog: DocumentCatalog,
         ledgerStore: SyncLedgerStore,
         transport: WebDAVTransport,
         configuration: SyncConfiguration,
         outputDirectory: String) {
        self.catalog = catalog
        self.ledgerStore = ledgerStore
        self.transport = transport
        self.configuration = configuration
        self.outputDirectory = outputDirectory
        self.ledger = ledgerStore.load()
    }

    func run(scope: SyncScope = .library, progress: (String) -> Void = { _ in }) async throws -> SyncSummary {
        try Task.checkCancellation()
        let v1 = configuration.remotePath + ["v1"]
        let blobs = v1 + ["blobs"]
        let indexPath = v1 + ["index.json"]
        directoriesReady = false

        progress("Preparing library…")
        let snapshot = try SyncSnapshotBuilder.build(catalog: catalog, outputDirectory: outputDirectory, scope: scope)
        let published = scope.isLibrary ? nil : try await publishedIndex(at: indexPath)
        let oldProjects = published?.projects ?? []
        var projects = snapshot.projects
        let selectedIDs = Set(projects.map(\.id))
        let folders = mergedFolders(snapshot, published: published?.folders ?? [])
        var availableBlobs = scope.isLibrary
            ? Set(ledger.uploadedBlobs)
            : Set(oldProjects.compactMap { $0.pdf?.sha256 })
        var uploadedPDFs = 0
        var missingPDFs = 0

        if !scope.isLibrary {
            try applyPublishedFolderPaths(folders, checking: snapshot.folders, to: &projects)
        }
        for index in projects.indices {
            try Task.checkCancellation()
            let project = projects[index]
            guard let pdfURL = snapshot.pdfURLs[project.id] else {
                ledger.pdfStamps.removeValue(forKey: project.id)
                missingPDFs += 1
                continue
            }
            let result = try await uploadPDF(project: project, pdfURL: pdfURL,
                                             v1: v1, blobs: blobs, availableBlobs: availableBlobs, progress: progress)
            projects[index].pdf = result.record
            availableBlobs.insert(result.record.sha256)
            uploadedPDFs += result.uploaded
        }

        let allProjects = (oldProjects.filter { !selectedIDs.contains($0.id) } + projects).sorted { $0.id < $1.id }
        let content = SyncIndexContent(appVersion: configuration.appVersion,
                                       folders: folders,
                                       projects: allProjects)
        // "Last viewed" changes whenever a document is opened. It is useful
        // metadata but must not make the whole index look new on every sync.
        let fingerprint = try SyncEncoding.fingerprint(Self.fingerprintContent(content))
        let needsIndex: Bool
        if scope.isLibrary {
            if fingerprint != ledger.indexFingerprint {
                needsIndex = true
            } else {
                let exists = try await transport.exists(indexPath)
                needsIndex = !exists
            }
        } else if let published {
            let previous = SyncIndexContent(appVersion: published.appVersion, folders: published.folders, projects: published.projects)
            needsIndex = fingerprint != (try SyncEncoding.fingerprint(Self.fingerprintContent(previous)))
        } else {
            needsIndex = true
        }

        var revision = published?.revision ?? ledger.revision
        if needsIndex {
            try await prepareDirectories(v1: v1, blobs: blobs)
            try Task.checkCancellation()
            progress("Updating library…")
            revision = max(revision, ledger.revision, 0) + 1
            let index = SyncIndex(schemaVersion: 1,
                                  revision: revision,
                                  generatedAt: Date(),
                                  appVersion: content.appVersion,
                                  folders: content.folders,
                                  projects: content.projects)
            let data = try SyncEncoding.encoded(index)
            do {
                try await transport.put(data, at: indexPath, contentType: "application/json")
            } catch {
                // The server might have accepted a write whose response was
                // interrupted. Make the next full sync publish a fresh index.
                ledger.indexFingerprint = nil
                try? ledgerStore.save(ledger)
                throw error
            }
        }
        ledger.indexFingerprint = fingerprint
        ledger.revision = revision

        // Delete only after publishing the index, and keep shared PDF blobs.
        let referenced = Set(allProjects.compactMap { $0.pdf?.sha256 })
        let candidates = scope.isLibrary
            ? Set(ledger.uploadedBlobs)
            : Set(oldProjects.filter { selectedIDs.contains($0.id) }.compactMap { $0.pdf?.sha256 })
        let obsolete = candidates.subtracting(referenced)
        var removed = Set<String>()
        if !obsolete.isEmpty {
            progress("Cleaning up…")
            for hash in obsolete {
                if Task.isCancelled { break }
                do {
                    try await transport.delete(blobs + ["\(hash).pdf"])
                    removed.insert(hash)
                } catch {
                    // Keep failed deletions in the ledger for a later full sync.
                }
            }
        }
        ledger.uploadedBlobs = Array(Set(ledger.uploadedBlobs)
            .union(referenced).union(obsolete).subtracting(removed))
            .sorted()
        if scope.isLibrary {
            ledger.pdfStamps = ledger.pdfStamps.filter { referenced.contains($0.value.hash) }
        }
        ledger.lastSyncAt = Date()
        try? ledgerStore.save(ledger)

        return SyncSummary(uploadedPDFs: uploadedPDFs,
                           uploadedIndex: needsIndex,
                           projectCount: projects.count,
                           missingPDFs: missingPDFs,
                           revision: revision)
    }

    private func publishedIndex(at path: [String]) async throws -> SyncIndex? {
        guard let data = try await transport.get(path) else { return nil }
        guard let index = try? SyncEncoding.decoder().decode(SyncIndex.self, from: data),
              index.schemaVersion == 1,
              Set(index.folders.map(\.id)).count == index.folders.count,
              Set(index.projects.map(\.id)).count == index.projects.count else { throw SyncError.invalidIndex }
        return index
    }

    private func mergedFolders(_ snapshot: SyncSnapshotBuilder.Snapshot, published: [SyncFolderRecord]) -> [SyncFolderRecord] {
        guard !published.isEmpty else { return snapshot.folders }
        let publishedIDs = Set(published.map(\.id))
        let selectedIDs = snapshot.selectedFolderIDs
        var merged = published.filter { !selectedIDs.contains($0.id) }
        merged += snapshot.folders.filter { !selectedIDs.contains($0.id) && !publishedIDs.contains($0.id) }
        let insertion = published.firstIndex { selectedIDs.contains($0.id) } ?? merged.count
        merged.insert(contentsOf: snapshot.folders.filter { selectedIDs.contains($0.id) }, at: insertion)
        return merged
    }

    private func applyPublishedFolderPaths(_ folders: [SyncFolderRecord], checking required: [SyncFolderRecord],
                                           to projects: inout [SyncProjectRecord]) throws {
        let byID = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0) })
        func path(from id: String?) throws -> [String] {
            var names: [String] = []
            var current = id
            var visited = Set<String>()
            while let folderID = current, let folder = byID[folderID] {
                guard visited.insert(folderID).inserted else { throw SyncError.folderHierarchyConflict }
                names.append(folder.name)
                current = folder.parentID
            }
            return Array(names.reversed())
        }
        for folder in required { _ = try path(from: folder.id) }
        for index in projects.indices {
            projects[index].folderPath = try path(from: projects[index].folderID)
        }
    }

    // MARK: - PDFs

    private func uploadPDF(project: SyncProjectRecord,
                           pdfURL: URL,
                           v1: [String],
                           blobs: [String],
                           availableBlobs: Set<String>,
                           progress: (String) -> Void) async throws -> (record: SyncPDFRecord, uploaded: Int) {
        var staged: StagedPDF?
        defer {
            if let staged { try? FileManager.default.removeItem(at: staged.url) }
        }

        let stamp = Self.fileStamp(for: pdfURL)
        var hash: String
        if let existing = ledger.pdfStamps[project.id],
           let stamp,
           existing.bytes == stamp.bytes,
           abs(existing.modified - stamp.modified) < 0.001,
           ledger.uploadedBlobs.contains(existing.hash) {
            hash = existing.hash
        } else {
            progress("Reading \(project.displayName)…")
            let copy = try await Self.stage(pdfURL)
            staged = copy
            hash = copy.hash
            ledger.pdfStamps[project.id] = SyncPDFStamp(bytes: copy.bytes, modified: copy.modified, hash: copy.hash)
            try? ledgerStore.save(ledger)
        }

        var uploaded = 0
        var exists = availableBlobs.contains(hash)
        if !exists, ledger.uploadedBlobs.contains(hash) {
            exists = try await transport.exists(blobs + ["\(hash).pdf"])
        }
        if !exists {
            if staged == nil {
                let copy = try await Self.stage(pdfURL)
                staged = copy
                hash = copy.hash
                ledger.pdfStamps[project.id] = SyncPDFStamp(bytes: copy.bytes, modified: copy.modified, hash: copy.hash)
                try? ledgerStore.save(ledger)
            }
            try await prepareDirectories(v1: v1, blobs: blobs)
            progress("Uploading \(project.displayName)…")
            try await transport.put(fileAt: staged!.url,
                                    at: blobs + ["\(hash).pdf"],
                                    contentType: "application/pdf")
            if !ledger.uploadedBlobs.contains(hash) { ledger.uploadedBlobs.append(hash) }
            try? ledgerStore.save(ledger)
            uploaded = 1
        }

        let bytes = staged?.bytes ?? stamp?.bytes ?? 0
        return (SyncPDFRecord(blob: "blobs/\(hash).pdf", sha256: hash, bytes: bytes), uploaded)
    }

    private func prepareDirectories(v1: [String], blobs: [String]) async throws {
        try Task.checkCancellation()
        guard !directoriesReady else { return }
        try await transport.ensureDirectory(v1)
        try await transport.ensureDirectory(blobs)
        directoriesReady = true
    }

    private nonisolated static func fingerprintContent(_ content: SyncIndexContent) -> SyncIndexContent {
        var copy = content
        for index in copy.projects.indices {
            copy.projects[index].lastViewedAt = nil
        }
        return copy
    }

    private nonisolated static func fileStamp(for url: URL) -> (bytes: Int, modified: Double)? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
              let bytes = values.fileSize,
              let date = values.contentModificationDate else { return nil }
        return (bytes, date.timeIntervalSince1970)
    }

    /// Copy first, then hash and upload the copy. A concurrent AUTO compile can
    /// replace the PDF at any moment; the uploaded bytes must match the hash in
    /// the index.
    private nonisolated static func stage(_ url: URL) async throws -> StagedPDF {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let bytes = values?.fileSize ?? 0
        let modified = values?.contentModificationDate?.timeIntervalSince1970 ?? 0

        let staging = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent("QuillTeX-sync-\(UUID().uuidString).pdf")
            do {
                try FileManager.default.copyItem(at: url, to: temp)
                let hash = try FileDigest.sha256(of: temp)
                return StagedPDF(url: temp, hash: hash, bytes: bytes, modified: modified)
            } catch {
                try? FileManager.default.removeItem(at: temp)
                throw error
            }
        }
        return try await withTaskCancellationHandler {
            try await staging.value
        } onCancel: {
            staging.cancel()
        }
    }
}
