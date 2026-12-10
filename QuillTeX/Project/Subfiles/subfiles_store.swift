import AppKit

extension ProjectStore {
    enum TeXFileRole: String, CaseIterable, Hashable {
        case main = "Main"
        case sub = "Sub"
        case other = "Others"
    }

    private func relatedTeXFiles(included: Set<URL> = []) -> [URL] {
        var files = Set(index.texFiles.map(\.standardizedFileURL) + documents.map { $0.url.standardizedFileURL })
        if let directory {
            files.formUnion(included.subtracting(files).filter { ProjectIndexer.isWithin($0, directory: directory) })
        }
        if let root { files.insert(root.standardizedFileURL) }
        return files.filter { $0.pathExtension.lowercased() == "tex" }
            .sorted { relativePath($0).localizedStandardCompare(relativePath($1)) == .orderedAscending }
    }

    private func sourceText(for url: URL) -> String? {
        documents.first { $0.url == url.standardizedFileURL }?.text
            ?? (try? String(contentsOf: url, encoding: .utf8))
    }

    private func declaredRoot(for url: URL) -> URL? {
        guard let text = sourceText(for: url), let path = ProjectIndexer.rootDirective(in: text) else { return nil }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath,
                   relativeTo: url.deletingLastPathComponent()).standardizedFileURL
    }

    func texFileRole(for url: URL) -> TeXFileRole {
        texFileRole(for: url.standardizedFileURL, included: indexedSourceURLs)
    }

    private func texFileRole(for url: URL, included: Set<URL>) -> TeXFileRole {
        guard let root else { return .other }
        if url == root { return .main }
        if included.contains(url) || declaredRoot(for: url) == root { return .sub }
        return .other
    }

    var mainTeXFiles: [URL] { root.map { [$0] } ?? [] }
    var subTeXFiles: [URL] {
        let included = indexedSourceURLs
        return relatedTeXFiles(included: included).filter { texFileRole(for: $0, included: included) == .sub }
    }
    var otherTeXFiles: [URL] {
        let main = Set(mainTeXFiles), sub = Set(subTeXFiles)
        return relatedTeXFiles().filter { !main.contains($0) && !sub.contains($0) }
    }

    func texFileRoleChangeRestriction(for url: URL, to role: TeXFileRole) -> String? {
        let url = url.standardizedFileURL
        if url == root, role != .main {
            return "Choose another file as Main first."
        }
        if role == .other, indexedSourceURLs.contains(url) {
            return "Remove the LaTeX command that includes this file before moving it to Others."
        }
        return nil
    }

    static func removingRootDirectives(from text: String) -> String {
        let literal = LaTeXHighlighter.spans(in: text).filter { $0.token == .verbatim }
        let matches = ProjectIndexer.matches(#"(?im)^(?:\x{FEFF})?[\t ]*%[\t ]*![\t ]*tex[\t ]+root[\t ]*=[^\r\n]*(?:\r\n|\n|\r)?"#, in: text)
            .filter { match in !literal.contains { NSIntersectionRange($0.range, match.range).length > 0 } }
        guard !matches.isEmpty else { return text }
        let result = NSMutableString(string: text)
        for match in matches.reversed() { result.deleteCharacters(in: match.range) }
        if text.hasPrefix("\u{FEFF}"), !(result as String).hasPrefix("\u{FEFF}") { result.insert("\u{FEFF}", at: 0) }
        return result as String
    }

    @discardableResult
    func setTeXFile(_ url: URL, role: TeXFileRole) throws -> Bool {
        guard texProjectEnabled, let root else {
            throw ProjectError.message("Enable TeX Project before changing file relationships.")
        }
        let url = url.standardizedFileURL
        guard url.pathExtension.lowercased() == "tex", let base = sourceDirectory ?? directory,
              ProjectIndexer.isWithin(url, directory: base), FileManager.default.fileExists(atPath: url.path) else {
            throw ProjectError.message("Choose an existing TeX file in this project.")
        }
        if role == .main {
            return try switchMainFile(to: url)
        }
        if let restriction = texFileRoleChangeRestriction(for: url, to: role) {
            throw ProjectError.message(restriction)
        }
        let document: SourceDocument
        if let existing = documents.first(where: { $0.url == url }) { document = existing }
        else {
            document = SourceDocument(url: url, text: try String(contentsOf: url, encoding: .utf8))
            documents.append(document)
        }
        guard !document.hasMarkedText else {
            throw ProjectError.message("Finish the current input method composition before changing this file.")
        }
        let updated: String
        switch role {
        case .main: return false
        case .sub:
            let path = Self.relativeFilePath(to: root, from: url.deletingLastPathComponent())
            updated = Self.updatingRootDirective(in: document.text, to: path, replacingExisting: true)
        case .other:
            updated = Self.removingRootDirectives(from: document.text)
        }
        guard updated != document.text else { return false }
        applyMetadataText(updated, to: document,
                          actionName: role == .sub ? "Add Main File Comment" : "Remove Main File Comment")
        if document.editorSurface == nil { edited(document) }
        openSource(url)
        refreshIndex(immediate: true)
        scheduleSessionSave()
        objectWillChange.send()
        return true
    }
}
