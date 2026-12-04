import AppKit
import Foundation

@main
struct EditorBehaviorTests {
    @MainActor static func main() throws {
        _ = NSApplication.shared
        // Tests must not inherit completion toggle state from an earlier run.
        for id in ["automatic", "pairs", "environmentEnd"] {
            UserDefaults.standard.removeObject(forKey: "plugins.completion.\(id)")
        }
        let previousMainFileSetting = BuildSettings.shared.requireMainFile
        BuildSettings.shared.requireMainFile = false
        defer { BuildSettings.shared.requireMainFile = previousMainFileSetting }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("QuillTeX-editor-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.appendingPathComponent("main.tex")
        let child = directory.appendingPathComponent("中文 空格.tex")
        let initial = "\\documentclass{article}\r\n\\begin{document}\r\nOriginal\r\n\\end{document}\r\n"
        try initial.write(to: root, atomically: true, encoding: .utf8)
        try "% !TeX root = main.tex\n\\section{Child}\n".write(to: child, atomically: true, encoding: .utf8)
        var checks = 0
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            guard condition() else { fatalError("FAILED: \(message)") }; checks += 1
        }
        let store = ProjectStore(library: DocumentLibrary(directory: directory.appendingPathComponent("Library"), bundledTemplatesDirectory: URL(fileURLWithPath: "QuillTeX/Project/bundled_templates")), maintainsRootDirectives: false)
        store.openProject(child, explicitRoot: true)
        check(store.root == child && store.activeDocument?.url == child, "explicit open uses the selected file despite its root directive")
        check(store.documents.count == 1, "explicit open does not substitute neighboring main.tex")
        check(store.expectedPDF?.lastPathComponent == "中文 空格.pdf", "explicit main determines the PDF name")
        let standalone = directory.appendingPathComponent("standalone.tex")
        try "Just text\n".write(to: standalone, atomically: true, encoding: .utf8)
        store.openProject(standalone, explicitRoot: true)
        check(store.root == standalone, "explicit open requires no documentclass or main-file chooser")
        store.openProject(child)
        check(store.root == root, "root directive resolves main")
        check(store.documents.count == 2 && store.documents.first?.url == root, "root tab pinned first")
        check(store.activeDocument?.url == child, "standalone child open activates the child")
        let switching = ProjectStore(library: store.library, maintainsRootDirectives: false)
        switching.openProject(standalone)
        check(switching.root == standalone, "no directive never substitutes a neighboring main.tex")
        BuildSettings.shared.requireMainFile = true
        switching.openProject(standalone)
        check(switching.root == standalone, "legacy opening preference cannot block arbitrary tex files")
        let nested = directory.appendingPathComponent("root-switch", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let nestedMain = nested.appendingPathComponent("chapter.tex")
        try "Chapter only".write(to: nestedMain, atomically: true, encoding: .utf8)
        let oldMain = switching.activeDocument!
        oldMain.text += "unsaved"
        oldMain.selection = NSRange(location: 3, length: 0)
        switching.openSource(nestedMain)
        let promoted = switching.activeDocument!
        promoted.text += "buffer"
        do { try switching.selectMainFile(nestedMain); fatalError("main file changed") }
        catch { check(switching.root == standalone, "main-file selection stays fixed after opening a workspace") }
        check(switching.documents.first === oldMain && switching.documents.count == 2, "a rejected main change preserves tab order")
        check(oldMain.isDirty && oldMain.selection.location == 3 && promoted.text == "Chapter onlybuffer", "a rejected main change preserves both edited buffers")
        check(switching.expectedPDF?.lastPathComponent == standalone.deletingPathExtension().lastPathComponent + ".pdf", "a rejected main change preserves the compile target")
        promoted.savedText = promoted.text
        switching.close(promoted)
        check(switching.documents.count == 1, "ordinary subfiles remain closable")
        let missing = directory.appendingPathComponent("missing-root.tex")
        try "% !TeX root = absent.tex\nChild".write(to: missing, atomically: true, encoding: .utf8)
        let missingResolution = try ProjectStore.resolveMainFile(missing)
        check(missingResolution.url == missing && missingResolution.warning != nil, "missing directive falls back to the opened file with a warning")
        let loop = directory.appendingPathComponent("loop.tex")
        let loopChild = directory.appendingPathComponent("loop-child.tex")
        try "% !TeX root = loop-child.tex".write(to: loop, atomically: true, encoding: .utf8)
        try "% !TeX root = loop.tex".write(to: loopChild, atomically: true, encoding: .utf8)
        let loopResolution = try ProjectStore.resolveMainFile(loop)
        check(loopResolution.url == loop && loopResolution.warning != nil, "directive cycle safely falls back")
        try "% !TeX root = chapter.tex".write(to: nestedMain, atomically: true, encoding: .utf8)
        let selfResolution = try ProjectStore.resolveMainFile(nestedMain)
        check(selfResolution.url == nestedMain && selfResolution.warning == nil, "self root is valid")
        let nestedChild = nested.appendingPathComponent("child.tex")
        try "% !TeX root = ../main.tex".write(to: nestedChild, atomically: true, encoding: .utf8)
        let relativeResolution = try ProjectStore.resolveMainFile(nestedChild)
        check(relativeResolution.url == root, "nested relative directive resolves against child directory")
        let beforeFailure = switching.root
        do { try switching.selectMainFile(directory.appendingPathComponent("absent.tex")); fatalError("missing main accepted") } catch {}
        check(switching.root == beforeFailure && switching.documents.first === oldMain, "failed main switch leaves the project and buffers intact")
        let dummyPDF = directory.appendingPathComponent("old.pdf")
        try Data("old preview".utf8).write(to: dummyPDF)
        switching.build.adoptExistingPDF(dummyPDF)
        do { try switching.selectMainFile(nestedMain); fatalError("main file changed") } catch {}
        check(switching.build.pdfURL == dummyPDF, "a rejected main change preserves the existing preview")
        BuildSettings.shared.requireMainFile = false
        store.openSource(root)
        let doc = store.activeDocument!
        let surface = EditorSurface(document: doc, store: store)
        doc.editorSurface = surface
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = surface
        window.makeFirstResponder(surface.textView)
        let originalRange = (initial as NSString).range(of: "Original")
        surface.textView.setSelectedRange(originalRange)
        var editNotifications = 0
        let editObservation = store.objectWillChange.sink { editNotifications += 1 }
        surface.textView.insertText("中文 😀", replacementRange: originalRange)
        editObservation.cancel()
        check(editNotifications >= 1, "one native edit publishes a project change")
        editObservation.cancel()
        check(doc.text.contains("中文 😀"), "native insertion updates model")
        check(doc.isDirty, "native edit marks document dirty")
        check(surface.textView.undoManager === doc.undoManager, "editor and document share the menu undo manager")
        let edited = doc.text
        BuildSettings.shared.requireMainFile = true
        store.navigate(NavigationNode(id: "child", title: child.lastPathComponent, kind: .source, url: child))
        check(store.root == root && store.activeDocument?.url == child, "main-file restriction still allows sidebar child editing without changing the root")
        BuildSettings.shared.requireMainFile = false
        let separateDocument = store.activeDocument!
        let separateSurface = EditorSurface(document: separateDocument, store: store)
        separateDocument.editorSurface = separateSurface
        let childOriginal = separateDocument.text
        separateSurface.textView.insertText("independent", replacementRange: NSRange(location: 0, length: 0))
        check(surface.textView.undoManager !== separateSurface.textView.undoManager, "each document owns an independent undo stack")
        store.openSource(root)
        check(store.activeDocument === doc, "tab switches reuse document")
        check(doc.editorSurface === surface, "tab switches retain native text storage and undo manager")
        surface.textView.undoManager?.undo()
        check(doc.text == initial, "undo after tab switch restores source")
        check(separateDocument.text.hasPrefix("independent"), "root undo does not undo child edits")
        separateSurface.textView.undoManager?.undo()
        check(separateDocument.text == childOriginal, "child undo restores its own source")
        surface.textView.undoManager?.redo()
        check(doc.text == edited, "redo after tab switch")
        surface.textView.setSelectedRange(NSRange(location: (doc.text as NSString).length, length: 0))
        surface.textView.insertText("\n", replacementRange: NSRange(location: NSNotFound, length: 0))
        check(doc.text.hasSuffix("\r\n\r\n"), "Return preserves CRLF")
        let beforeComposition = surface.textView.string
        surface.textView.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        check(surface.textView.hasMarkedText(), "NSTextView retains marked composition")
        surface.textView.insertText("中", replacementRange: NSRange(location: NSNotFound, length: 0))
        check(!surface.textView.hasMarkedText(), "composition commits normally")
        check(doc.text == beforeComposition + "中", "composition replaces marked candidate without duplicating text")
        // The ruler marks the line holding the insertion point.
        surface.layoutSubtreeIfNeeded()
        let rulerText = surface.textView.string as NSString
        func lineStart(_ line: Int) -> Int {
            var position = 0
            for _ in 1..<line { position = NSMaxRange(rulerText.lineRange(for: NSRange(location: position, length: 0))) }
            return position
        }
        surface.textView.setSelectedRange(NSRange(location: lineStart(3), length: 0))
        check((surface.verticalRulerView as? LineNumberRuler)?.currentLine == 3, "ruler marks the caret's line")
        // Mid-line offsets must not be rounded up to the next line.
        surface.textView.setSelectedRange(NSRange(location: lineStart(3) + 3, length: 0))
        check((surface.verticalRulerView as? LineNumberRuler)?.currentLine == 3, "mid-line caret keeps its own line")
        surface.textView.setSelectedRange(NSRange(location: lineStart(4) + 1, length: 0))
        check((surface.verticalRulerView as? LineNumberRuler)?.currentLine == 4, "ruler follows the caret down")
        surface.textView.setSelectedRange(NSRange(location: lineStart(1), length: 0))
        check((surface.verticalRulerView as? LineNumberRuler)?.currentLine == 1, "ruler follows the caret up")
        check(surface.lineNumber(atCharacter: lineStart(3)) == 3, "caret offset resolves to its line number")
        check(surface.lineNumber(atCharacter: lineStart(3) + 3) == 3, "mid-line offset resolves to its own line")
        var indexedText = "one\r\n中文😀\nlast\r" as NSString
        var lineCache = SourceLineIndex()
        lineCache.reset(indexedText)
        var seed: UInt64 = 12345
        func nextRandom(_ limit: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1
            return Int((seed >> 32) % UInt64(max(1, limit)))
        }
        let replacements = ["x", "\n", "\r", "\r\n", "中文😀", "", "\u{2028}", "\u{2029}", "  "]
        for _ in 0..<300 {
            let start = nextRandom(indexedText.length + 1)
            let removed = nextRandom(min(5, indexedText.length - start) + 1)
            let replacement = replacements[nextRandom(replacements.count)]
            let changed = NSMutableString(string: indexedText)
            changed.replaceCharacters(in: NSRange(location: start, length: removed), with: replacement)
            indexedText = changed.copy() as! NSString
            lineCache.update(indexedText, editedRange: NSRange(location: start, length: replacement.utf16.count),
                             delta: replacement.utf16.count - removed)
            let sourceText = indexedText as String
            check((0...indexedText.length).allSatisfy {
                lineCache.lineNumber(at: $0) == EditorSurface.lineNumber(atCharacter: $0, in: sourceText)
            }, "incremental line numbers match Foundation after Unicode and newline edits")
        }
        let newlineView = SourceTextView()
        newlineView.string = "  first\r\n"; newlineView.setSelectedRange(NSRange(location: 7, length: 0))
        newlineView.insertNewline(nil)
        check(newlineView.string == "  first\r\n  \r\n" && newlineView.selectedRange().location == 11,
              "Return carries indentation and preserves CRLF")
        // Output defaults to the main file's own folder, and a relative value nests.
        check(store.buildOutputDirectory.standardizedFileURL == directory.standardizedFileURL, "output defaults to the project folder")
        check(store.expectedPDF?.lastPathComponent == "main.pdf", "expected PDF sits next to the main file")
        let previousOutput = BuildSettings.shared.outputDirectory
        BuildSettings.shared.outputDirectory = "out"
        check(store.buildOutputDirectory.standardizedFileURL == directory.appendingPathComponent("out").standardizedFileURL, "relative output nests inside the project")
        BuildSettings.shared.outputDirectory = "/tmp/quilltex-absolute-out"
        check(store.buildOutputDirectory.path == "/tmp/quilltex-absolute-out", "absolute output is used as is")
        BuildSettings.shared.outputDirectory = previousOutput
        // MARK: LaTeX scanning

        let sample = """
        \\section{引言} % 注释里的 \\% 不是注释
        \\begin{equation}
          E = mc^2 \\label{eq:emc}
        \\end{equation}
        \\ref{eq:emc} 与 \\cite{knuth84}
        \\begin{verbatim}
          \\section{不是代码} % 也不是注释
        \\end{verbatim}
        \\verb|%| 和一个孤立的 } 括号
        """
        let spans = LaTeXHighlighter.spans(in: sample)
        let ns = sample as NSString
        func token(at needle: String, occurrence: Int = 0) -> LaTeXHighlighter.Token? {
            var seen = 0
            for span in spans where ns.substring(with: span.range) == needle {
                if seen == occurrence { return span.token }
                seen += 1
            }
            return nil
        }
        check(token(at: "\\section") == .command, "a command is a command")
        check(token(at: "equation", occurrence: 0) == .environment, "environment names are recognised")
        check(token(at: "eq:emc", occurrence: 0) == .key, "label arguments are keys")
        check(token(at: "eq:emc", occurrence: 1) == .key, "reference arguments are keys")
        check(token(at: "knuth84") == .key, "citation keys are keys")
        check(spans.contains { $0.token == .comment && ns.substring(with: $0.range).contains("注释里的") },
              "a comment runs to the end of the line")
        check(!spans.contains { $0.token == .comment && ns.substring(with: $0.range).hasPrefix("% 不是注释") },
              "an escaped percent does not start a comment")
        check(spans.contains { $0.token == .verbatim && ns.substring(with: $0.range).contains("不是代码") },
              "verbatim bodies are literal, comments and commands included")
        check(spans.contains { $0.token == .verbatim && ns.substring(with: $0.range).contains("%") },
              "\\verb switches to a literal run")
        check(spans.contains { $0.token == .unmatchedBrace }, "a closing brace with nothing open is flagged")
        check(spans.contains { $0.token == .mathBody && ns.substring(with: $0.range).contains("E = mc^2") },
              "an equation body is mathematics")

        // MARK: Completion

        func suggestion(_ text: String) -> LaTeXCompletion.Suggestion? {
            LaTeXCompletion.suggestion(in: text, at: (text as NSString).length)
        }
        check(suggestion("\\sec")?.context == .command, "a backslash starts a command")
        check(suggestion("\\begin{it")?.context == .environment, "\\begin{ completes environments")
        check(suggestion("\\ref{fi")?.context == .label, "\\ref{ completes labels")
        check(suggestion("\\cite[p. 3]{kn")?.context == .citation, "\\cite with an optional argument completes keys")
        check(suggestion("plain words") == nil, "ordinary prose is left alone")
        check(suggestion("\\ref{eq:wave_function-1")?.prefix == "eq:wave_function-1", "label punctuation stays inside the argument")
        check(suggestion("\\cite{first, second:key_2")?.prefix == "second:key_2", "multi-key completion replaces only the current key")
        check(suggestion("\\cite[see][p. 3]{kn")?.context == .citation, "citation completion skips both optional notes")
        check(suggestion("\\cref*{eq:wa")?.context == .label, "starred reference commands complete keys")
        check(suggestion("\\end{al")?.context == .endEnvironment, "closing environments are distinct from opening environments")
        check(suggestion("% \\frac") == nil, "comments do not offer completion")
        check(suggestion("% \\cite{") == nil, "empty arguments inside comments do not offer completion")
        check(suggestion("\\begin{verbatim}\n\\frac") == nil, "unfinished verbatim environments suppress completion")
        check(suggestion("\\begin{verbatim}\n\\ref{") == nil, "empty arguments in a literal environment do not offer completion")
        check(suggestion("\\begin{verbatim*}\n\\frac") == nil, "starred literal environments suppress completion")
        check(suggestion("\\verb|\\frac") == nil, "inline literal text suppresses completion")
        check(suggestion("\\\\sec") == nil, "a line break does not start a command completion")
        check(suggestion("\\verb|%| \\sec")?.context == .command, "completion resumes after a closed inline literal")
        check(suggestion("\\% \\sec")?.context == .command, "escaped percent leaves subsequent commands active")
        let commandSuggestion = suggestion("\\fra")!
        check(LaTeXCompletion.candidates(for: commandSuggestion, labels: [], citations: []).first == "\\frac",
              "prefix matches come first")
        let labelSuggestion = suggestion("\\ref{wa")!
        check(LaTeXCompletion.candidates(for: labelSuggestion, labels: ["wave_function", "gronwall"], citations: []).first == "wave_function",
              "labels come from the project")
        let environmentSuggestion = suggestion("\\begin{ite")!
        let expansion = LaTeXCompletion.insertion(for: "itemize", suggestion: environmentSuggestion, in: "\\begin{ite")
        check(expansion.text == "itemize}", "an environment name completes without inserting its ending")
        check(LaTeXCompletion.candidates(for: suggestion("\\my")!, labels: [], citations: [],
              projectCommands: ["\\myNorm", "\\myNorm"]).filter { $0 == "\\myNorm" }.count == 1,
              "project macros join completion without duplicate rows")
        check(LaTeXCompletion.candidates(for: suggestion("\\begin{my")!, labels: [], citations: [],
              projectEnvironments: ["mytheorem"]).contains("mytheorem"), "project environments join completion")
        let closedEnvironmentSource = "\\begin{ite}"
        let closedEnvironmentSuggestion = LaTeXCompletion.suggestion(in: closedEnvironmentSource, at: 10)!
        let closedEnvironmentInsertion = LaTeXCompletion.insertion(for: "itemize", suggestion: closedEnvironmentSuggestion, in: closedEnvironmentSource)
        let environmentResult = NSMutableString(string: closedEnvironmentSource)
        environmentResult.replaceCharacters(in: closedEnvironmentInsertion.range, with: closedEnvironmentInsertion.text)
        check(environmentResult as String == "\\begin{itemize}", "an existing closing brace is consumed exactly once")
        let endSource = "\\end{ali}"
        let endInsertion = LaTeXCompletion.insertion(for: "align", suggestion: LaTeXCompletion.suggestion(in: endSource, at: 8)!, in: endSource)
        check(endInsertion.text == "align}" && endInsertion.placeholders.isEmpty, "end completion never inserts an extra end block")
        let existingPair = "\\begin{ite}\nbody\n\\end{itemize}"
        let pairedInsertion = LaTeXCompletion.insertion(for: "itemize", suggestion: LaTeXCompletion.suggestion(in: existingPair, at: 10)!, in: existingPair)
        check(pairedInsertion.text == "itemize}", "completing an existing environment preserves its closing pair")
        let midKey = "\\ref{eq:wave_function}"
        let midSuggestion = LaTeXCompletion.suggestion(in: midKey, at: 10)!
        check((midKey as NSString).substring(with: midSuggestion.range) == "eq:wave_function", "mid-key completion replaces the remaining key instead of duplicating it")
        let fraction = LaTeXCompletion.insertion(for: "\\frac", suggestion: suggestion("\\fra")!, in: "\\fra")
        check(fraction.text == "\\frac{}{}" && fraction.placeholders == [NSRange(location: 6, length: 0), NSRange(location: 8, length: 0)], "fraction snippets have two empty argument ranges")
        let existingArguments = "\\fra{a}{b}"
        check(LaTeXCompletion.insertion(for: "\\frac", suggestion: LaTeXCompletion.suggestion(in: existingArguments, at: 4)!, in: existingArguments).text == "\\frac{a}{b}",
              "command completion preserves existing arguments")

        let reused = LaTeXCompletion.insertion(for: "\\frac", suggestion: LaTeXCompletion.suggestion(in: existingArguments, at: 4)!, in: existingArguments)
        check(reused.placeholders == [NSRange(location: 6, length: 1), NSRange(location: 9, length: 1)], "existing arguments remain editable snippet stops")
        let customSource = "\\myNo{v}"
        let customInsertion = LaTeXCompletion.insertion(for: "\\myNorm", suggestion: LaTeXCompletion.suggestion(in: customSource, at: 5)!, in: customSource)
        check(customInsertion.text == "\\myNorm{v}" && customInsertion.placeholders == [NSRange(location: 8, length: 1)], "custom commands also enter their existing argument instead of stopping before the brace")
        let partialArguments = "\\fra{a}"
        let partialExpansion = LaTeXCompletion.insertion(for: "\\frac", suggestion: LaTeXCompletion.suggestion(in: partialArguments, at: 4)!, in: partialArguments)
        check(partialExpansion.text == "\\frac{a}{}", "missing arguments are appended after existing ones")
        let unclosedSource = "\\fra{a\nnext line"
        let unclosedInsertion = LaTeXCompletion.insertion(for: "\\frac", suggestion: LaTeXCompletion.suggestion(in: unclosedSource, at: 4)!, in: unclosedSource)
        check(unclosedInsertion.text == "\\frac{a}{}" && unclosedInsertion.range.length == 6, "an unfinished argument is repaired without consuming the next line")
        let beginCommand = LaTeXCompletion.insertion(for: "\\begin", suggestion: suggestion("\\beg")!, in: "\\beg")
        check(beginCommand.text == "\\begin{}" && beginCommand.placeholders.first?.location == 7, "begin command parks the caret between braces")
        let refExpansion = LaTeXCompletion.insertion(for: "eq:one", suggestion: suggestion("\\ref{eq")!, in: "\\ref{eq")
        check(refExpansion.text == "eq:one}", "key completion repairs a missing closing brace")
        let nestedCompletion = "\\begin{document}\n\\begin{mytheorem}\n\\begin{proof}\n\\end{"
        let nestedEnd = suggestion(nestedCompletion)!
        check(LaTeXCompletion.candidates(for: nestedEnd, labels: [], citations: []).prefix(3) == ["proof", "mytheorem", "document"], "end candidates follow the unmatched environment stack, including custom names")
        let closedNested = "\\begin{document}\n\\begin{proof}\n\\end{proof}\n\\end{"
        check(LaTeXCompletion.candidates(for: suggestion(closedNested)!, labels: [], citations: []).first == "document", "closed environments are popped from the context")
        let ignoredBegins = "% \\begin{fake}\n\\verb|\\begin{literal}|\n\\begin{real}\n\\end{"
        check(LaTeXCompletion.candidates(for: suggestion(ignoredBegins)!, labels: [], citations: []).first == "real", "comments and literal text cannot capture end completion")
        let endCommandSource = "\\begin{proof}\n\\en"
        check(LaTeXCompletion.insertion(for: "\\end", suggestion: suggestion(endCommandSource)!, in: endCommandSource).text == "\\end{proof}", "end command completion fills the nearest open name")
        let innerSame = "\\begin{itemize}\n  \\begin{ite}\n\\end{itemize}"
        let innerOffset = (innerSame as NSString).range(of: "ite}").location + 3
        let innerExpansion = LaTeXCompletion.insertion(for: "itemize", suggestion: LaTeXCompletion.suggestion(in: innerSame, at: innerOffset)!, in: innerSame)
        check(innerExpansion.text == "itemize}", "an existing closer can finish the current nested environment")
        let futureNested = "\\begin{ite}\n\\begin{itemize}\n\\end{itemize}"
        let futureExpansion = LaTeXCompletion.insertion(for: "itemize", suggestion: LaTeXCompletion.suggestion(in: futureNested, at: 10)!, in: futureNested)
        check(futureExpansion.text == "itemize}", "the name stage leaves later nested blocks unchanged")
        let pairView = SourceTextView()
        pairView.isRichText = false; pairView.allowsUndo = true
        pairView.documentUndoManager.groupsByEvent = false
        func typeIntoPair(_ text: String) {
            pairView.documentUndoManager.beginUndoGrouping()
            pairView.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            pairView.documentUndoManager.endUndoGrouping()
        }
        pairView.string = ""; typeIntoPair("{")
        check(pairView.string == "{" && pairView.selectedRange().location == 1, "typing an opener only writes the opener")
        check(LaTeXCompletion.delimiterHint(in: pairView.string, at: 1)?.text == "{}", "a closing delimiter is proposed without changing source")
        pairView.documentUndoManager.beginUndoGrouping()
        check(pairView.acceptInlineHint(), "Tab accepts the proposed delimiter")
        pairView.documentUndoManager.endUndoGrouping()
        check(pairView.string == "{}" && pairView.selectedRange().location == 1, "accepted delimiter leaves the caret inside")
        pairView.documentUndoManager.beginUndoGrouping()
        pairView.deleteBackward(nil)
        pairView.documentUndoManager.endUndoGrouping()
        check(pairView.string.isEmpty, "backspace removes an empty automatic pair together")
        typeIntoPair("{")
        _ = pairView.acceptInlineHint()
        typeIntoPair("中文😀"); typeIntoPair("}")
        check(pairView.string == "{中文😀}" && pairView.selectedRange().location == 6, "typing an existing closer advances past it without duplicating Unicode text")
        pairView.string = "selected"; pairView.setSelectedRange(NSRange(location: 0, length: 8))
        typeIntoPair("(")
        check(pairView.string == "(" && pairView.selectedRange() == NSRange(location: 1, length: 0), "typing an opener replaces selection without inserting a closer")
        pairView.string = "\\begin{proof}"; pairView.setSelectedRange(NSRange(location: 12, length: 0))
        pairView.documentUndoManager.removeAllActions(); typeIntoPair("}")
        check(pairView.string == "\\begin{proof}", "finishing begin does not automatically insert end")
        pairView.documentUndoManager.beginUndoGrouping()
        check(pairView.acceptInlineHint(), "Tab accepts the environment closing hint")
        pairView.documentUndoManager.endUndoGrouping()
        check(pairView.string == "\\begin{proof}\n  \n\\end{proof}" && pairView.selectedRange().location == 16, "manually finishing begin creates end and parks the caret in the body")
        pairView.documentUndoManager.undo()
        check(pairView.string == "\\begin{proof}", "the automatic closing environment is a single undoable edit")
        check(LaTeXCompletion.typingInsertion("{", range: NSRange(location: 3, length: 0), in: "% x") == nil, "pair insertion leaves comments untouched")
        let literalPair = "\\begin{verbatim}\n"
        check(LaTeXCompletion.typingInsertion("(", range: NSRange(location: literalPair.utf16.count, length: 0), in: literalPair) == nil, "pair insertion leaves literal environments untouched")
        pairView.string = ""; pairView.setSelectedRange(NSRange(location: 0, length: 0)); typeIntoPair("\\ref{eq}")
        check(pairView.string == "\\ref{eq}", "pasted source bypasses single-key pairing")
        pairView.string = "\\"; pairView.setSelectedRange(NSRange(location: 1, length: 0))
        typeIntoPair("["); _ = pairView.acceptInlineHint(); typeIntoPair("x"); typeIntoPair("\\"); typeIntoPair("]")
        check(pairView.string == "\\[x\\]" && pairView.selectedRange().location == 5, "display-math delimiter pairs can be typed through without duplicate slashes")
        pairView.string = "\\left"; pairView.setSelectedRange(NSRange(location: 5, length: 0))
        typeIntoPair("("); _ = pairView.acceptInlineHint(); typeIntoPair("x"); typeIntoPair(")")
        check(pairView.string == "\\left(x\\right)" && pairView.selectedRange().location == 14, "left delimiters get a matching right command and can be typed through")
        pairView.string = ""; pairView.setSelectedRange(NSRange(location: 0, length: 0))
        pairView.documentUndoManager.beginUndoGrouping()
        pairView.setMarkedText("{", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        check(pairView.string == "{" && pairView.hasMarkedText(), "input-method composition bypasses pair insertion")
        pairView.unmarkText()
        pairView.documentUndoManager.endUndoGrouping()
        let crlfBegin = "\\begin{document}\r\n  \\begin{proof}"
        let crlfCaret = crlfBegin.utf16.count - 1
        let crlfEnd = LaTeXCompletion.typingInsertion("}", range: NSRange(location: crlfCaret, length: 0), in: crlfBegin)
        check(crlfEnd?.text == "}\r\n    \r\n  \\end{proof}", "automatic environments preserve CRLF and current indentation")


        // Independent stages each form one undoable edit.
        let staged = SourceTextView()
        staged.isRichText = false; staged.allowsUndo = true
        staged.documentUndoManager.groupsByEvent = false
        staged.string = "\\begi"; staged.setSelectedRange(NSRange(location: 5, length: 0))
        check(staged.insert(candidate: "\\begin", in: NSRange(location: 0, length: 5), context: .command), "begin stage accepts")
        check(staged.string == "\\begin{}" && staged.selectedRange().location == 7, "begin stage selects environment argument")
        staged.documentUndoManager.beginUndoGrouping()
        staged.insertText("the", replacementRange: staged.selectedRange())
        staged.documentUndoManager.endUndoGrouping()
        let theSuggestion = LaTeXCompletion.suggestion(in: staged.string, at: staged.selectedRange().location)!
        check(LaTeXCompletion.candidates(for: theSuggestion, labels: [], citations: []).contains("theorem"), "manual environment prefix offers theorem")
        check(staged.insert(candidate: "theorem", in: theSuggestion.range, context: theSuggestion.context), "environment stage accepts")
        check(staged.string == "\\begin{theorem}" && staged.selectedRange().location == staged.string.utf16.count, "environment stage ends after closing brace")
        staged.documentUndoManager.beginUndoGrouping()
        check(staged.acceptInlineHint(), "end stage accepts separately")
        staged.documentUndoManager.endUndoGrouping()
        check(staged.string == "\\begin{theorem}\n  \n\\end{theorem}", "end stage creates body and matching end")
        staged.documentUndoManager.undo()
        check(staged.string == "\\begin{theorem}", "undo end retains completed begin")
        let classes = suggestion("\\documentclass{ct")!
        check(classes.context == .documentClass && LaTeXCompletion.candidates(for: classes, labels: [], citations: []).contains("ctexart"), "document classes use their own pool")
        let pathRoot = directory.appendingPathComponent("paths")
        try FileManager.default.createDirectory(at: pathRoot.appendingPathComponent("章节"), withIntermediateDirectories: true)
        try "".write(to: pathRoot.appendingPathComponent("main.tex"), atomically: true, encoding: .utf8)
        try "".write(to: pathRoot.appendingPathComponent("章节/第一 节.tex"), atomically: true, encoding: .utf8)
        try Data().write(to: pathRoot.appendingPathComponent("图.png"))
        try FileManager.default.createSymbolicLink(at: pathRoot.appendingPathComponent("outside.tex"), withDestinationURL: directory.appendingPathComponent("main.tex"))
        let pathValues = CompletionPaths.candidates(root: pathRoot.appendingPathComponent("main.tex"), images: false)
        check(pathValues.contains("章节/第一 节.tex") && !pathValues.contains("图.png") && !pathValues.contains("outside.tex"), "paths include Unicode and exclude wrong types and outside symlinks")
        check(CompletionPaths.candidates(root: pathRoot.appendingPathComponent("main.tex"), images: true) == ["图.png"], "image paths filter independently")
        let pathSuggestion = suggestion("\\input{章节/第")!
        check(pathSuggestion.context == .texPath && LaTeXCompletion.candidates(for: pathSuggestion, labels: [], citations: [], paths: pathValues) == ["章节/第一 节.tex"], "path prefixes preserve nested Unicode directories")
        check(!CompletionOptions(disabledCategories: ["commands"]).allows(.command), "disabled category is excluded")
        // Completion is native now: hints stay available without a plugin switch.
        staged.string = "{"; staged.setSelectedRange(NSRange(location: 1, length: 0))
        check(staged.acceptInlineHint() && staged.string == "{}", "native completion accepts the proposed delimiter")

        check(LaTeXCompletion.delimiterHint(in: "$", at: 1)?.text == "$$", "inline dollar delimiter hint")
        check(LaTeXCompletion.delimiterHint(in: "$$", at: 2)?.text == "$$$$", "display dollar delimiter hint")
        check(LaTeXCompletion.delimiterHint(in: "$x$", at: 3) == nil, "closed inline math does not propose another pair")
        check(LaTeXCompletion.delimiterHint(in: "% $", at: 3) == nil, "dollar hint ignores comments")
        let popup = CompletionPopup()
        let popupWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
                                   styleMask: [.titled], backing: .buffered, defer: false)
        let screenBounds = NSScreen.main!.visibleFrame
        let choices = (0..<40).map { LaTeXCompletion.candidate("theorem" + String($0), suggestion: theSuggestion, source: "\\begin{the}") }
        popup.show(choices, anchor: NSRect(x: screenBounds.maxX - 2, y: screenBounds.minY + 2, width: 1, height: 16), owner: popupWindow)
        check(popup.frame.width <= 440 && popup.frame.height <= 300 && screenBounds.contains(popup.frame), "candidate panel is bounded at screen edge")
        popup.move(39)
        check(popup.selected == "theorem39", "candidate navigation reaches scrolled rows")
        popup.close()
        check(!popup.isVisible, "candidate popup closes immediately")
        popupWindow.orderOut(nil)

        let multilineSource = "  \\begin{abstract}"
        let multilineEdit = LaTeXCompletion.delimiterHint(in: multilineSource, at: multilineSource.utf16.count)!
        let multilinePreview = LaTeXCompletion.delimiterPreview(for: multilineEdit, in: multilineSource, at: multilineSource.utf16.count)
        check(multilinePreview.text == "\n    \n  \\end{abstract}", "environment preview keeps a blank body line and actual line breaks")
        check(!multilinePreview.text.contains("↵"), "environment preview does not display return glyphs")
        let crlfPreview = LaTeXCompletion.delimiterPreview(for: crlfEnd!, in: crlfBegin, at: crlfBegin.utf16.count)
        check(crlfPreview.text == "\n    \n  \\end{proof}", "CRLF environment preview uses the same blank-line layout")

        let multilineView = SourceTextView(frame: NSRect(x: 0, y: 0, width: 520, height: 160))
        multilineView.isRichText = false
        multilineView.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        let multilineParagraph = NSMutableParagraphStyle(); multilineParagraph.lineSpacing = 5
        multilineView.typingAttributes = [.font: multilineView.font!, .paragraphStyle: multilineParagraph]
        multilineView.string = multilineSource + "\n\n\n"
        multilineView.setSelectedRange(NSRange(location: multilineSource.utf16.count, length: 0))
        multilineView.layoutManager!.ensureLayout(for: multilineView.textContainer!)
        let multilineCaret = multilineView.caretRectInView()
        let ghostLines = multilineView.multilineHintLines(multilinePreview, caret: multilineCaret)
        check(ghostLines.last?.text == "  \\end{abstract}" && ghostLines.last!.origin.x < multilineCaret.minX,
              "end preview is drawn at the source line origin after a blank line")
        check(ghostLines.last!.origin.y > multilineCaret.minY + multilineCaret.height,
              "multiline preview leaves the body row blank")
        if let output = ProcessInfo.processInfo.environment["QUILLTEX_NEWLINE_QA"] {
            multilineView.inlinePreview = multilinePreview; multilineView.delimiterHint = multilineEdit
            let bitmap = multilineView.bitmapImageRepForCachingDisplay(in: multilineView.bounds)!
            multilineView.cacheDisplay(in: multilineView.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))
        }
        multilineView.inlinePreview = nil
        multilineView.string = multilineSource + "\nbody\nexisting source"
        multilineView.setSelectedRange(NSRange(location: multilineSource.utf16.count, length: 0))
        let multilineLayout = multilineView.layoutManager!
        multilineLayout.ensureLayout(for: multilineView.textContainer!)
        let nextGlyph = multilineLayout.glyphIndexForCharacter(at: multilineSource.utf16.count + 1)
        let beforeSpacing = multilineLayout.lineFragmentRect(forGlyphAt: nextGlyph, effectiveRange: nil).minY
        let beforeText = multilineView.string
        multilineView.inlinePreview = multilinePreview
        multilineLayout.ensureLayout(for: multilineView.textContainer!)
        let afterSpacing = multilineLayout.lineFragmentRect(forGlyphAt: nextGlyph, effectiveRange: nil).minY
        check(afterSpacing > beforeSpacing + multilineCaret.height, "gray environment preview reserves visual space before following source")
        let visibleGhost = multilineView.multilineHintLines(multilinePreview, caret: multilineView.caretRectInView())
        check(visibleGhost.last?.text == "  \\end{abstract}", "gray end remains visible when following source exists")
        check(multilineView.string == beforeText && !multilineView.documentUndoManager.canUndo, "preview spacing never edits source or undo history")
        if let output = ProcessInfo.processInfo.environment["QUILLTEX_NEWLINE_QA"] {
            let bitmap = multilineView.bitmapImageRepForCachingDisplay(in: multilineView.bounds)!
            multilineView.cacheDisplay(in: multilineView.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: output))
        }
        multilineView.inlinePreview = nil
        multilineLayout.ensureLayout(for: multilineView.textContainer!)
        check(abs(multilineLayout.lineFragmentRect(forGlyphAt: nextGlyph, effectiveRange: nil).minY - beforeSpacing) < 0.1,
              "dismissing the gray hint restores original source layout")

        let snippetView = SourceTextView()
        snippetView.isRichText = false; snippetView.allowsUndo = true; snippetView.string = "\\fra"
        // This command-line test has no normal AppKit event boundaries. Explicit groups
        // avoid a deferred event-group close running during the later layout test.
        snippetView.documentUndoManager.groupsByEvent = false
        func insertSnippetArgument(_ text: String) {
            snippetView.breakUndoCoalescing()
            snippetView.documentUndoManager.beginUndoGrouping()
            snippetView.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            snippetView.documentUndoManager.endUndoGrouping()
            snippetView.breakUndoCoalescing()
        }
        check(snippetView.insert(candidate: "\\frac", in: NSRange(location: 0, length: 4), context: .command), "native completion inserts a fraction snippet")
        check(snippetView.string == "\\frac{}{}" && snippetView.selectedRange().location == 6, "the first snippet argument receives the caret")
        insertSnippetArgument("中文😀")
        check(snippetView.advanceSnippet() && snippetView.selectedRange().location == 12, "Tab tracks UTF-16 edits when moving to the second argument")
        insertSnippetArgument("b")
        check(snippetView.advanceSnippet(backwards: true) && snippetView.selectedRange() == NSRange(location: 6, length: 4), "Shift-Tab selects the previous filled argument")
        check(snippetView.advanceSnippet() && snippetView.selectedRange() == NSRange(location: 12, length: 1), "Tab selects the next filled argument")
        check(snippetView.advanceSnippet() && snippetView.activeSnippetRange == nil && snippetView.selectedRange().location == snippetView.string.utf16.count,
              "Tab after the last argument leaves the snippet at its end")
        let originalSnippet = "\\sqr"
        snippetView.string = originalSnippet
        snippetView.documentUndoManager.removeAllActions()
        check(snippetView.insert(candidate: "\\sqrt", in: NSRange(location: 0, length: 4), context: .command), "single argument command inserts a snippet")
        snippetView.documentUndoManager.undo()
        check(snippetView.string == originalSnippet, "a completion can be undone through the document undo manager")
        snippetView.endSnippet()
        snippetView.string = "\\fra"
        _ = snippetView.insert(candidate: "\\frac", in: NSRange(location: 0, length: 4), context: .command)
        snippetView.setSelectedRange(NSRange(location: 0, length: 0)); snippetView.validateSnippetSelection()
        check(!snippetView.advanceSnippet(), "leaving a snippet restores normal Tab behavior")
        let gutterWidth = surface.verticalRulerView!.ruleThickness
        surface.updateDiagnostics([
            .init(severity: .warning, message: "Warning", file: doc.url, line: 2),
            .init(severity: .error, message: "Error", file: doc.url, line: 2),
            .init(severity: .error, message: "Other file", file: child, line: 3)
        ])
        check((surface.verticalRulerView as? LineNumberRuler)?.diagnosticLines[2] == .error, "error markers take precedence over warnings on the same line")
        check((surface.verticalRulerView as? LineNumberRuler)?.diagnosticLines[3] == nil, "the gutter only marks diagnostics from its own document")
        check(surface.verticalRulerView!.ruleThickness == gutterWidth, "diagnostic markers preserve the gutter width")
        surface.updateDiagnostics([])
        check((surface.verticalRulerView as? LineNumberRuler)?.diagnosticLines.isEmpty == true, "new diagnostic results clear old markers")

        // Inline hint: the missing tail of an unambiguous candidate.
        let inline = LaTeXCompletion.inline(in: "\\sect", at: 5, labels: [], citations: [])
        check(inline?.full == "\\section", "the inline hint names the whole candidate")
        check(inline?.remainder == "ion", "the inline hint only carries the missing tail")
        check(LaTeXCompletion.inline(in: "\\s", at: 2, labels: [], citations: []) == nil,
              "a single letter after a backslash offers no hint")
        check(LaTeXCompletion.inline(in: "\\zzz", at: 4, labels: [], citations: []) == nil,
              "no candidate means no hint")
        check(LaTeXCompletion.inline(in: "\\begin{equ", at: 10, labels: [], citations: [])?.remainder == "ation",
              "environments hint too")
        check(LaTeXCompletion.inline(in: "\\ref{wave", at: 9, labels: ["wave_function"], citations: [])?.remainder == "_function",
              "labels hint from the project")
        let emptyEnvironment = "\\begin{}"
        let emptyEnvironmentHint = LaTeXCompletion.inline(in: emptyEnvironment, at: 7, labels: [], citations: [])!
        let emptyEnvironmentPreview = LaTeXCompletion.inlinePreview(for: emptyEnvironmentHint, in: emptyEnvironment, at: 7)!
        check(emptyEnvironmentPreview.text == "abstract}" &&
              emptyEnvironmentPreview.coveredBrace == NSRange(location: 7, length: 1),
              "an empty environment previews the complete brace argument without drawing over the existing closer")
        let partialEnvironment = "\\begin{a}"
        let partialEnvironmentHint = LaTeXCompletion.inline(in: partialEnvironment, at: 8, labels: [], citations: [])!
        check(LaTeXCompletion.inlinePreview(for: partialEnvironmentHint, in: partialEnvironment, at: 8)?.text == "bstract}",
              "typing part of an environment still previews its closing brace")
        let missingEnvironmentBrace = "\\begin{a"
        let missingEnvironmentHint = LaTeXCompletion.inline(in: missingEnvironmentBrace, at: 8, labels: [], citations: [])!
        check(LaTeXCompletion.inlinePreview(for: missingEnvironmentHint, in: missingEnvironmentBrace, at: 8) ==
              .init(text: "bstract}", coveredBrace: nil), "the preview includes a missing closer without covering source")
        let previewFractionHint = LaTeXCompletion.inline(in: "\\fra", at: 4, labels: [], citations: [])!
        check(LaTeXCompletion.inlinePreview(for: previewFractionHint, in: "\\fra", at: 4)?.text == "c{}{}",
              "command previews show the same parameter braces that acceptance will insert")
        for (formula, prefix) in [("$\\al$", "$\\al"), ("\\[\\fra\\]", "\\[\\fra"),
                                  ("\\(\\sq\\)", "\\(\\sq"), ("$\\frac{\\al}{x}+1$", "$\\frac{\\al"),
                                  ("\\begin{equation}\n\\su+1\n\\end{equation}", "\\begin{equation}\n\\su")] {
            let offset = prefix.utf16.count
            let hint = LaTeXCompletion.inline(in: formula, at: offset, labels: [], citations: [])!
            let preview = LaTeXCompletion.inlinePreview(for: hint, in: formula, at: offset)
            check(hint.inMath && preview != nil, "math completion is visible before paired delimiters and existing math source")
            check(preview?.coveredTail?.location == offset && preview?.trailingText != nil,
                  "math source is moved after the hint instead of being overpainted")
        }
        let pairedFraction = "$\\fra$"
        let pairedHint = LaTeXCompletion.inline(in: pairedFraction, at: 5, labels: [], citations: [])!
        let pairedPreview = LaTeXCompletion.inlinePreview(for: pairedHint, in: pairedFraction, at: 5)!
        check(pairedPreview.text == "c{}{}" && pairedPreview.trailingText == NSRange(location: 5, length: 1),
              "fraction hints include both argument pairs while retaining the closing dollar")
        let fullFraction = "$\\frac$"
        let fullFractionHint = LaTeXCompletion.inline(in: fullFraction, at: 6, labels: [], citations: [])!
        check(LaTeXCompletion.inlinePreview(for: fullFractionHint, in: fullFraction, at: 6)?.text == "{}{}",
              "a complete math command still offers its missing argument braces")
        let occupiedTail = "\\begin{a} remaining text"
        let occupiedHint = LaTeXCompletion.inline(in: occupiedTail, at: 8, labels: [], citations: [])!
        check(LaTeXCompletion.inlinePreview(for: occupiedHint, in: occupiedTail, at: 8) == nil,
              "a preview cannot cover following prose")
        let insideName = "\\begin{align}"
        let insideHint = LaTeXCompletion.inline(in: insideName, at: 8, labels: [], citations: [])!
        check(LaTeXCompletion.inlinePreview(for: insideHint, in: insideName, at: 8) == nil,
              "a preview cannot cover the rest of an existing environment name")
        func environmentHint(_ prefix: String) -> LaTeXCompletion.Inline? {
            LaTeXCompletion.inline(in: "\\begin{\(prefix)}", at: 7 + prefix.utf16.count, labels: [], citations: [],
                                   projectEnvironments: ["algorithmic", "analysis"])
        }
        check(environmentHint("a")?.full == "algorithmic", "matching custom environments precede built-in environments")
        check(environmentHint("al")?.full == "algorithmic" && environmentHint("ali")?.full == "align",
              "the inline suggestion follows each typed prefix and falls back to matching built-ins")
        check(LaTeXCompletion.inline(in: "\\mat", at: 4, labels: [], citations: [],
              projectCommands: ["\\mathy"])?.full == "\\mathy", "matching custom commands precede built-in commands")
        let closingProof = "\\begin{proof}\n\\end{p"
        check(LaTeXCompletion.inline(in: closingProof, at: closingProof.utf16.count, labels: [], citations: [],
              projectEnvironments: ["proposition"])?.full == "proof", "end completion still prefers the current open environment")
        check(LaTeXCompletion.inline(in: "\\pha", at: 4, labels: [], citations: []) == nil,
              "inline completion follows the prefix instead of matching letters inside unrelated names")

        let inlineView = SourceTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 180))
        inlineView.isRichText = false; inlineView.allowsUndo = true
        inlineView.documentUndoManager.groupsByEvent = false
        inlineView.string = emptyEnvironment
        let inlineWindow = NSWindow(contentRect: inlineView.frame, styleMask: [.titled], backing: .buffered, defer: false)
        inlineWindow.contentView = inlineView
        inlineWindow.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        inlineWindow.orderFront(nil)
        inlineWindow.makeFirstResponder(inlineView)
        inlineView.setSelectedRange(NSRange(location: 7, length: 0))
        inlineView.refreshInlineHint()
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        check(inlineView.string == emptyEnvironment && !inlineView.documentUndoManager.canUndo,
              "a visible preview never enters source text or undo history")
        check(inlineView.acceptInlineHint(), "Tab can accept the inline preview without a candidate list")
        check(inlineView.string == "\\begin{abstract}" && inlineView.selectedRange().location == 16,
              "accepting the environment preview only completes the name")
        inlineView.string = "\\beg"; inlineView.endSnippet()
        inlineView.setSelectedRange(NSRange(location: 4, length: 0))
        inlineView.refreshInlineHint()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        check(inlineView.acceptInlineHint() && inlineView.string == "\\begin{}",
              "an inline command completion enters its empty parameter")
        inlineView.refreshInlineHint()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let inlineTab = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: inlineWindow.windowNumber, context: nil, characters: "\t",
            charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48)!
        inlineView.keyDown(with: inlineTab)
        check(inlineView.string == "\\begin{abstract}" && inlineView.selectedRange().location == 16,
              "Tab accepts the environment name before advancing out of the command snippet")
        inlineView.keyDown(with: inlineTab)
        check(inlineView.string == "\\begin{abstract}\n  \n\\end{abstract}" && inlineView.selectedRange().location == 19,
              "the next Tab accepts the independent closing environment stage")
        inlineView.string = occupiedTail; inlineView.endSnippet()
        inlineView.setSelectedRange(NSRange(location: 8, length: 0))
        inlineView.refreshInlineHint()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        check(!inlineView.acceptInlineHint() && inlineView.string == occupiedTail,
              "Tab never accepts an invisible suggestion over existing prose")
        inlineView.string = "\\begin{the}"; inlineView.setSelectedRange(NSRange(location: 10, length: 0))
        inlineView.complete(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        check(inlineView.completionPopup?.isVisible == true && inlineView.completionPopup?.values.contains("theorem") == true,
              "explicit completion offers matching environments")
        inlineView.completionPopup?.move(inlineView.completionPopup!.values.firstIndex(of: "theorem")!)
        check(inlineWindow.firstResponder === inlineView, "candidate window preserves source input focus")
        check(inlineView.acceptCandidate() && inlineView.string == "\\begin{theorem}", "candidate acceptance uses the same name-only stage")
        inlineView.string = "\\al"; inlineView.setSelectedRange(NSRange(location: 3, length: 0)); inlineView.complete(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        check(inlineView.completionPopup?.values.contains("\\alpha") == true, "math commands appear in the manual list")
        if let output = ProcessInfo.processInfo.environment["QUILLTEX_QA_OUTPUT"],
           let panel = NSApp.windows.first(where: { $0 is NSPanel && $0.isVisible }), let view = panel.contentView,
           let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
            view.cacheDisplay(in: view.bounds, to: bitmap)
            try bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: output))
        }
        check(inlineView.completionPopup?.isVisible == true, "native completion keeps the candidate list available")
        inlineWindow.close()

        let liveCompletionDocument = SourceDocument(url: directory.appendingPathComponent("completion.tex"), text: "\\begin{t}")
        let liveCompletionSurface = EditorSurface(document: liveCompletionDocument, store: store)
        let liveCompletionWindow = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        liveCompletionWindow.isReleasedWhenClosed = false
        liveCompletionWindow.contentView = liveCompletionSurface; liveCompletionWindow.orderFront(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let liveCompletionView = liveCompletionSurface.textView
        liveCompletionWindow.makeFirstResponder(liveCompletionView)
        liveCompletionView.setSelectedRange(NSRange(location: 8, length: 0))
        liveCompletionView.complete(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        check(liveCompletionView.completionPopup?.isVisible == true, "real editor opens candidates")
        liveCompletionView.documentUndoManager.beginUndoGrouping()
        liveCompletionView.insertText("he", replacementRange: liveCompletionView.selectedRange())
        liveCompletionView.documentUndoManager.endUndoGrouping()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        check(liveCompletionView.completionPopup?.isVisible == true && liveCompletionView.completionPopup!.values.allSatisfy { $0.hasPrefix("the") },
              "typing filters candidates through the real text-storage delegate")
        liveCompletionView.closeCandidates()
        liveCompletionView.string = "\\begin{abstract}\nbody"
        liveCompletionView.setSelectedRange(NSRange(location: 16, length: 0))
        liveCompletionView.refreshInlineHint()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        check(liveCompletionView.completionSession.previewSpacing != nil && liveCompletionView.inlinePreview != nil,
              "real editor preserves gray multiline preview before existing body text")
        liveCompletionView.documentUndoManager.beginUndoGrouping()
        liveCompletionView.insertText("x", replacementRange: liveCompletionView.selectedRange())
        liveCompletionView.documentUndoManager.endUndoGrouping()
        check(liveCompletionView.completionSession.previewSpacing == nil && liveCompletionView.string == "\\begin{abstract}x\nbody",
              "typing through the real storage delegate removes visual spacing without editing the body")
        liveCompletionWindow.close()

        let longSource = String(repeating: "\\section{Heading}\nPlain text\n", count: 2000)
        let longDocument = SourceDocument(url: directory.appendingPathComponent("long.tex"), text: longSource)
        let longSurface = EditorSurface(document: longDocument, store: store)
        let longWindow = NSWindow(contentRect: NSRect(x: -10000, y: -10000, width: 600, height: 400),
                                  styleMask: [.titled], backing: .buffered, defer: false)
        longWindow.isReleasedWhenClosed = false
        longWindow.contentView = longSurface; longWindow.orderFront(nil)
        let longLayout = longSurface.textView.layoutManager!
        longSurface.layoutSubtreeIfNeeded()
        longSurface.textView.scrollRangeToVisible(NSRange(location: 0, length: 1))
        let colorDeadline = Date().addingTimeInterval(2)
        while longLayout.temporaryAttribute(.foregroundColor, atCharacterIndex: 0, effectiveRange: nil) == nil,
              Date() < colorDeadline { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        check(longLayout.temporaryAttribute(.foregroundColor, atCharacterIndex: 0, effectiveRange: nil) != nil,
              "visible source receives syntax colors")
        let lastHeading = (longSource as NSString).range(of: "\\section", options: .backwards).location
        longSurface.textView.scrollRangeToVisible(NSRange(location: lastHeading, length: 1))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        check(longLayout.temporaryAttribute(.foregroundColor, atCharacterIndex: lastHeading, effectiveRange: nil) != nil,
              "scrolling to a distant source region paints its syntax colors")
        longWindow.close()

        // Citation keys come out of .bib files.
        check(ProjectIndexer.citationKeys(in: "@article{knuth84,\n  title={Literate Programming}\n}\n@book{lamport94}") == ["knuth84", "lamport94"],
              "bib keys are parsed in order")

        // The line-number gutter is sized by the largest line number.
        check(LineNumberRuler.thickness(forLineCount: 9) == LineNumberRuler.thickness(forLineCount: 13), "one and two digit files share a gutter")
        check(LineNumberRuler.thickness(forLineCount: 999) == LineNumberRuler.thickness(forLineCount: 100), "three digit files share a gutter")
        check(LineNumberRuler.thickness(forLineCount: 1200) > LineNumberRuler.thickness(forLineCount: 90), "a four digit file needs a wider gutter")
        check(LineNumberRuler.thickness(forLineCount: 13) < 40, "a short document keeps a narrow gutter")
        let restoredDocument = SourceDocument(url: root, text: String(repeating: "A restored reading line\n", count: 160))
        restoredDocument.selection = NSRange(location: 4, length: 8)
        restoredDocument.scrollOrigin = CGPoint(x: -999, y: 350)
        restoredDocument.restoresEditorPosition = true
        let restoredSurface = EditorSurface(document: restoredDocument, store: store)
        let restoredWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        restoredWindow.contentView = restoredSurface
        restoredSurface.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        check(restoredSurface.textView.selectedRange() == NSRange(location: 4, length: 8), "a real editor restores the complete saved selection")
        check(abs(restoredSurface.contentView.bounds.origin.y - 350) < 1, "a real editor preserves the reading position when its selection is offscreen")
        let gutter = restoredSurface.verticalRulerView?.ruleThickness ?? 0
        let alignedOrigin = restoredSurface.contentView.frame.minX - gutter
        check(abs(restoredSurface.contentView.bounds.origin.x - alignedOrigin) < 0.5,
              "the editor aligns text beside the line-number gutter regardless of a stale saved scrollX")
        // Switching to PDF Only removes the editor from its window; coming back
        // must put the saved reading position back instead of jumping to the top.
        let savedOriginBeforeCollapse = restoredSurface.contentView.bounds.origin
        restoredWindow.contentView = NSView()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        restoredWindow.contentView = restoredSurface
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        check(abs(restoredSurface.contentView.bounds.origin.y - savedOriginBeforeCollapse.y) < 1,
              "a collapsed and restored editor pane keeps its reading position")

        // Collapsing the editor pane to zero width and bringing it back used to
        // leave AppKit's document view at x = -ruleThickness. Every line then
        // slid under the line-number gutter and lost its first characters.
        let originDocument = SourceDocument(url: root, text: String(repeating: "\\documentclass[11pt]{article}\n", count: 90))
        let originSurface = EditorSurface(document: originDocument, store: store)
        let originContainer = NSView(frame: NSRect(x: 0, y: 0, width: 520, height: 420))
        originSurface.autoresizingMask = []
        originSurface.frame = originContainer.bounds
        originContainer.addSubview(originSurface)
        let originWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 420),
                                    styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        originWindow.contentView = originContainer
        originSurface.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        let originGutter = originSurface.verticalRulerView?.ruleThickness ?? 0
        func firstGlyphScreenX(_ surface: EditorSurface) -> CGFloat? {
            guard let layout = surface.textView.layoutManager, let container = surface.textView.textContainer else { return nil }
            layout.ensureLayout(for: container)
            let glyph = layout.glyphIndexForCharacter(at: 0)
            let fragment = layout.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let location = layout.location(forGlyphAt: glyph)
            return surface.contentView.frame.minX + surface.textView.frame.minX + fragment.minX + location.x
                + surface.textView.textContainerOrigin.x - surface.contentView.bounds.minX
        }
        let alignedGlyphX = firstGlyphScreenX(originSurface)
        check(alignedGlyphX != nil && abs(alignedGlyphX! - (originGutter + 13)) < 1.5,
              "the editor starts text beside the gutter, not underneath it")
        // The real trigger: a split pane laid out at zero width and restored.
        originSurface.frame = NSRect(x: 0, y: 0, width: 0, height: 420)
        originContainer.layoutSubtreeIfNeeded()
        originSurface.frame = originContainer.bounds
        originContainer.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        originContainer.layoutSubtreeIfNeeded()
        check(abs(originSurface.textView.frame.origin.x) < 0.01,
              "restoring a zero-width editor pane resets the document view origin")
        check(abs(originSurface.contentView.bounds.origin.x + originGutter) < 0.5,
              "restoring a zero-width editor pane keeps the ruler-aligned scroll origin")
        let restoredGlyphX = firstGlyphScreenX(originSurface)
        check(restoredGlyphX != nil && abs(restoredGlyphX! - (originGutter + 13)) < 1.5,
              "restoring a zero-width editor pane keeps every line's first characters visible")
        // AppKit can also leave both halves wrong (document view shifted and the
        // clip view back at zero); layout must recover the invariant as well.
        originSurface.textView.frame.origin.x = -originGutter
        originSurface.contentView.scroll(to: NSPoint(x: 0, y: originSurface.contentView.bounds.origin.y))
        originSurface.reflectScrolledClipView(originSurface.contentView)
        originSurface.needsLayout = true
        originSurface.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        originSurface.layoutSubtreeIfNeeded()
        check(abs(originSurface.textView.frame.origin.x) < 0.01 &&
              abs(originSurface.contentView.bounds.origin.x + originGutter) < 0.5,
              "layout repairs a stale negative document view origin")
        let repairedGlyphX = firstGlyphScreenX(originSurface)
        check(repairedGlyphX != nil && abs(repairedGlyphX! - (originGutter + 13)) < 1.5,
              "no line's first characters stay clipped after repair")
        originWindow.close()
        // Editor Only → Editor + PDF narrows the editor. Re-wrapping must keep
        // the line at the top instead of leaving a stale pixel offset.
        let widthDocument = SourceDocument(url: root, text: String(repeating: "A narrow-line reading position\n", count: 240))
        let widthSurface = EditorSurface(document: widthDocument, store: store)
        let widthWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 820, height: 500),
                                   styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        widthWindow.contentView = widthSurface
        widthSurface.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        widthSurface.contentView.scroll(to: NSPoint(x: 0, y: 320))
        widthSurface.reflectScrolledClipView(widthSurface.contentView)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        func sourceLine(_ offset: Int?) -> Int? {
            guard let offset else { return nil }
            let ns = widthDocument.text as NSString
            let prefix = ns.substring(to: min(max(0, offset), ns.length))
            return prefix.components(separatedBy: "\n").count
        }
        let lineBeforeWidthChange = sourceLine(widthSurface.topVisibleCharacterOffset())
        widthWindow.setContentSize(NSSize(width: 480, height: 500))
        widthWindow.contentView?.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        widthWindow.contentView?.layoutSubtreeIfNeeded()
        let lineAfterWidthChange = sourceLine(widthSurface.topVisibleCharacterOffset())
        check(lineBeforeWidthChange != nil && lineAfterWidthChange == lineBeforeWidthChange,
              "narrowing the editor keeps the top visible source line")
        widthWindow.close()
        restoredSurface.navigate(to: NSRange(location: 0, length: 0))
        check(restoredSurface.contentView.bounds.origin.y < 30, "explicit navigation can leave the restored reading position")
        let beforeFeedback = restoredSurface.textView.string
        let selectedBeforeFeedback = restoredSurface.textView.selectedRange()
        let undoBeforeFeedback = restoredDocument.undoManager.canUndo
        restoredSurface.textView.highlightSourceLine(3)
        let lineThree = (beforeFeedback as NSString).lineRange(for: NSRange(location: ProjectStore.offset(ofLine: 3, in: beforeFeedback), length: 0))
        check(restoredSurface.textView.sourceLineHighlightRange == lineThree, "inverse feedback covers the complete source line")
        let feedbackRect = restoredSurface.textView.sourceLineHighlightRect!
        check(abs(feedbackRect.width - restoredSurface.textView.bounds.width) < 1, "source feedback spans the full editor width")
        check(restoredSurface.textView.string == beforeFeedback && restoredSurface.textView.selectedRange() == selectedBeforeFeedback, "line feedback does not replace text or turn it into a selection")
        check(restoredDocument.undoManager.canUndo == undoBeforeFeedback && !restoredDocument.isDirty, "line feedback does not modify dirty state or undo history")
        let feedbackSample = NSRect(x: feedbackRect.maxX - 24, y: feedbackRect.midY - 3, width: 12, height: 6)
        func brightness() -> CGFloat {
            let bitmap = restoredSurface.textView.bitmapImageRepForCachingDisplay(in: feedbackSample)!
            restoredSurface.textView.cacheDisplay(in: feedbackSample, to: bitmap)
            let color = bitmap.colorAt(x: bitmap.pixelsWide / 2, y: bitmap.pixelsHigh / 2)!.usingColorSpace(.deviceRGB)!
            return (color.redComponent + color.greenComponent + color.blueComponent) / 3
        }
        let highlightedBrightness = brightness()
        restoredSurface.textView.clearSourceLineHighlight()
        check(brightness() > highlightedBrightness + 0.025, "the full-width gray background is actually drawn behind source text")
        restoredSurface.textView.highlightSourceLine(2)
        RunLoop.main.run(until: Date().addingTimeInterval(1.7))
        check(restoredSurface.textView.sourceLineHighlightRange == nil, "source feedback expires without leaving a permanent decoration")
        restoredSurface.textView.highlightSourceLine(2)
        restoredSurface.reloadFromDisk()
        check(restoredSurface.textView.sourceLineHighlightRange == nil, "disk reload clears obsolete source feedback")
        restoredWindow.close()
        check(store.save(doc), "atomic save succeeds")
        let disk = try String(contentsOf: root, encoding: .utf8)
        check(disk == doc.text, "disk roundtrip")
        check(!doc.isDirty, "save clears dirty state")
        store.openSource(child)
        let childDoc = store.activeDocument!
        store.close(childDoc)
        check(store.documents.count == 1 && store.activeDocument === doc, "closing child falls back to root")
        store.close(doc)
        check(store.documents.count == 1, "root tab cannot close")
        check(store.creationDirectory?.standardizedFileURL == directory.standardizedFileURL, "creation defaults to the project root")
        let chapters = try store.createFolder(named: "chapters", in: directory)
        let subfolder = try store.createFolder(named: "中文 文件夹", in: chapters)
        store.sidebarMode = .folder; store.toggleFolder(subfolder)
        check(store.creationDirectory?.standardizedFileURL == subfolder.standardizedFileURL, "folder selection determines the creation location")
        store.sidebarMode = .tex
        check(store.creationDirectory?.standardizedFileURL == directory.standardizedFileURL, "TeX relationship view creates from the project root")
        do { try store.createFolder(named: "中文 文件夹", in: chapters); fatalError("existing folder was recreated") }
        catch { check(FileManager.default.fileExists(atPath: subfolder.path), "folder creation does not replace an existing folder") }
        do { try store.createFolder(named: "../escape", in: directory); fatalError("folder path traversal was allowed") }
        catch { check(!FileManager.default.fileExists(atPath: directory.deletingLastPathComponent().appendingPathComponent("escape").path), "new folder names cannot escape the project") }
        let newChild = subfolder.appendingPathComponent("new.tex")
        // The harness runs in one event; close previous typing groups to model
        // opening the save panel in a separate user action.
        if let undo = surface.textView.undoManager {
            while undo.groupingLevel > 0 { undo.endUndoGrouping() }
        }
        let beforeCreate = doc.text
        let diskBeforeCreate = try String(contentsOf: root, encoding: .utf8)
        try store.createSubfile(at: newChild)
        check(store.root == root && store.activeDocument?.url == newChild, "new subfile opens inside the existing project")
        check(try! String(contentsOf: newChild, encoding: .utf8) == "% !TeX root = ../../main.tex\r\n\r\n", "nested subfile points to the main file and preserves line endings")
        check(doc.text.contains("\\input{chapters/中文 文件夹/new.tex}\r\n\\end{document}"), "new subfile is linked before end document")
        check(try! String(contentsOf: root, encoding: .utf8) == diskBeforeCreate, "creating a subfile preserves unsaved main-file changes")
        let createdIndex = ProjectIndexer(root: root, overrides: [root: doc.text]).build()
        check(createdIndex.subfiles.contains { $0.url == newChild }, "created subfile appears in Subfiles")
        let linkedText = doc.text
        do { try store.createSubfile(at: newChild); fatalError("overwriting an existing file was allowed") }
        catch { check(doc.text == linkedText, "existing subfile is not overwritten or linked twice") }
        do { try store.createSubfile(at: directory.deletingLastPathComponent().appendingPathComponent("outside.tex")); fatalError("outside project creation was allowed") }
        catch { check(doc.text == linkedText, "out-of-project creation leaves the main file alone") }
        surface.textView.undoManager?.undo()
        check(doc.text == beforeCreate, "inserting the new subfile reference can be undone")
        store.openSource(root)
        let renamed = directory.appendingPathComponent("renamed.tex")
        doc.text += "\n% Unsaved rename test\n"
        let unsavedBeforeRename = doc.text
        try store.updateActiveFile(renamed, tags: ["Research"])
        check(store.root == renamed && doc.url == renamed, "rename updates root and existing buffer URL")
        check(doc.text == unsavedBeforeRename && doc.isDirty, "rename preserves unsaved edits")
        check(!FileManager.default.fileExists(atPath: root.path), "rename moves the disk file")
        check((try! renamed.resourceValues(forKeys: [.tagNamesKey])).tagNames == ["Research"], "Finder tags persist")
        do { try store.updateActiveFile(newChild, tags: []); fatalError("existing file overwritten") }
        catch { check(doc.url == renamed && FileManager.default.fileExists(atPath: renamed.path), "failed move preserves current path") }
        let moved = subfolder.appendingPathComponent("renamed.tex")
        try store.updateActiveFile(moved, tags: ["Research"])
        check(store.root == moved && doc.url == moved, "folder change updates save location")
        check(store.save(doc), "renamed buffer saves to its new location")
        check(try! String(contentsOf: moved, encoding: .utf8) == unsavedBeforeRename, "new path contains current edits")
        // Explicit saves compile only when the Manual-mode preference is enabled.
        let settings = BuildSettings.shared
        let previousMode = settings.mode
        let previousCompileOnSave = settings.compileOnSave
        let previousTeXBin = settings.texBinDirectory
        defer {
            settings.mode = previousMode
            settings.compileOnSave = previousCompileOnSave
            settings.texBinDirectory = previousTeXBin
            settings.rescan()
        }
        let fakeTools = directory.appendingPathComponent("fake-tex")
        try FileManager.default.createDirectory(at: fakeTools, withIntermediateDirectories: true)
        for name in ["latexmk", "xelatex", "pdflatex", "lualatex"] {
            let executable = fakeTools.appendingPathComponent(name)
            try "#!/bin/sh\nexit 0\n".write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        }
        settings.texBinDirectory = fakeTools.path
        settings.rescan()
        settings.mode = .manual
        settings.compileOnSave = false
        store.build.resetProject()
        store.saveActive()
        check(!store.build.status.isRunning, "manual Save remains save-only when the option is off")
        settings.compileOnSave = true
        store.saveActive()
        check(store.build.status.isRunning, "successful manual Save triggers compilation when enabled")
        store.build.cancel()
        store.saveAllFromCommand()
        check(store.build.status.isRunning, "Save All triggers compilation after saving the project")
        store.build.cancel()
        settings.mode = .auto
        store.saveActive()
        check(!store.build.status.isRunning, "AUTO Save does not duplicate its scheduled compile")

        // MARK: Tab switches preserve drafts without a close confirmation

        let tabBase = directory.appendingPathComponent("TabBehavior", isDirectory: true)
        try FileManager.default.createDirectory(at: tabBase, withIntermediateDirectories: true)
        let documentA = tabBase.appendingPathComponent("A/main.tex")
        let documentB = tabBase.appendingPathComponent("B/main.tex")
        for main in [documentA, documentB] {
            try FileManager.default.createDirectory(at: main.deletingLastPathComponent(), withIntermediateDirectories: true)
            let name = main.deletingLastPathComponent().lastPathComponent
            try "\\documentclass{article}\n\\begin{document}\n\(name)\n\\end{document}\n"
                .write(to: main, atomically: true, encoding: .utf8)
        }
        let tabLibrary = DocumentLibrary(directory: tabBase.appendingPathComponent("Library"),
                                         bundledTemplatesDirectory: URL(fileURLWithPath: "QuillTeX/Project/bundled_templates"))
        let tabCatalog = DocumentCatalog(directory: tabBase.appendingPathComponent("Catalog"))
        let tabStore = ProjectStore(library: tabLibrary, catalog: tabCatalog, maintainsRootDirectives: true)
        var closePrompts = 0
        var reportedErrors: [String] = []
        var externalPrompts = 0
        tabStore.closeConfirmationHandler = { _ in closePrompts += 1; return false }
        tabStore.errorAlertHandler = { title, _ in reportedErrors.append(title) }
        tabStore.externalChangeDecision = { _ in externalPrompts += 1; return .keepMine }
        tabStore.openProject(documentA, explicitRoot: true)
        check(tabStore.root == documentA && tabStore.tabs.count == 1, "opening a document registers its tab")
        let tabDocA = tabStore.activeDocument!
        tabDocA.text += "\nUnsaved tab A draft\n"
        tabDocA.selection = NSRange(location: 4, length: 2)
        check(tabDocA.isDirty, "tab A holds unsaved edits")
        tabStore.openLibraryEntry(LibraryEntry(path: documentB.standardizedFileURL.path, displayName: "B"))
        check(tabStore.projectNamePrompt?.initial == "main", "opening a new project suggests the source filename")
        let canceledOpen = tabStore.projectNamePrompt
        tabStore.projectNamePrompt = nil
        canceledOpen?.completion(nil)
        check(tabStore.root == documentA && tabCatalog.entry(forMainFile: documentB) == nil,
              "canceling the project name leaves the current tab and catalog intact")
        tabStore.requestOpenProject(documentB, newTab: true)
        tabStore.projectNamePrompt?.completion("Custom Project B")
        tabStore.projectNamePrompt = nil
        check(tabCatalog.entry(forMainFile: documentB)?.displayName == "Custom Project B"
            && tabStore.tabs.last?.title == "Custom Project B", "the custom name is saved and shown on the tab")
        check(closePrompts == 0, "switching tabs never asks to close the current tab")
        check(tabStore.root == documentB && tabStore.tabs.count == 2,
              "opening another library document in a new tab keeps the current tab")
        tabStore.sessionStore.flush()
        check(tabStore.sessionStore.load(root: documentA)?.documents.first { $0.path == documentA.standardizedFileURL.path }?.draft == tabDocA.text,
              "the outgoing tab keeps its unsaved draft in its session")
        let aTab = tabStore.tabs.first { $0.path?.standardizedFileURL == documentA.standardizedFileURL }!
        tabStore.activateTab(aTab)
        check(tabStore.root == documentA && tabStore.activeDocument?.text == tabDocA.text,
              "returning to tab A restores its draft")
        check(tabStore.activeDocument?.isDirty == true && tabStore.activeDocument?.selection == tabDocA.selection,
              "restored drafts keep their dirty state and selection")
        if let bTab = tabStore.tabs.first(where: { $0.path == documentB }) {
            tabStore.activateTab(bTab)
            check(tabStore.tabs.first(where: { $0.id == bTab.id })?.title == "Custom Project B",
                  "switching back to a project preserves its custom title")
            tabStore.requestOpenProject(documentB)
            check(tabStore.projectNamePrompt == nil && tabStore.root == documentB,
                  "reopening a named project skips the prompt")
            tabStore.requestRenameProject(documentB)
            check(tabStore.projectNamePrompt?.initial == "Custom Project B", "rename starts with the saved title")
            tabStore.projectNamePrompt?.completion("Renamed Project B")
            tabStore.projectNamePrompt = nil
            check(tabCatalog.entry(forMainFile: documentB)?.displayName == "Renamed Project B"
                && tabStore.tabs.first(where: { $0.id == bTab.id })?.title == "Renamed Project B"
                && FileManager.default.fileExists(atPath: documentB.path),
                  "renaming updates the catalog and open tab while keeping the source path")
            tabStore.activateTab(aTab)
        }
        let newProjectStore = ProjectStore(library: tabLibrary, catalog: tabCatalog)
        newProjectStore.createNewDocument(named: "source", projectName: "Project Title", template: nil, in: tabBase)
        let createdSource = tabBase.appendingPathComponent("source/source.tex")
        check(newProjectStore.root == createdSource && FileManager.default.fileExists(atPath: createdSource.path),
              "creating with a project title keeps the chosen filename on disk")
        check(newProjectStore.tabs.last?.title == "Project Title"
            && tabCatalog.entry(forMainFile: createdSource)?.displayName == "Project Title",
              "a new document uses its custom project title in the tab and catalog")
        // Closing a tab is a real close intent, so the confirmation still applies.
        tabStore.closeTab(aTab)
        check(closePrompts == 1 && tabStore.tabs.contains { $0.id == aTab.id },
              "an explicit tab close still asks to save before closing")
        // A failed open rolls the tab strip and the visible surface back.
        let brokenDirectory = tabBase.appendingPathComponent("Broken.tex", isDirectory: true)
        try FileManager.default.createDirectory(at: brokenDirectory, withIntermediateDirectories: true)
        let brokenTab = WorkspaceTab(path: brokenDirectory, title: "Broken")
        tabStore.tabs.append(brokenTab)
        tabStore.showLibraryPage()
        let libraryTabID = tabStore.activeTabID
        check(tabStore.showingLibrary && libraryTabID != nil, "the library page is visible before the failed switch")
        reportedErrors.removeAll()
        tabStore.activateTab(brokenTab)
        check(reportedErrors.contains("Could Not Open Project"), "a document that cannot be read reports the failure")
        check(tabStore.activeTabID == libraryTabID && tabStore.showingLibrary,
              "a failed tab open rolls back to the library tab")
        check(tabStore.root == documentA, "a failed tab open keeps the previous project")

        // A confirmed close releases the tab and its background drafts.
        tabStore.activateTab(aTab)
        check(tabStore.root == documentA, "the document tab can be activated again before closing")
        tabStore.closeConfirmationHandler = { _ in closePrompts += 1; return true }
        tabStore.closeTab(aTab)
        check(closePrompts == 2 && !tabStore.tabs.contains { $0.id == aTab.id },
              "a confirmed tab close removes only that tab")
        check(tabStore.root == documentB, "closing the active tab activates its neighbour")
        tabStore.sessionStore.flush()
        check(tabStore.sessionStore.load(root: documentA)?.documents.allSatisfy { $0.draft == nil } == true,
              "closing a tab clears its discarded session drafts")

        // Two main files in one directory are still distinct project roots.
        let siblingMain = tabBase.appendingPathComponent("A/sibling.tex")
        try "\\documentclass{article}\n\\begin{document}\nSibling\n\\end{document}\n"
            .write(to: siblingMain, atomically: true, encoding: .utf8)
        tabStore.openProject(documentA, explicitRoot: true)
        let tabA = tabStore.tabs.first { $0.path?.standardizedFileURL == documentA.standardizedFileURL }!
        tabStore.openProject(siblingMain, explicitRoot: true, newTab: true)
        let siblingTab = tabStore.tabs.first { $0.path?.standardizedFileURL == siblingMain.standardizedFileURL }!
        tabStore.activateTab(tabA)
        check(tabStore.root == documentA, "switching back to the first main file selects its own project")
        tabStore.activateTab(siblingTab)
        check(tabStore.root == siblingMain && tabStore.activeDocument?.url == siblingMain,
              "a sibling main file in the same folder becomes the compile target")

        // Renaming a background main file carries its session draft along.
        tabStore.activeDocument?.text += "\n% background sibling draft\n"
        tabStore.openProject(documentA, explicitRoot: true)
        tabStore.sessionStore.flush()
        check(tabStore.sessionStore.load(root: siblingMain)?.documents.contains { $0.draft?.contains("background sibling draft") == true } == true,
              "the background tab session stores its draft before renaming")
        let renamedSibling = try tabStore.renameProjectFile(siblingMain, to: "sibling-renamed")
        check(tabStore.tabs.first { $0.id == siblingTab.id }?.path?.standardizedFileURL == renamedSibling.standardizedFileURL,
              "renaming a background main file updates its tab")
        tabStore.sessionStore.flush()
        check(tabStore.sessionStore.load(root: renamedSibling)?.documents.contains { $0.draft?.contains("background sibling draft") == true } == true,
              "renaming a background main file migrates its session draft")
        let renamedTab = tabStore.tabs.first { $0.id == siblingTab.id }!
        tabStore.activateTab(renamedTab)
        check(tabStore.root == renamedSibling, "renaming a background main file activates the new root")
        check(tabStore.activeDocument?.text.contains("background sibling draft") == true,
              "renaming a background main file keeps its unsaved session draft")
        check(externalPrompts == 0,
              "activating a renamed background tab does not report a false external change")

        // Renaming the main file keeps the tab, preview and catalog on one path.
        let renameBase = tabBase.appendingPathComponent("RenameBehavior", isDirectory: true)
        let renameMain = renameBase.appendingPathComponent("paper.tex")
        try FileManager.default.createDirectory(at: renameBase, withIntermediateDirectories: true)
        try "\\documentclass{article}\n\\begin{document}\nRename\n\\end{document}\n"
            .write(to: renameMain, atomically: true, encoding: .utf8)
        let renameCatalog = DocumentCatalog(directory: tabBase.appendingPathComponent("RenameCatalog"))
        let renameStore = ProjectStore(library: tabLibrary, catalog: renameCatalog, maintainsRootDirectives: true)
        renameStore.openProject(renameMain, explicitRoot: true)
        let renameTab = renameStore.tabs.first { $0.path?.standardizedFileURL == renameMain.standardizedFileURL }!
        renameStore.requestRenameFile(renameMain)
        renameStore.projectNamePrompt?.completion("renamed-paper")
        renameStore.projectNamePrompt = nil
        let renamedMain = renameBase.appendingPathComponent("renamed-paper.tex").standardizedFileURL
        check(renameStore.root == renamedMain, "renaming the main file updates the workspace root")
        check(renameStore.tabs.first { $0.id == renameTab.id }?.path?.standardizedFileURL == renamedMain,
              "renaming the main file updates its open tab without changing identity")
        check(renameCatalog.entry(forMainFile: renamedMain) != nil
            && renameCatalog.entry(forMainFile: renameMain) == nil,
              "renaming the main file moves its library link")
        renameStore.finishClosing()

        // MARK: Current-tab opening, remembered home sections and folder import

        let inPlaceBase = tabBase.appendingPathComponent("InPlace", isDirectory: true)
        try FileManager.default.createDirectory(at: inPlaceBase, withIntermediateDirectories: true)
        let documentC = inPlaceBase.appendingPathComponent("C/main.tex")
        for main in [documentC] {
            try FileManager.default.createDirectory(at: main.deletingLastPathComponent(), withIntermediateDirectories: true)
            try "\\documentclass{article}\n\\begin{document}\nC\n\\end{document}\n"
                .write(to: main, atomically: true, encoding: .utf8)
        }
        let inPlaceCatalog = DocumentCatalog(directory: tabBase.appendingPathComponent("InPlaceCatalog"))
        let inPlaceStore = ProjectStore(library: tabLibrary, catalog: inPlaceCatalog, maintainsRootDirectives: false)
        inPlaceStore.openProject(documentA, explicitRoot: true)
        let firstTabID = inPlaceStore.tabs.first!.id
        inPlaceStore.openProject(documentB, explicitRoot: true)
        check(inPlaceStore.tabs.count == 1 && inPlaceStore.tabs[0].id == firstTabID
            && inPlaceStore.root == documentB,
              "opening another document without a new tab replaces the active tab")
        inPlaceStore.openProject(documentA, explicitRoot: true)
        check(inPlaceStore.tabs.count == 1 && inPlaceStore.tabs[0].id == firstTabID
            && inPlaceStore.root == documentA,
              "switching files stays in the same tab")
        inPlaceStore.openProject(documentB, explicitRoot: true)
        inPlaceStore.openProject(documentB, explicitRoot: true, newTab: true)
        check(inPlaceStore.tabs.count == 2
            && inPlaceStore.tabs.filter { $0.path?.standardizedFileURL == documentB.standardizedFileURL }.count == 2,
              "an explicit new tab may hold the same document twice")
        inPlaceStore.openProject(documentB, explicitRoot: true)
        check(inPlaceStore.tabs.count == 2 && inPlaceStore.activeTabID == inPlaceStore.tabs.last?.id,
              "reopening an already open document reuses its tab instead of stacking")
        inPlaceStore.showLibraryPage()
        let homeTabID = inPlaceStore.tabs.first(where: { $0.isHome })?.id
        check(homeTabID != nil && inPlaceStore.activeTabID == homeTabID
            && inPlaceStore.tabs.first(where: { $0.id == homeTabID })?.selection == .all,
              "home is one tab and defaults to All Documents")
        let tabsBeforeSections = inPlaceStore.tabs.count
        inPlaceStore.showLibrary(selection: .starred, title: "Starred")
        check(inPlaceStore.tabs.count == tabsBeforeSections
            && inPlaceStore.tabs.first(where: { $0.isHome })?.id == homeTabID
            && inPlaceStore.tabs.first(where: { $0.isHome })?.selection == .starred,
              "Starred becomes the home tab instead of opening another tab")
        inPlaceStore.showLibrary(selection: .templates, title: "Templates")
        check(inPlaceStore.tabs.count == tabsBeforeSections
            && inPlaceStore.tabs.first(where: { $0.isHome })?.id == homeTabID
            && inPlaceStore.tabs.first(where: { $0.isHome })?.selection == .templates,
              "Templates becomes the same home tab")
        inPlaceStore.openProject(documentC, explicitRoot: true)
        check(inPlaceStore.tabs.count == tabsBeforeSections && inPlaceStore.root == documentC
            && !inPlaceStore.tabs.contains(where: { $0.isHome }),
              "opening a document from home turns the active tab into the document tab")
        inPlaceStore.showLibraryPage()
        check(inPlaceStore.tabs.first(where: { $0.isHome })?.selection == .templates
            && inPlaceStore.activeTabID == inPlaceStore.tabs.first(where: { $0.isHome })?.id,
              "returning home shows the section visited last")
        let documentCTab = inPlaceStore.tabs.first { $0.path?.standardizedFileURL == documentC.standardizedFileURL }!
        inPlaceStore.activateTab(documentCTab)
        let tabsBeforeCopies = inPlaceStore.tabs.count
        inPlaceStore.showLibrary(selection: .all, title: "All Documents", inNewTab: true)
        inPlaceStore.showLibrary(selection: .all, title: "All Documents", inNewTab: true)
        check(inPlaceStore.tabs.count == tabsBeforeCopies + 2
            && inPlaceStore.tabs.filter { $0.isLibrary && !$0.isHome && $0.selection == .all }.count == 2,
              "an explicit new tab can show All Documents twice without touching home")
        inPlaceStore.showLibraryPage()
        check(inPlaceStore.tabs.first(where: { $0.isHome })?.selection == .templates,
              "an explicit library tab does not replace the remembered home section")

        let tabFolder = try inPlaceCatalog.createFolder(named: "Tab Folder")
        let tabBeforeFolder = inPlaceStore.activeTabID
        inPlaceStore.showLibrary(selection: .folder(tabFolder.id), title: "Tab Folder")
        check(inPlaceStore.activeTabID == tabBeforeFolder
            && inPlaceStore.tabs.first(where: { $0.id == tabBeforeFolder })?.selection == .folder(tabFolder.id)
            && !inPlaceStore.tabs.contains(where: { $0.isHome }),
              "opening a folder without a new tab converts the active page")
        inPlaceStore.showLibrary(selection: .folder(tabFolder.id), title: "Tab Folder", inNewTab: true)
        check(inPlaceStore.tabs.filter {
            $0.isLibrary && $0.selection == .folder(tabFolder.id)
        }.count == 2,
              "an explicit new tab can show the same folder twice")

        let importFolder = try inPlaceCatalog.createFolder(named: "Import Target")
        let importedDocument = inPlaceBase.appendingPathComponent("imported.tex")
        try "\\documentclass{article}\n\\begin{document}\nImported\n\\end{document}\n"
            .write(to: importedDocument, atomically: true, encoding: .utf8)
        inPlaceStore.importDocument(at: importedDocument, into: importFolder.id)
        let importedEntry = inPlaceCatalog.entry(forMainFile: importedDocument)
        check(importedEntry?.folderID == importFolder.id,
              "Open Document to This Folder files the chosen file into that folder")
        check(inPlaceStore.root == importedDocument.standardizedFileURL && inPlaceStore.projectNamePrompt == nil,
              "folder import opens the chosen document without a second naming prompt")
        inPlaceCatalog.setFolder(importedEntry!.id, folderID: nil)
        inPlaceStore.importDocument(at: importedDocument, into: importFolder.id)
        check(inPlaceCatalog.entry(forMainFile: importedDocument)?.folderID == importFolder.id,
              "folder import moves an existing document into the target folder")

        // Choosing a folder imports the main documents its TeX root comments
        // declare; comment-less files (even with a document class) are skipped.
        let folderImportBase = inPlaceBase.appendingPathComponent("Folder Import", isDirectory: true)
        let folderChaptersDirectory = folderImportBase.appendingPathComponent("chapters", isDirectory: true)
        let folderNestedDirectory = folderImportBase.appendingPathComponent("nested", isDirectory: true)
        let folderBuildDirectory = folderImportBase.appendingPathComponent("build", isDirectory: true)
        for directory in [folderImportBase, folderChaptersDirectory, folderNestedDirectory, folderBuildDirectory] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let folderMain = folderImportBase.appendingPathComponent("main.tex")
        let folderSecond = folderNestedDirectory.appendingPathComponent("second.tex")
        let folderChapter = folderChaptersDirectory.appendingPathComponent("chapter.tex")
        let folderBuild = folderBuildDirectory.appendingPathComponent("generated.tex")
        let folderHidden = folderImportBase.appendingPathComponent(".hidden.tex")
        let folderSubfile = folderImportBase.appendingPathComponent("subfile.tex")
        let folderSecondChild = folderNestedDirectory.appendingPathComponent("second-child.tex")
        let folderOrphan = folderImportBase.appendingPathComponent("orphan.tex")
        try "\\documentclass{article}\n\\begin{document}\n\\input{chapters/chapter}\n\\end{document}\n"
            .write(to: folderMain, atomically: true, encoding: .utf8)
        try "\\documentclass{article}\n\\begin{document}\nSecond\n\\end{document}\n"
            .write(to: folderSecond, atomically: true, encoding: .utf8)
        try "Chapter body without a document class.\n"
            .write(to: folderChapter, atomically: true, encoding: .utf8)
        try "\\documentclass{article}\n\\begin{document}\nGenerated\n\\end{document}\n"
            .write(to: folderBuild, atomically: true, encoding: .utf8)
        try "\\documentclass{article}\n\\begin{document}\nHidden\n\\end{document}\n"
            .write(to: folderHidden, atomically: true, encoding: .utf8)
        try "% !TeX root = main.tex\n\\documentclass{subfiles}\n\\begin{document}\nSub\n\\end{document}\n"
            .write(to: folderSubfile, atomically: true, encoding: .utf8)
        try "% !TeX root = second.tex\n\\section{Second}\n"
            .write(to: folderSecondChild, atomically: true, encoding: .utf8)
        try "\\documentclass{article}\n\\begin{document}\nUnreferenced\n\\end{document}\n"
            .write(to: folderOrphan, atomically: true, encoding: .utf8)
        let rootBeforeFolderImport = inPlaceStore.root
        let folderImported = inPlaceStore.importFolder(at: folderImportBase, into: importFolder.id)
        check(folderImported.map { $0.url.lastPathComponent } == ["main.tex", "second.tex"],
              "folder import keeps one entry per main document declared by a root comment")
        let folderCatalogNames = inPlaceCatalog.entries
            .filter { $0.path.hasPrefix(folderImportBase.path + "/") }
            .map { URL(fileURLWithPath: $0.path).lastPathComponent }
            .sorted()
        check(folderCatalogNames == ["main.tex", "second.tex"],
              "folder import skips subfiles, comment-less files, hidden files and build folders")
        let folderMainOnDisk = try String(contentsOf: folderMain, encoding: .utf8)
        check(folderMainOnDisk.hasPrefix("\\documentclass{article}"),
              "importing a folder does not write root comments before the main file is opened")
        check(folderImported.allSatisfy { $0.folderID == importFolder.id },
              "folder import files every imported document into the target folder")
        check(inPlaceStore.root == rootBeforeFolderImport && inPlaceStore.projectNamePrompt == nil,
              "multiple main documents are imported without replacing the open document")
        inPlaceCatalog.setFolder(inPlaceCatalog.entry(forMainFile: folderSecond)!.id, folderID: nil)
        inPlaceStore.importFolder(at: folderImportBase, into: nil, assignFolder: false)
        check(inPlaceCatalog.entry(forMainFile: folderMain)?.folderID == importFolder.id
            && inPlaceCatalog.entry(forMainFile: folderSecond)?.folderID == nil,
              "opening a folder without a target keeps each document's existing library folder")

        let singleFolderBase = inPlaceBase.appendingPathComponent("Single Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: singleFolderBase, withIntermediateDirectories: true)
        let singleMain = singleFolderBase.appendingPathComponent("single.tex")
        try "% !TeX root = single.tex\n\\documentclass{article}\n\\begin{document}\nSingle\n\\end{document}\n"
            .write(to: singleMain, atomically: true, encoding: .utf8)
        let singleImported = inPlaceStore.importFolder(at: singleFolderBase, into: importFolder.id)
        check(singleImported.count == 1 && singleImported[0].folderID == importFolder.id,
              "a folder with one declared main document imports it into the target folder")
        check(inPlaceStore.root == singleMain.standardizedFileURL && inPlaceStore.projectNamePrompt == nil,
              "a single main document is opened without a naming prompt")

        let unmarkedFolderBase = inPlaceBase.appendingPathComponent("Unmarked Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: unmarkedFolderBase, withIntermediateDirectories: true)
        try "\\documentclass{article}\n\\begin{document}\nUnmarked\n\\end{document}\n"
            .write(to: unmarkedFolderBase.appendingPathComponent("unmarked.tex"), atomically: true, encoding: .utf8)
        var unmarkedErrors: [String] = []
        inPlaceStore.errorAlertHandler = { title, _ in unmarkedErrors.append(title) }
        let unmarkedImported = inPlaceStore.importFolder(at: unmarkedFolderBase, into: importFolder.id)
        check(unmarkedImported.isEmpty && unmarkedErrors == ["No Main File Found"],
              "a folder without any root comment reports that no main file was found")
        inPlaceStore.errorAlertHandler = nil
        inPlaceStore.finishClosing()

        // MARK: Library sidebar expansion persistence

        let expansionSuite = "QuillTeX.LibrarySidebarExpansionTests.\(UUID().uuidString)"
        let expansionDefaults = UserDefaults(suiteName: expansionSuite)!
        defer { expansionDefaults.removePersistentDomain(forName: expansionSuite) }
        let firstExpandedFolder = UUID()
        let collapsedFolder = UUID()
        let newFolder = UUID()
        let librarySidebarExpansion = LibrarySidebarExpansion(defaults: expansionDefaults)
        librarySidebarExpansion.initializeIfNeeded(folderIDs: [firstExpandedFolder, collapsedFolder])
        check(librarySidebarExpansion.state.initialized
            && librarySidebarExpansion.state.expandedFolderIDs == [firstExpandedFolder, collapsedFolder]
            && librarySidebarExpansion.state.unsortedExpanded
            && librarySidebarExpansion.state.foldersExpanded,
              "first use expands every library folder")
        librarySidebarExpansion.setFolderExpanded(firstExpandedFolder, false)
        librarySidebarExpansion.setUnsortedExpanded(false)
        librarySidebarExpansion.setFoldersExpanded(false)
        let restoredExpansion = LibrarySidebarExpansion(defaults: expansionDefaults)
        check(restoredExpansion.state.expandedFolderIDs == [collapsedFolder]
            && !restoredExpansion.state.unsortedExpanded
            && !restoredExpansion.state.foldersExpanded,
              "library sidebar expansion survives returning home and relaunching")
        restoredExpansion.initializeIfNeeded(folderIDs: [firstExpandedFolder, collapsedFolder, newFolder])
        check(restoredExpansion.state.expandedFolderIDs == [collapsedFolder],
              "revisiting the library does not re-expand collapsed folders")
        restoredExpansion.expandFolders([newFolder])
        check(restoredExpansion.state.expandedFolderIDs == [collapsedFolder, newFolder],
              "a newly created folder can be revealed in the saved state")

        let documentSortMenu = librarySortMenuOrders(showsAdded: true, showsKind: true, active: .added)
        check(documentSortMenu.contains(.added)
            && documentSortMenu.filter { $0 == .added }.count == 1,
              "the document sort menu offers the Added order exactly once")
        check(!documentSortMenu.contains(.manual) && documentSortMenu.contains(.kind),
              "the library sort menu includes Kind and omits Manual")
        check(!librarySortMenuOrders(showsAdded: true, showsKind: true, active: .manual).contains(.manual),
              "an old Manual choice cannot add Manual to the browser menu")
        let fallbackSortMenu = librarySortMenuOrders(showsAdded: false, showsKind: false, active: .added)
        check(fallbackSortMenu.contains(.added),
              "the active sort is never missing from the sort menu")

        let syncSuite = "QuillTeX.SyncSettingsTests.\(UUID().uuidString)"
        let syncDefaults = UserDefaults(suiteName: syncSuite)!
        defer { syncDefaults.removePersistentDomain(forName: syncSuite) }
        let syncSettings = SyncSettings(defaults: syncDefaults)
        check(syncSettings.isEnabled, "sync remains enabled by default")
        syncSettings.account = "test@example.com"
        syncSettings.isEnabled = false
        let restoredSyncSettings = SyncSettings(defaults: syncDefaults)
        check(!restoredSyncSettings.isEnabled && restoredSyncSettings.account == "test@example.com",
              "disabling sync survives relaunch and preserves its account")
        restoredSyncSettings.isEnabled = true
        check(SyncSettings(defaults: syncDefaults).isEnabled, "re-enabling sync also survives relaunch")

        // MARK: Template tabs stay template editor pages

        let templateRoot = directory.appendingPathComponent("TemplateTabs", isDirectory: true)
        try FileManager.default.createDirectory(at: templateRoot, withIntermediateDirectories: true)
        let templateLibrary = DocumentLibrary(directory: templateRoot.appendingPathComponent("Library"),
                                              bundledTemplatesDirectory: URL(fileURLWithPath: "QuillTeX/Project/bundled_templates"))
        let templateCatalog = DocumentCatalog(directory: templateRoot.appendingPathComponent("Catalog"))
        let templateStore = ProjectStore(library: templateLibrary, catalog: templateCatalog, maintainsRootDirectives: true)
        let templateURL = templateLibrary.templatesDirectory.appendingPathComponent("my-notes.tex")
        let templateSource = "\\section{Template body}\n"
        try templateSource.write(to: templateURL, atomically: true, encoding: .utf8)
        var templateFilesBefore: [URL: Data] = [:]
        for file in try FileManager.default.contentsOfDirectory(at: templateLibrary.templatesDirectory, includingPropertiesForKeys: nil)
        where file.pathExtension == "tex" {
            templateFilesBefore[file.standardizedFileURL] = try Data(contentsOf: file)
        }
        let template = DocumentTemplate(url: templateURL)
        templateStore.openProject(documentA, explicitRoot: true)
        templateStore.openTemplate(template, inNewTab: true)
        check(templateStore.root == templateURL && templateStore.isEditingTemplate, "a template opens as its own editor tab")
        check(templateStore.paneMode == .editor && templateStore.sidebarPage == .library,
              "a template tab edits without a preview")
        check(try! String(contentsOf: templateURL, encoding: .utf8) == templateSource,
              "opening a template never writes a root directive")
        check(templateFilesBefore.allSatisfy { url, data in (try? Data(contentsOf: url)) == data },
              "opening a template leaves every template file on disk untouched")
        let templateTab = templateStore.tabs.first { $0.isTemplate }!
        let templateDoc = templateStore.activeDocument!
        templateDoc.text += "\nUnsaved template draft\n"
        let tabDocATab = templateStore.tabs.first { $0.path?.standardizedFileURL == documentA.standardizedFileURL }!
        templateStore.activateTab(tabDocATab)
        check(templateStore.root == documentA && !templateStore.isEditingTemplate, "a document tab takes over from the template editor")
        templateStore.activateTab(templateTab)
        check(templateStore.root == templateURL && templateStore.isEditingTemplate,
              "reactivating a template tab does not treat Templates as a project")
        check(templateStore.paneMode == .editor && templateStore.sidebarPage == .library,
              "reactivation returns to the template editor pane")
        check(try! String(contentsOf: templateURL, encoding: .utf8) == templateSource,
              "reactivating a template tab never writes root directives into Templates")
        check(templateFilesBefore.allSatisfy { url, data in (try? Data(contentsOf: url)) == data },
              "reactivating a template tab leaves every template file on disk untouched")
        check(!templateLibrary.recents.contains { $0.url.standardizedFileURL == templateURL.standardizedFileURL },
              "templates are not added to recent documents")
        check(templateCatalog.entry(forMainFile: templateURL) == nil,
              "templates are not linked into the document library")
        check(templateStore.activeDocument?.text == templateDoc.text,
              "the template tab keeps its unsaved draft across tab switches")
        print("PASS: \(checks) editor and document assertions")
    }
}
