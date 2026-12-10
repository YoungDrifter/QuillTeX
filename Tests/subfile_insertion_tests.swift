import AppKit

@main
struct TeXProjectTests {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("tex-project-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.appendingPathComponent("main.tex")
        let linked = directory.appendingPathComponent("linked.tex")
        let other = directory.appendingPathComponent("other.tex")
        let nestedDirectory = directory.appendingPathComponent("chapters")
        let nested = nestedDirectory.appendingPathComponent("nested.tex")
        try FileManager.default.createDirectory(at: nestedDirectory, withIntermediateDirectories: true)
        try "\\documentclass{article}\n\\begin{document}\n\\end{document}\n".write(to: root, atomically: true, encoding: .utf8)
        try "% !TeX root = main.tex\nLinked\n".write(to: linked, atomically: true, encoding: .utf8)
        try "Other\n".write(to: other, atomically: true, encoding: .utf8)
        try "% !TeX root = ../main.tex\nNested\n".write(to: nested, atomically: true, encoding: .utf8)

        let store = ProjectStore(library: DocumentLibrary(directory: directory.appendingPathComponent("Library")),
                                 maintainsRootDirectives: false)
        store.openProject(root, explicitRoot: true)
        store.index = ProjectIndexer(root: root, overrides: [:]).build()
        defer { store.finishClosing() }
        var checks = 0
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            guard condition() else { fatalError("FAILED: \(message)") }
            checks += 1
        }

        check(store.mainTeXFiles == [root], "Main contains only the compile target")
        check(Set(store.subTeXFiles) == Set([linked, nested]), "Sub is derived from TeX root comments")
        check(store.otherTeXFiles == [other], "Others contains TeX files without the current root comment")
        store.openSource(other)
        let otherDocument = store.activeDocument!
        let surface = EditorSurface(document: otherDocument, store: store)
        store.openSource(root)
        store.openSource(other)
        check(store.texFileRole(for: root) == .main && store.texFileRole(for: linked) == .sub
              && store.texFileRole(for: other) == .other, "editor role labels match the sidebar groups")
        let diskSource = try String(contentsOf: other, encoding: .utf8)
        check(surface.textView.string == "Other\n" && otherDocument.text == diskSource && !otherDocument.isDirty,
              "selecting and revisiting an Others file preserves its first line and saved text")

        let mainText = store.documents.first?.text
        try store.setTeXFile(other, role: .sub)
        check(store.subTeXFiles.contains(other), "moving to Sub adds a root comment immediately")
        check(store.activeDocument?.text.hasPrefix("% !TeX root = main.tex\n") == true,
              "the added root comment uses a relative path")
        check(store.documents.first?.text == mainText, "assigning Sub leaves the main source unchanged")
        try store.setTeXFile(other, role: .other)
        check(store.otherTeXFiles.contains(other), "moving to Others removes the root relationship")
        check(ProjectIndexer.rootDirective(in: store.activeDocument!.text) == nil,
              "moving to Others removes the root comment from the buffer")

        let crlf = "\u{FEFF}% !TeX root = main.tex\r\nBody\r\n"
        check(ProjectStore.removingRootDirectives(from: crlf) == "\u{FEFF}Body\r\n",
              "comment removal preserves BOM and CRLF content")
        let literal = "\\begin{verbatim}\n% !TeX root = fake.tex\n\\end{verbatim}\n"
        check(ProjectStore.removingRootDirectives(from: literal) == literal,
              "root-looking text in a verbatim block is left alone")

        store.sidebarMode = .tex
        check(store.texProjectEnabled && store.sidebarMode == .tex,
              "TeX Project is native and keeps its sidebar mode")

        let standalone = directory.appendingPathComponent("standalone.tex")
        try "Standalone\n".write(to: standalone, atomically: true, encoding: .utf8)
        let plainStore = ProjectStore(library: store.library, maintainsRootDirectives: false)
        plainStore.openProject(root, explicitRoot: true)
        plainStore.openSource(standalone)
        check(plainStore.root == root && plainStore.activeDocument?.url == standalone,
              "native project keeps the main file while editing an unlinked source")
        plainStore.openProject(linked)
        check(plainStore.root == root && plainStore.activeDocument?.url == linked,
              "native project resolves a root directive to its declared target")
        plainStore.finishClosing()

        let projectLibrary = DocumentLibrary(directory: directory.appendingPathComponent("ProjectLibrary"),
            bundledTemplatesDirectory: URL(fileURLWithPath: "QuillTeX/Project/bundled_templates"))
        let catalog = DocumentCatalog(directory: projectLibrary.directory)
        let switching = ProjectStore(library: projectLibrary, catalog: catalog, maintainsRootDirectives: false)
        switching.errorAlertHandler = { title, message in fatalError("\(title): \(message)") }
        let outputDirectory = BuildSettings.shared.outputDirectory
        BuildSettings.shared.outputDirectory = "."
        defer { BuildSettings.shared.outputDirectory = outputDirectory }
        let alternateSource = "% !TeX root = ../main.tex\n\\section{Alternate}\n\\input{alternate-child}\n"
        let alternate = nestedDirectory.appendingPathComponent("alternate.tex")
        let alternateChild = nestedDirectory.appendingPathComponent("alternate-child.tex")
        let alternatePDF = alternate.deletingPathExtension().appendingPathExtension("pdf")
        try alternateSource.write(to: alternate, atomically: true, encoding: .utf8)
        try "Included child\n".write(to: alternateChild, atomically: true, encoding: .utf8)
        try Data("alternate preview".utf8).write(to: alternatePDF)
        switching.requestOpenProject(root)
        switching.projectNamePrompt?.completion("Project title")
        switching.projectNamePrompt = nil
        let project = catalog.entry(forMainFile: root)!
        catalog.setStarred(project.id, true)
        let tabID = switching.activeTabID
        let draft = switching.activeDocument!
        draft.text += "\nUnsaved original"
        let originalPDF = root.deletingPathExtension().appendingPathExtension("pdf")
        try Data("original preview".utf8).write(to: originalPDF)
        switching.build.adoptExistingPDF(originalPDF)

        let changed = try switching.setTeXFile(alternate, role: .main)
        check(changed && switching.directory?.path == directory.path && switching.activeTabID == tabID,
              "switching to a nested Main keeps the folder and tab identity")
        check(switching.documents.first?.url == alternate && switching.documents.contains { $0 === draft && $0.isDirty },
              "both main buffers stay open and unsaved edits survive")
        check(switching.expectedPDF == alternatePDF && switching.build.pdfURL == alternatePDF,
              "the compile output and preview both point to the selected main's PDF")
        let deadline = Date().addingTimeInterval(2)
        while switching.index.structure.isEmpty, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        check(switching.index.structure.first?.children.contains { $0.title == "Alternate" } == true
              && switching.subTeXFiles == [alternateChild],
              "Structure and Sub follow the new main's include graph")
        check(switching.texFileRole(for: alternateChild) == .sub && switching.texFileRole(for: root) == .other,
              "editor role labels follow the selected main and its include graph")
        check(switching.texFileRoleChangeRestriction(for: alternate, to: .sub) != nil,
              "the main file can change role after a replacement is chosen")
        do {
            try switching.setTeXFile(alternateChild, role: .other)
            fatalError("an included file was moved to Others")
        } catch {
            check(switching.texFileRole(for: alternateChild) == .sub
                  && switching.activeDocument?.text == alternateSource,
                  "an included file remains Sub until the include command is removed")
        }
        check(switching.index.folders.first?.url?.path == directory.path && switching.otherTeXFiles.contains(root),
              "the file tree and other candidates still span the full project folder")
        let saved = catalog.entry(id: project.id)!
        check(catalog.entries.count == 1 && saved.displayName == "Project title" && saved.starred,
              "the existing library item retains its title and star")
        check(projectLibrary.recents.map(\.url) == [alternate],
              "the existing recent project follows the new main")
        check(LibraryPDFLocator.pdfURL(for: saved, outputDirectory: ".") == alternatePDF,
              "the thumbnail resolves the current main's PDF")
        let reloaded = DocumentCatalog(directory: projectLibrary.directory)
        let reopened = ProjectStore(library: projectLibrary, catalog: reloaded, maintainsRootDirectives: false)
        reopened.openLibraryEntry(reloaded.entry(id: project.id)!)
        check(reopened.root == alternate && reopened.directory?.path == directory.path,
              "reopening the project restores the chosen main and original folder")
        check(reopened.documents.contains { $0.url == root && $0.text == draft.text && $0.isDirty },
              "the previous main's draft remains recoverable after reopening")
        reopened.requestOpenProject(root)
        check(reopened.root == root && reloaded.entries.first?.id == project.id && reloaded.entries.count == 1,
              "directly opening a TeX file selects it in the existing folder project")
        let inventoryDeadline = Date().addingTimeInterval(2)
        while reopened.index.folders.isEmpty, Date() < inventoryDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        check(!reopened.index.folders.isEmpty, "the existing folder inventory is indexed before adding another file")
        let draggedFile = directory.appendingPathComponent("dragged.tex")
        try "Subfile body\n".write(to: draggedFile, atomically: true, encoding: .utf8)
        try reopened.insertSubfile(draggedFile, at: reopened.subfileInsertionEnd)
        let inclusionDeadline = Date().addingTimeInterval(2)
        while !reopened.indexedSourceURLs.contains(draggedFile), Date() < inclusionDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        check(reopened.subTeXFiles.contains(draggedFile) && reopened.texFileRole(for: draggedFile) == .sub
              && !reopened.otherTeXFiles.contains(draggedFile),
              "inserting an unopened file puts it in Sub even before the cached folder inventory refreshes")
        reopened.finishClosing()

        print("PASS: \(checks) TeX-project assertions")
    }
}
