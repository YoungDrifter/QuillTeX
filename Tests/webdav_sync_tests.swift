import Foundation
import CryptoKit

private final class MockWebDAVTransport: WebDAVTransport {
    var files: [String: Data] = [:]
    var directories: Set<String> = []
    var putCount = 0
    var failIndexWrite = false

    private func key(_ components: [String]) -> String {
        components.joined(separator: "/")
    }

    func testConnection() async throws {}

    func ensureDirectory(_ components: [String]) async throws {
        directories.insert(key(components))
    }

    func exists(_ components: [String]) async throws -> Bool {
        files[key(components)] != nil || directories.contains(key(components))
    }

    func get(_ components: [String]) async throws -> Data? {
        files[key(components)]
    }

    func put(_ data: Data, at components: [String], contentType: String) async throws {
        if failIndexWrite { throw WebDAVError.server(503, nil) }
        putCount += 1
        files[key(components)] = data
    }

    func put(fileAt url: URL, at components: [String], contentType: String) async throws {
        putCount += 1
        files[key(components)] = try Data(contentsOf: url)
    }

    func delete(_ components: [String]) async throws {
        files.removeValue(forKey: key(components))
    }
}

@main
struct WebDAVSyncTests {
    @MainActor
    static func main() async throws {
        var checks = 0
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            guard condition() else { fatalError("FAILED: \(message)") }
            checks += 1
        }

        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("QuillTeX-webdav-sync-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        try fm.createDirectory(at: base, withIntermediateDirectories: true)

        let dataDirectory = base.appendingPathComponent("data", isDirectory: true)
        let catalog = DocumentCatalog(directory: dataDirectory)

        let projectDirectory = base.appendingPathComponent("Papers/Alpha", isDirectory: true)
        try fm.createDirectory(at: projectDirectory, withIntermediateDirectories: true)
        let mainURL = projectDirectory.appendingPathComponent("main.tex")
        let pdfURL = projectDirectory.appendingPathComponent("main.pdf")
        try "\\documentclass{article}".write(to: mainURL, atomically: true, encoding: .utf8)
        try Data("%PDF-1.4\nfirst".utf8).write(to: pdfURL)

        let entry = try catalog.link(mainURL)
        let research = try catalog.createFolder(named: "Research")
        catalog.setFolder(entry.id, folderID: research.id)

        // MARK: - Snapshot

        let snapshot = try SyncSnapshotBuilder.build(catalog: catalog, outputDirectory: ".")
        check(snapshot.folders.count == 1, "snapshot includes library folders")
        check(snapshot.projects.count == 1, "snapshot includes library documents")
        check(snapshot.projects[0].id == entry.id.uuidString, "snapshot uses the stable library id")
        check(snapshot.projects[0].folderPath == ["Research"], "snapshot resolves the folder path")
        check(snapshot.projects[0].mainFileName == "main.tex", "snapshot records only the main file name")
        check(snapshot.pdfURLs[entry.id.uuidString] == pdfURL.standardizedFileURL,
              "snapshot resolves the compiled PDF beside the source")

        // MARK: - Hashing and deterministic index

        check(Data("abc".utf8).sha256Hex == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
              "SHA-256 helper matches the known digest")

        var content = SyncIndexContent(appVersion: "test", folders: snapshot.folders, projects: snapshot.projects)
        let firstFingerprint = try SyncEncoding.fingerprint(content)
        let repeatedFingerprint = try SyncEncoding.fingerprint(content)
        check(firstFingerprint == repeatedFingerprint,
              "index fingerprint is deterministic")
        content.projects[0].displayName = "Renamed"
        let renamedFingerprint = try SyncEncoding.fingerprint(content)
        check(firstFingerprint != renamedFingerprint,
              "a metadata change changes the index fingerprint")
        content.projects[0].displayName = "Alpha"

        // MARK: - Ledger round trip

        let store = SyncLedgerStore(directory: dataDirectory)
        var seed = SyncLedger()
        seed.indexFingerprint = firstFingerprint
        seed.revision = 3
        seed.uploadedBlobs = ["abc"]
        seed.lastSyncAt = Date(timeIntervalSince1970: 100)
        try store.save(seed)
        check(store.load().indexFingerprint == firstFingerprint, "ledger persists its fingerprint")
        check(store.load().revision == 3, "ledger persists its revision")
        check(store.load().lastSyncAt == Date(timeIntervalSince1970: 100), "ledger persists the last sync date")

        // Reset so the engine starts from a clean state.
        try store.save(SyncLedger())

        // MARK: - Incremental publish

        let transport = MockWebDAVTransport()
        let configuration = SyncConfiguration(remotePath: ["QuillTeX"], appVersion: "test")
        let engine = SyncEngine(catalog: catalog,
                                ledgerStore: store,
                                transport: transport,
                                configuration: configuration,
                                outputDirectory: ".")

        let cancelledSync = Task {
            try await engine.run { message in
                if message.hasPrefix("Reading ") {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }
        }
        do {
            _ = try await cancelledSync.value
            fatalError("FAILED: cancelling a sync during PDF preparation must stop it")
        } catch is CancellationError {
            check(transport.files.isEmpty && transport.directories.isEmpty,
                  "cancelling PDF preparation stops before any remote changes")
            check(store.load().lastSyncAt == nil, "cancelled sync does not record a completed sync")
        }

        let first = try await engine.run()
        check(first.uploadedPDFs == 1, "first sync uploads the PDF")
        check(first.uploadedIndex, "first sync uploads the index")
        check(first.projectCount == 1 && first.missingPDFs == 0, "first sync reports one complete project")
        check(transport.files["QuillTeX/v1/index.json"] != nil, "index is written below the remote folder")
        check(transport.files.keys.contains { $0.hasPrefix("QuillTeX/v1/blobs/") && $0.hasSuffix(".pdf") },
              "PDF is written as a content-addressed blob")
        let firstBlobKey = try XCTUnwrap(transport.files.keys.first {
            $0.hasPrefix("QuillTeX/v1/blobs/") && $0.hasSuffix(".pdf")
        })
        let afterFirstPutCount = transport.putCount

        let second = try await engine.run()
        check(second.uploadedPDFs == 0, "an unchanged sync does not re-upload the PDF")
        check(!second.uploadedIndex, "an unchanged sync does not re-upload the index")
        check(transport.putCount == afterFirstPutCount, "an unchanged sync performs no PUT")

        catalog.touch(entry.id)
        let touched = try await engine.run()
        check(touched.uploadedPDFs == 0, "opening a document does not re-upload its PDF")
        check(!touched.uploadedIndex, "a last-viewed change alone does not re-upload the index")
        check(transport.putCount == afterFirstPutCount, "a last-viewed change performs no PUT")

        let archive = try catalog.createFolder(named: "Archive")
        catalog.setFolder(entry.id, folderID: archive.id)
        let third = try await engine.run()
        check(third.uploadedPDFs == 0, "a folder move does not re-upload the PDF")
        check(third.uploadedIndex, "a folder move updates the index")
        check(transport.putCount == afterFirstPutCount + 1, "a folder move performs exactly one PUT")

        try Data("%PDF-1.4\nsecond".utf8).write(to: pdfURL)
        let fourth = try await engine.run()
        check(fourth.uploadedPDFs == 1, "a changed PDF is uploaded")
        check(fourth.uploadedIndex, "a changed PDF updates the index")
        check(transport.files[firstBlobKey] == nil, "the previous PDF blob is removed after the index update")

        let indexData = try XCTUnwrap(transport.files["QuillTeX/v1/index.json"])
        let index = try SyncEncoding.decoder().decode(SyncIndex.self, from: indexData)
        check(index.schemaVersion == 1, "index carries a schema version")
        check(index.projects.count == 1, "index carries the current project")
        check(index.projects[0].folderPath == ["Archive"], "index carries the updated folder path")
        check(index.projects[0].pdf != nil, "index points at the PDF blob")
        let body = String(decoding: indexData, as: UTF8.self)
        check(!body.contains(base.path), "index does not leak the local absolute path")

        try fm.removeItem(at: pdfURL)
        let fifth = try await engine.run()
        check(fifth.uploadedPDFs == 0, "a missing PDF is not uploaded")
        check(fifth.uploadedIndex, "a missing PDF changes the index")
        check(fifth.missingPDFs == 1, "a missing PDF is counted")

        let finalData = try XCTUnwrap(transport.files["QuillTeX/v1/index.json"])
        let finalIndex = try SyncEncoding.decoder().decode(SyncIndex.self, from: finalData)
        check(finalIndex.projects[0].pdf == nil, "a missing PDF becomes null in the index")

        // MARK: - Scoped publishing

        let chapterFolder = try catalog.createFolder(named: "Chapters", parentID: research.id)
        let emptyFolder = try catalog.createFolder(named: "Empty", parentID: research.id)
        let betaURL = projectDirectory.appendingPathComponent("beta.tex")
        let betaPDF = projectDirectory.appendingPathComponent("beta.pdf")
        let gammaURL = projectDirectory.appendingPathComponent("gamma.tex")
        let gammaPDF = projectDirectory.appendingPathComponent("gamma.pdf")
        try Data().write(to: betaURL)
        try Data().write(to: gammaURL)
        let beta = try catalog.link(betaURL)
        let gamma = try catalog.link(gammaURL)
        catalog.setFolder(beta.id, folderID: chapterFolder.id)
        let sharedPDF = Data("%PDF-1.4\nshared PDF".utf8)
        try sharedPDF.write(to: betaPDF)
        try sharedPDF.write(to: gammaPDF)

        let scopedTransport = MockWebDAVTransport()
        let scopedStore = SyncLedgerStore(directory: base.appendingPathComponent("scoped-data"))
        let scopedEngine = SyncEngine(catalog: catalog, ledgerStore: scopedStore, transport: scopedTransport,
                                      configuration: configuration, outputDirectory: ".")
        let indexKey = "QuillTeX/v1/index.json"
        func scopedIndex() throws -> SyncIndex {
            try SyncEncoding.decoder().decode(SyncIndex.self, from: XCTUnwrap(scopedTransport.files[indexKey]))
        }

        let one = try await scopedEngine.run(scope: .document(betaURL))
        let oneIndex = try scopedIndex()
        check(one.projectCount == 1 && one.uploadedPDFs == 1, "document sync uploads one selected PDF")
        check(oneIndex.projects.map(\.id) == [beta.id.uuidString], "a first document sync publishes only that document")
        check(oneIndex.folders.map(\.name) == ["Research", "Chapters"], "a document includes only its folder ancestry")
        check(oneIndex.revision == 1, "the first scoped index starts at revision one")

        let unsorted = try await scopedEngine.run(scope: .folder(nil))
        check(unsorted.projectCount == 1 && unsorted.uploadedPDFs == 0 && unsorted.uploadedIndex,
              "Unsorted sync includes unfiled documents and shares identical blobs")
        let beforeFolder = try scopedIndex()
        let outside = try XCTUnwrap(beforeFolder.projects.first { $0.id == gamma.id.uuidString })
        let outsideBlob = try XCTUnwrap(outside.pdf?.blob)

        // A new process with no local bookkeeping must preserve the published index.
        try scopedStore.save(SyncLedger())
        let newEngine = SyncEngine(catalog: catalog, ledgerStore: scopedStore, transport: scopedTransport,
                                    configuration: configuration, outputDirectory: ".")
        try Data("%PDF-1.4\nupdated chapter".utf8).write(to: betaPDF)
        try Data("%PDF-1.4\nunsynced outside change".utf8).write(to: gammaPDF)
        try catalog.renameFolder(research.id, to: "Updated Research")
        let folder = try await newEngine.run(scope: .folder(research.id))
        let afterFolder = try scopedIndex()
        check(folder.projectCount == 1 && folder.uploadedPDFs == 1, "folder sync publishes descendant documents only")
        check(afterFolder.folders.contains { $0.id == emptyFolder.id.uuidString }, "folder sync includes empty nested folders")
        check(afterFolder.projects.first { $0.id == beta.id.uuidString }?.folderPath == ["Updated Research", "Chapters"],
              "folder sync publishes the selected hierarchy")
        check(afterFolder.projects.first { $0.id == gamma.id.uuidString } == outside, "folder sync leaves unrelated published metadata intact")
        check(scopedTransport.files["QuillTeX/v1/\(outsideBlob)"] == sharedPDF, "a shared blob stays while another document references it")
        check(afterFolder.revision == beforeFolder.revision + 1, "scoped sync continues the published revision after resetting the ledger")

        let chapterBeforeFailure = try XCTUnwrap(afterFolder.projects.first { $0.id == beta.id.uuidString }?.pdf?.blob)
        try Data("%PDF-1.4\nretry chapter".utf8).write(to: betaPDF)
        scopedTransport.failIndexWrite = true
        do {
            _ = try await newEngine.run(scope: .document(betaURL))
            fatalError("FAILED: failed index write must fail scoped sync")
        } catch WebDAVError.server(503, nil) {}
        let afterFailure = try scopedIndex()
        check(afterFailure == afterFolder, "a failed publish leaves the old index intact")
        check(scopedTransport.files["QuillTeX/v1/\(chapterBeforeFailure)"] != nil, "a failed publish leaves the old PDF intact")

        scopedTransport.failIndexWrite = false
        let retry = try await newEngine.run(scope: .document(betaURL))
        check(retry.uploadedPDFs == 0 && retry.uploadedIndex, "retry reuses the PDF uploaded before the index failure")
        check(scopedTransport.files["QuillTeX/v1/\(chapterBeforeFailure)"] == nil, "successful retry cleans up the previous selected PDF")
        let unchanged = try await newEngine.run(scope: .document(betaURL))
        check(unchanged.uploadedPDFs == 0 && !unchanged.uploadedIndex, "unchanged scoped sync performs no upload")

        let validIndex = scopedTransport.files[indexKey]
        scopedTransport.files[indexKey] = Data("invalid index".utf8)
        let putCountBeforeInvalidIndex = scopedTransport.putCount
        do {
            _ = try await newEngine.run(scope: .document(betaURL))
            fatalError("FAILED: malformed remote index must fail scoped sync")
        } catch SyncError.invalidIndex {}
        check(scopedTransport.putCount == putCountBeforeInvalidIndex, "invalid remote index prevents any upload")
        scopedTransport.files[indexKey] = validIndex

        let full = try await newEngine.run()
        let fullIndex = try scopedIndex()
        check(full.projectCount == 3 && full.uploadedPDFs == 1 && full.uploadedIndex, "full sync still publishes the whole library after scoped syncs")
        check(fullIndex.projects.contains { $0.id == entry.id.uuidString }, "full sync includes previously unsynced documents")

        print("PASS: \(checks) webdav-sync assertions")
    }

    private static func XCTUnwrap<T>(_ value: T?) throws -> T {
        guard let value else { throw NSError(domain: "WebDAVSyncTests", code: 1,
                                            userInfo: [NSLocalizedDescriptionKey: "missing value"]) }
        return value
    }
}
