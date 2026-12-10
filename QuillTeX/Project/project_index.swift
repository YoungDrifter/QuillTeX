import Foundation

/// Only files whose contents changed are scanned again.
final class ProjectIndexCache: @unchecked Sendable {
    struct Analysis {
        let text: String
        let clean: String
        let floats: (figures: [NavigationNode], tables: [NavigationNode])
        let tokens: [NSTextCheckingResult]
        let commands: [String]
        let environments: [String]
        init(text: String, file: URL) {
            self.text = text
            clean = ProjectIndexer.masked(text)
            floats = ProjectIndexer.floats(in: text, file: file)
            let declarations = ProjectDeclarationScanner.declarations(in: clean)
            commands = declarations.commands
            environments = declarations.environments
            tokens = ProjectIndexer.matches(#"\\(part|chapter|section|subsection|subsubsection|label|input|include|subfile|includegraphics|pgfplotstableread|csvreader|begin|end)\*?\s*(?:\[[^\]]*\]\s*)?\{([^{}]*(?:\{[^{}]*\}[^{}]*)*)\}|\\addplot\+?\s*(?:\[[^\]]*\]\s*)?table\s*(?:\[[^\]]*\]\s*)?\{([^}]*)\}|\\input\s+([^\s{}%]+)|\\addcontentsline\s*\{toc\}\s*\{(part|chapter|section|subsection|subsubsection)\}\s*\{((?:[^{}]|\{[^{}]*\})*)\}"#, in: clean)
        }
    }
    struct Inventory {
        var directory: URL
        var folders: [NavigationNode]
        var texFiles: [URL]
        var expires: Date
    }
    private struct DiskText {
        var modified: Date?
        var size: Int?
        var text: String
    }
    private let lock = NSLock()
    private var disk: [URL: DiskText] = [:]
    private var analyses: [URL: Analysis] = [:]
    private var citations: [URL: (text: String, keys: [String])] = [:]
    private var cachedInventory: Inventory?
    private var analysisScans = 0
    /// A long editing session touches many files; keep the caches useful but
    /// bounded. Re-reading or re-analysing an evicted file is cheap.
    private static let maximumCachedFiles = 512
    var scanCount: Int { lock.lock(); defer { lock.unlock() }; return analysisScans }

    private func trim<T>(_ cache: inout [URL: T]) {
        while cache.count > Self.maximumCachedFiles, let key = cache.keys.first {
            cache.removeValue(forKey: key)
        }
    }
    func text(at url: URL) throws -> String {
        let url = url.standardizedFileURL
        let values = try url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        lock.lock()
        let previous = disk[url]
        lock.unlock()
        if let previous, previous.modified == values.contentModificationDate, previous.size == values.fileSize { return previous.text }
        let text = try String(contentsOf: url, encoding: .utf8)
        lock.lock(); disk[url] = DiskText(modified: values.contentModificationDate, size: values.fileSize, text: text); trim(&disk); lock.unlock()
        return text
    }
    func analysis(text: String, file: URL) -> Analysis {
        lock.lock(); let previous = analyses[file]; lock.unlock()
        if let previous, previous.text == text { return previous }
        let result = Analysis(text: text, file: file)
        lock.lock(); analyses[file] = result; analysisScans += 1; trim(&analyses); lock.unlock()
        return result
    }
    func citationKeys(text: String, file: URL) -> [String] {
        lock.lock(); let previous = citations[file]; lock.unlock()
        if let previous, previous.text == text { return previous.keys }
        let keys = ProjectIndexer.citationKeys(in: text)
        lock.lock(); citations[file] = (text, keys); trim(&citations); lock.unlock()
        return keys
    }
    func inventory(for directory: URL) -> Inventory? {
        lock.lock(); defer { lock.unlock() }
        guard let inventory = cachedInventory, inventory.directory == directory, inventory.expires > Date() else { return nil }
        return inventory
    }
    func storeInventory(directory: URL, folders: [NavigationNode], texFiles: [URL]) {
        lock.lock(); defer { lock.unlock() }
        cachedInventory = Inventory(directory: directory, folders: folders, texFiles: texFiles, expires: Date().addingTimeInterval(3))
    }
    func invalidateInventory() {
        lock.lock(); cachedInventory = nil; disk = [:]; lock.unlock()
    }
}

enum ProjectDeclarationScanner {
    static func declarations(in text: String) -> (commands: [String], environments: [String]) {
        let clean = ProjectIndexer.masked(text) as NSString
        var commands: [String] = []
        var environments: [String] = []
        let commandPattern = #"\\(?:newcommand|renewcommand|providecommand|DeclareRobustCommand|DeclareMathOperator)\*?\s*(?:\{\s*)?(\\[A-Za-z@]+)|\\(?:gdef|edef|xdef|def)\s*(\\[A-Za-z@]+)"#
        for match in ProjectIndexer.matches(commandPattern, in: clean as String) {
            for group in 1..<match.numberOfRanges where match.range(at: group).location != NSNotFound {
                commands.append(clean.substring(with: match.range(at: group)))
            }
        }
        let environmentPattern = #"\\(?:newenvironment|renewenvironment|newtheorem)\*?\s*\{([^{}]+)\}"#
        for match in ProjectIndexer.matches(environmentPattern, in: clean as String) {
            environments.append(clean.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return (Array(Set(commands)).sorted(), Array(Set(environments)).sorted())
    }
}

struct NavigationNode: Identifiable, Sendable {
    enum Kind: String, Sendable { case group, section, label, source, resource, folder, boundary, issue, figure, table }
    let id: String
    var title: String
    var kind: Kind
    var url: URL?
    var offset: Int = 0 // UTF-16 offsets match NSTextView and NSRange.
    var children: [NavigationNode] = []
    var detail: String? = nil
    var count: Int? = nil
    var isMissing: Bool = false
}

struct ProjectIndex: Sendable {
    var structure: [NavigationNode] = []
    var subfiles: [NavigationNode] = []
    var folders: [NavigationNode] = []
    var texFiles: [URL] = []
    /// Floats, in document order, for the Structure view.
    var figures: [NavigationNode] = []
    var tables: [NavigationNode] = []
    /// Label names (`\label{...}`) and BibTeX keys, offered by the editor's completion.
    var labels: [String] = []
    var citations: [String] = []
    var commands: [String] = []
    var environments: [String] = []
    var issues: [String] = []
}

struct ProjectIndexer {
    let root: URL
    let overrides: [URL: String]
    var cache: ProjectIndexCache? = nil
    var projectDirectory: URL? = nil
    private var directory: URL { root.deletingLastPathComponent() }

    static func isWithin(_ url: URL, directory: URL) -> Bool {
        let base = directory.resolvingSymlinksInPath().standardizedFileURL.path
        let path = url.resolvingSymlinksInPath().standardizedFileURL.path
        return path == base || path.hasPrefix(base + "/")
    }

    /// Turns the raw heading a custom environment writes to the .toc into a
    /// readable title. The exercise package stores
    /// `\exercise@name{第~\thequestion~题}{Question~\thequestion}`, so expand
    /// its language branch and the question counter before stripping leftovers.
    static func expandTOCTitle(_ raw: String, chinese: Bool, question: Int) -> String {
        var title = raw
        let namePattern = #"\\exercise@name\s*\{([^{}]*)\}\s*\{([^{}]*)\}"#
        if let regex = try? NSRegularExpression(pattern: namePattern) {
            title = regex.stringByReplacingMatches(in: title,
                                                   range: NSRange(location: 0, length: (title as NSString).length),
                                                   withTemplate: chinese ? "$1" : "$2")
        }
        title = title.replacingOccurrences(of: #"\\thequestion|\\arabic\s*\{question\}"#,
                                           with: "\(question)", options: .regularExpression)
        title = title.replacingOccurrences(of: "~", with: " ")
        title = title.replacingOccurrences(of: #"\\[A-Za-z@]+|[{}]"#, with: "", options: .regularExpression)
        return title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Reads the `.toc` LaTeX writes next to the main file (or in its build
    /// folder). The entries are the document's real table of contents, so any
    /// custom environment that adds a line there is represented, not just the
    /// headings this parser recognizes in source.
    static func parseTOC(near root: URL) -> [(level: Int, title: String)]? {
        let stem = root.deletingPathExtension().lastPathComponent
        let folder = root.deletingLastPathComponent()
        let candidates = [folder.appendingPathComponent(stem + ".toc"),
                          folder.appendingPathComponent("build").appendingPathComponent(stem + ".toc")]
        guard let url = candidates.first(where: { FileManager.default.fileExists(atPath: $0.path) }),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let levels = ["part": 0, "chapter": 1, "section": 2, "subsection": 3, "subsubsection": 4]
        let ns = text as NSString
        var entries: [(Int, String)] = []
        var search = 0
        while search < ns.length {
            let found = ns.range(of: "\\contentsline", options: [], range: NSRange(location: search, length: ns.length - search))
            guard found.location != NSNotFound else { break }
            var cursor = skipTOCWhitespace(ns, found.location + found.length)
            guard let levelGroup = braceGroup(ns, at: cursor) else { search = cursor; continue }
            let levelName = ns.substring(with: levelGroup.content).trimmingCharacters(in: .whitespacesAndNewlines)
            cursor = skipTOCWhitespace(ns, levelGroup.end)
            guard let titleGroup = braceGroup(ns, at: cursor), let level = levels[levelName] else {
                search = max(levelGroup.end, 1); continue
            }
            let title = cleanTOCTitle(ns.substring(with: titleGroup.content))
            if !title.isEmpty { entries.append((level, title)) }
            search = titleGroup.end
        }
        return entries.isEmpty ? nil : entries
    }

    /// Keeps every source heading (so an out-of-date `.toc` never hides a newer
    /// section) and slots the `.toc`-only entries in where LaTeX put them.
    static func mergedOutline(_ toc: [(level: Int, title: String)],
                              source: [(level: Int, node: NavigationNode)],
                              sourceTexts: [(url: URL, text: String)],
                              root: URL) -> [(level: Int, node: NavigationNode)] {
        func key(_ level: Int, _ title: String) -> String {
            let normalized = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return "\(level)|\(normalized)"
        }
        var available: [String: [Int]] = [:]
        for (index, item) in source.enumerated() where item.level >= 0 {
            available[key(item.level, item.node.title), default: []].append(index)
        }
        var match: [Int: Int] = [:]
        for (index, entry) in toc.enumerated() {
            let k = key(entry.level, entry.title)
            if var list = available[k], let sourceIndex = list.first {
                list.removeFirst()
                available[k] = list
                match[index] = sourceIndex
            }
        }
        var before: [Int: [(Int, String)]] = [:]
        var after: [Int: [(Int, String)]] = [:]
        var atStart: [(Int, String)] = []
        for (index, entry) in toc.enumerated() where match[index] == nil {
            if let next = (index + 1..<toc.count).first(where: { match[$0] != nil }), let anchor = match[next] {
                before[anchor, default: []].append((entry.level, entry.title))
            } else if let previous = (0..<index).reversed().first(where: { match[$0] != nil }), let anchor = match[previous] {
                after[anchor, default: []].append((entry.level, entry.title))
            } else {
                atStart.append((entry.level, entry.title))
            }
        }
        func makeNode(_ entry: (level: Int, title: String), anchor: NavigationNode?) -> NavigationNode {
            var url: URL?
            var offset: Int?
            for (file, text) in sourceTexts {
                if let range = text.range(of: entry.title) {
                    url = file
                    offset = text.utf16.distance(from: text.utf16.startIndex, to: range.lowerBound)
                    break
                }
            }
            return NavigationNode(id: "toc:\(entry.level):\(entry.title):\(offset ?? -1)",
                                  title: entry.title, kind: .section,
                                  url: url ?? anchor?.url ?? root,
                                  offset: offset ?? anchor?.offset ?? 0)
        }
        var result: [(Int, NavigationNode)] = []
        func append(_ entries: [(Int, String)], anchor: NavigationNode?) {
            for entry in entries { result.append((entry.0, makeNode(entry, anchor: anchor))) }
        }
        append(atStart, anchor: source.first?.node)
        for (index, item) in source.enumerated() {
            if let inserts = before[index] { append(inserts, anchor: item.node) }
            result.append(item)
            if let inserts = after[index] { append(inserts, anchor: item.node) }
        }
        return result
    }

    private static func skipTOCWhitespace(_ ns: NSString, _ index: Int) -> Int {
        var cursor = index
        while cursor < ns.length {
            let unit = ns.character(at: cursor)
            guard let scalar = UnicodeScalar(unit), CharacterSet.whitespacesAndNewlines.contains(scalar) else { break }
            cursor += 1
        }
        return cursor
    }

    private static func braceGroup(_ ns: NSString, at index: Int) -> (content: NSRange, end: Int)? {
        guard index < ns.length, ns.character(at: index) == 123 else { return nil }
        var depth = 0
        var cursor = index
        while cursor < ns.length {
            let unit = ns.character(at: cursor)
            if unit == 123 { depth += 1 }
            if unit == 125 {
                depth -= 1
                if depth == 0 {
                    return (NSRange(location: index + 1, length: cursor - index - 1), cursor + 1)
                }
            }
            cursor += 1
        }
        return nil
    }

    private static func cleanTOCTitle(_ raw: String) -> String {
        var title = raw
        title = title.replacingOccurrences(of: #"\\texorpdfstring\s*\{([^{}]*)\}\s*\{[^{}]*\}"#, with: "$1", options: .regularExpression)
        title = title.replacingOccurrences(of: #"\\numberline\s*\{[^{}]*\}"#, with: "", options: .regularExpression)
        title = title.replacingOccurrences(of: #"\\[A-Za-z@]+\s*"#, with: "", options: .regularExpression)
        title = title.replacingOccurrences(of: "\\ ", with: " ")
        title = title.replacingOccurrences(of: "~", with: " ")
        title = title.replacingOccurrences(of: "{", with: "").replacingOccurrences(of: "}", with: "")
        title = title.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func matches(_ pattern: String, in text: String) -> [NSTextCheckingResult] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        return regex.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length))
    }

    /// Mask ignored regions without shifting any UTF-16 source positions.
    static func masked(_ text: String) -> String {
        let string = NSMutableString(string: text)
        let pattern = #"(?s)\\begin\{(verbatim\*?|Verbatim|lstlisting|minted|comment)\}.*?\\end\{\1\}|\\verb\*?([^\w\s]).*?\2|(?m)(?<!\\)%[^\r\n]*"#
        for match in matches(pattern, in: text).reversed() {
            let original = (text as NSString).substring(with: match.range)
            let replacement = original.utf16.map { ($0 == 10 || $0 == 13) ? String(UnicodeScalar(Int($0))!) : " " }.joined()
            string.replaceCharacters(in: match.range, with: replacement)
        }
        return string as String
    }

    /// Keys declared in a BibTeX file, in the order they appear.
    /// Figures and tables: an environment, its caption and its label. LaTeX lets the
    /// caption come before or after the label, so both are looked up inside the block.
    static func floats(in text: String, file: URL) -> (figures: [NavigationNode], tables: [NavigationNode]) {
        let masked = masked(text)
        let ns = masked as NSString
        var figures: [NavigationNode] = []
        var tables: [NavigationNode] = []
        for match in matches(#"(?s)\\begin\{(figure\*?|table\*?)\}(.*?)\\end\{\1\}"#, in: masked) {
            let environment = ns.substring(with: match.range(at: 1))
            let body = ns.substring(with: match.range(at: 2))
            let isFigure = environment.hasPrefix("figure")
            var title: String?
            if let caption = matches(#"\\caption(?:\[[^\]]*\])?\{([^{}]*(?:\{[^{}]*\}[^{}]*)*)\}"#, in: body).first {
                title = (body as NSString).substring(with: caption.range(at: 1))
            }
            if title == nil, let graphic = matches(#"\\includegraphics(?:\[[^\]]*\])?\{([^}]*)\}"#, in: body).first {
                title = ((body as NSString).substring(with: graphic.range(at: 1)) as NSString).lastPathComponent
            }
            var label: String?
            if let found = matches(#"\\label\{([^}]*)\}"#, in: body).first {
                label = (body as NSString).substring(with: found.range(at: 1))
            }
            let node = NavigationNode(id: "\(file.path):\(match.range.location):\(environment)",
                                      title: title ?? (isFigure ? "Figure" : "Table"),
                                      kind: isFigure ? .figure : .table,
                                      url: file,
                                      offset: match.range.location,
                                      detail: label)
            if isFigure { figures.append(node) } else { tables.append(node) }
        }
        return (figures, tables)
    }

    static func citationKeys(in text: String) -> [String] {
        var keys: [String] = []
        for match in matches(#"(?m)^\s*@[A-Za-z]+\s*[({]\s*([^,\s})]+)"#, in: text) {
            let key = (text as NSString).substring(with: match.range(at: 1))
            if !key.isEmpty, !keys.contains(key) { keys.append(key) }
        }
        return keys
    }

    /// Recognise standalone documents, while keeping subfiles-package children
    /// and files pointing at a different root out of the project entry points.
    static func isMainDocument(_ text: String, at url: URL) -> Bool {
        if let directive = rootDirective(in: text) {
            let declared = URL(fileURLWithPath: directive, relativeTo: url.deletingLastPathComponent())
            if declared.standardizedFileURL != url.standardizedFileURL { return false }
        }
        let clean = masked(text)
        guard let match = matches(#"\\documentclass\s*(?:\[[^\]]*\]\s*)?\{([^{}]+)\}"#, in: clean).first else { return false }
        let name = (clean as NSString).substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
        return name != "subfiles"
    }

    static func rootDirective(in text: String) -> String? {
        guard let match = matches(#"(?im)^\s*%\s*!\s*tex\s+root\s*=\s*(.+?)\s*$"#, in: text).first else { return nil }
        return (text as NSString).substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Why a source file could not be turned into text. Missing and unreadable files
    /// are reported apart: macOS refuses reads in protected folders, and that is a
    /// permission problem the user can fix, not a missing file.
    enum SourceRead {
        case text(String)
        case missing
        case unreadable
        case denied
    }

    static func isPermissionError(_ error: Error) -> Bool {
        let code = (error as NSError).code
        return code == NSFileReadNoPermissionError || code == EACCES || code == EPERM
    }

    func build() -> ProjectIndex {
        var result = ProjectIndex()
        var visited = Set<URL>()
        var outline: [(level: Int, node: NavigationNode)] = []
        var sourceTexts: [(url: URL, text: String)] = []
        var chineseDocument = false
        var questionCount = 0
        var labels: [NavigationNode] = []
        var figures: [NavigationNode] = []
        var tables: [NavigationNode] = []
        var graphicPaths: [URL] = [directory]
        let levels = ["part": 0, "chapter": 1, "section": 2, "subsection": 3, "subsubsection": 4]

        func read(_ url: URL) -> SourceRead {
            if let override = overrides[url.standardizedFileURL] { return .text(override) }
            do { return .text(try cache?.text(at: url) ?? String(contentsOf: url, encoding: .utf8)) }
            catch {
                if Self.isPermissionError(error) { return .denied }
                return FileManager.default.fileExists(atPath: url.path) ? .unreadable : .missing
            }
        }
        func resolve(_ value: String, from file: URL, extensions: [String], graphics: Bool = false) -> URL? {
            guard !value.contains("\\"), !value.contains("#") else { return nil }
            let bases = [file.deletingLastPathComponent(), directory] + (graphics ? graphicPaths : [])
            for base in bases {
                let candidate = (value.hasPrefix("/") ? URL(fileURLWithPath: value) : base.appendingPathComponent(value)).standardizedFileURL
                let variants = candidate.pathExtension.isEmpty ? [candidate] + extensions.map { candidate.appendingPathExtension($0) } : [candidate]
                if let found = variants.first(where: { FileManager.default.fileExists(atPath: $0.path) }) { return found }
            }
            return nil
        }
        func visit(_ input: URL, ancestry: Set<URL>) -> NavigationNode {
            let file = input.standardizedFileURL
            let identity = file.resolvingSymlinksInPath()
            var node = NavigationNode(id: "source:\(file.path)", title: file.lastPathComponent, kind: .source, url: file, detail: file == root ? "ROOT" : nil)
            if Task.isCancelled { return node }
            if ancestry.contains(identity) {
                node.detail = "Circular reference"
                result.issues.append("Circular reference: \(file.lastPathComponent)")
                return node
            }
            // Duplicate inclusions remain visible, but do not duplicate structure or statistics.
            if visited.contains(identity) { node.detail = "Duplicate inclusion"; return node }
            let source: String
            switch read(file) {
            case .text(let text):
                source = text
            case .denied:
                node.isMissing = true; node.detail = "No permission to read"
                result.issues.append("No permission: \(file.path)"); return node
            case .missing:
                node.isMissing = true; node.detail = "File not found"
                result.issues.append("Missing: \(file.path)"); return node
            case .unreadable:
                node.isMissing = true; node.detail = "Cannot be read as UTF-8"
                result.issues.append("Cannot read: \(file.path)"); return node
            }
            visited.insert(identity)
            sourceTexts.append((file, source))
            if file == root {
                // The exercise package renders Chinese headings only for ctex, so
                // use the same rule when expanding custom TOC entries.
                chineseDocument = source.range(of: #"\\(?:documentclass|usepackage)\s*(?:\[[^\]]*\])?\s*\{[^}]*ctex"#,
                                               options: .regularExpression) != nil
            }
            let analysis = cache?.analysis(text: source, file: file) ?? ProjectIndexCache.Analysis(text: source, file: file)
            let floats = analysis.floats
            figures.append(contentsOf: floats.figures)
            tables.append(contentsOf: floats.tables)
            let clean = analysis.clean
            result.commands.append(contentsOf: analysis.commands)
            result.environments.append(contentsOf: analysis.environments)
            let ns = clean as NSString
            for paths in Self.matches(#"\\graphicspath\s*\{((?:\s*\{[^}]*\}\s*)+)\}"#, in: clean) {
                for path in Self.matches(#"\{([^}]*)\}"#, in: ns.substring(with: paths.range(at: 1))) {
                    let inner = ns.substring(with: paths.range(at: 1)) as NSString
                    graphicPaths.append(file.deletingLastPathComponent().appendingPathComponent(inner.substring(with: path.range(at: 1))))
                }
            }
            for match in analysis.tokens {
                if Task.isCancelled { return node }
                // Custom environments (for example the exercise package's question)
                // register their headings through \addcontentsline instead of
                // \section, so mirror LaTeX's own TOC mechanism here.
                if match.range(at: 5).location != NSNotFound {
                    let levelName = ns.substring(with: match.range(at: 5))
                    let rawTitle = ns.substring(with: match.range(at: 6))
                    let title = Self.expandTOCTitle(rawTitle, chinese: chineseDocument, question: questionCount)
                    let id = "\(file.path):\(match.range.location):toc"
                    if !title.isEmpty, let level = levels[levelName] {
                        outline.append((level, NavigationNode(id: id, title: title, kind: .section, url: file, offset: match.range.location)))
                    }
                    continue
                }
                let command = match.range(at: 1).location == NSNotFound ? (match.range(at: 3).location == NSNotFound ? "input" : "table") : ns.substring(with: match.range(at: 1))
                let argRange = match.range(at: 2).location != NSNotFound ? match.range(at: 2) : (match.range(at: 3).location != NSNotFound ? match.range(at: 3) : match.range(at: 4))
                let value = ns.substring(with: argRange).trimmingCharacters(in: .whitespacesAndNewlines)
                if command == "begin", value == "question" {
                    // The academic_exercise package adds a TOC line from inside the
                    // environment, which never appears in the source. Mirror its
                    // numbering so the outline lists each question like the PDF TOC.
                    questionCount += 1
                    let title = chineseDocument ? "第 \(questionCount) 题" : "Question \(questionCount)"
                    let questionID = "\(file.path):\(match.range.location):question"
                    outline.append((2, NavigationNode(id: questionID, title: title, kind: .section,
                                                      url: file, offset: match.range.location)))
                }
                let id = "\(file.path):\(match.range.location):\(command)"
                if let level = levels[command] {
                    let title = value.replacingOccurrences(of: #"\\[A-Za-z]+"#, with: "", options: .regularExpression).replacingOccurrences(of: "{", with: "").replacingOccurrences(of: "}", with: "")
                    outline.append((level, NavigationNode(id: id, title: title, kind: .section, url: file, offset: match.range.location)))
                } else if command == "label" {
                    labels.append(NavigationNode(id: id, title: value, kind: .label, url: file, offset: match.range.location))
                } else if command == "begin" || command == "end" {
                    if value == "document" { outline.append((-1, NavigationNode(id: id, title: command == "begin" ? "Begin Document" : "End Document", kind: .boundary, url: file, offset: match.range.location))) }
                } else {
                    let isSource = command == "input" || command == "include" || command == "subfile"
                    let extensions = isSource ? ["tex"] : (command == "includegraphics" ? ["pdf", "png", "jpg", "jpeg", "eps"] : ["csv", "tsv", "dat", "txt"])
                    if let url = resolve(value, from: file, extensions: extensions, graphics: command == "includegraphics") {
                        if isSource {
                            var child = visit(url, ancestry: ancestry.union([identity]))
                            child = reidentify(child, prefix: id)
                            node.children.append(child)
                        } else {
                            node.children.append(NavigationNode(id: id, title: url.lastPathComponent, kind: .resource, url: url))
                        }
                    } else {
                        let dynamic = value.contains("\\") || value.contains("#")
                        node.children.append(NavigationNode(id: id, title: value, kind: .issue, url: file, offset: match.range.location, detail: dynamic ? "Dynamic path, cannot be resolved statically" : "File not found", isMissing: true))
                        result.issues.append("\(file.lastPathComponent): \(dynamic ? "dynamic reference" : "missing reference") \(value)")
                    }
                }
            }
            return node
        }
        func reidentify(_ node: NavigationNode, prefix: String) -> NavigationNode {
            NavigationNode(id: prefix + ":" + node.id, title: node.title, kind: node.kind, url: node.url, offset: node.offset, children: node.children.map { reidentify($0, prefix: prefix) }, detail: node.detail, count: node.count, isMissing: node.isMissing)
        }
        let rootNode = visit(root, ancestry: [])
        if let toc = Self.parseTOC(near: root) {
            outline = Self.mergedOutline(toc, source: outline, sourceTexts: sourceTexts, root: root)
        }
        func subfilesOnly(_ nodes: [NavigationNode]) -> [NavigationNode] {
            nodes.filter { $0.kind == .source && $0.url != root }.map { node in
                var child = node; child.children = subfilesOnly(node.children); return child
            }
        }
        result.subfiles = subfilesOnly(rootNode.children)
        var position = 0
        func hierarchy(parentLevel: Int) -> [NavigationNode] {
            var children: [NavigationNode] = []
            while position < outline.count {
                let item = outline[position]
                if item.level <= parentLevel { break }
                position += 1
                var node = item.node
                if item.level >= 0 { node.children = hierarchy(parentLevel: item.level) }
                children.append(node)
            }
            return children
        }
        // Every group is always listed — Table of Contents, Labels, Figures, Tables — so
        // the structure of the document is visible even where a group is empty.
        result.structure = [
            NavigationNode(id: "contents", title: "Table of Contents", kind: .group, children: hierarchy(parentLevel: -2), count: outline.filter { $0.level >= 0 }.count)
        ]
        result.structure.append(NavigationNode(id: "labels", title: "Labels", kind: .group, children: labels, count: labels.count))
        // Figures and Tables join the list on the same rule; their count just reads zero.
        result.structure.append(NavigationNode(id: "figures", title: "Figures", kind: .group, children: figures, count: figures.count))
        result.structure.append(NavigationNode(id: "tables", title: "Tables", kind: .group, children: tables, count: tables.count))
        result.figures = figures
        result.tables = tables
        let inventoryDirectory = projectDirectory ?? directory
        var seenDirectories = Set<URL>()
        func folder(_ url: URL) -> NavigationNode {
            var node = NavigationNode(id: "folder:\(url.path)", title: url.lastPathComponent, kind: .folder, url: url)
            let resolved = url.resolvingSymlinksInPath()
            guard seenDirectories.insert(resolved).inserted else { return node }
            let contents = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
            for entry in contents.sorted(by: {
                let firstFolder = (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                let secondFolder = (try? $1.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                if firstFolder != secondFolder { return firstFolder }
                return $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            }) {
                // Keep the chosen project path spelling (for example /tmp rather
                // than /private/tmp) consistent with open buffer identities.
                let child = url.appendingPathComponent(entry.lastPathComponent)
                if Task.isCancelled { break }
                guard child.lastPathComponent != "build", Self.isWithin(child, directory: inventoryDirectory) else { continue }
                let isDirectory = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                if isDirectory { node.children.append(folder(child)) }
                else {
                    let tex = child.pathExtension.lowercased() == "tex"
                    if tex { result.texFiles.append(child.standardizedFileURL) }
                    node.children.append(NavigationNode(id: "file:\(child.path)", title: child.lastPathComponent, kind: tex ? .source : .resource, url: child.standardizedFileURL))
                }
            }
            return node
        }
        if let inventory = cache?.inventory(for: inventoryDirectory) {
            result.folders = inventory.folders
            result.texFiles = inventory.texFiles
        } else {
            result.folders = [folder(inventoryDirectory)]
            cache?.storeInventory(directory: inventoryDirectory, folders: result.folders, texFiles: result.texFiles)
        }
        result.labels = labels.map(\.title).sorted()
        // Citation keys, so \cite{...} can complete. Bounded to the project folder and
        // skipped when the folder is somewhere huge like the home directory.
        let home = NSHomeDirectory()
        if inventoryDirectory.path != "/" && inventoryDirectory.path != home,
           let walker = FileManager.default.enumerator(at: inventoryDirectory, includingPropertiesForKeys: nil,
                                                      options: [.skipsHiddenFiles, .skipsPackageDescendants]) {
            var found: [String] = []
            var seenFiles = 0
            for case let url as URL in walker where url.pathExtension.lowercased() == "bib" {
                if Task.isCancelled { break }
                seenFiles += 1
                if seenFiles > 200 { break }
                guard let text = try? cache?.text(at: url) ?? String(contentsOf: url, encoding: .utf8) else { continue }
                for key in cache?.citationKeys(text: text, file: url) ?? Self.citationKeys(in: text) where !found.contains(key) { found.append(key) }
            }
            result.citations = found.sorted()
        }
        result.commands = Array(Set(result.commands)).sorted()
        result.environments = Array(Set(result.environments)).sorted()
        return result
    }
}
