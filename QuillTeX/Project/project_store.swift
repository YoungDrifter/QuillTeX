import AppKit
import SwiftUI
import UniformTypeIdentifiers
import Combine
import PDFKit

@MainActor
final class SourceDocument: ObservableObject, Identifiable {
    let id = UUID()
    @Published var url: URL
    @Published var text: String
    @Published var savedText: String
    var diskText: String
    var selection = NSRange(location: 0, length: 0)
    var scrollOrigin = NSPoint.zero
    var restoresEditorPosition = false
    var pendingHighlightedLine: Int?
    var hasMarkedText = false
    let undoManager = UndoManager()
    private var undoObservers: [NSObjectProtocol] = []
    var editorSurface: EditorSurface?
    var isDirty: Bool {
        let current = text as NSString, saved = savedText as NSString
        return current.length != saved.length || !current.isEqual(to: savedText)
    }
    init(url: URL, text: String) {
        self.url = url; self.text = text; self.savedText = text; self.diskText = text
        for name in [Notification.Name.NSUndoManagerDidCloseUndoGroup, Notification.Name.NSUndoManagerDidUndoChange,
                     Notification.Name.NSUndoManagerDidRedoChange] {
            undoObservers.append(NotificationCenter.default.addObserver(forName: name, object: undoManager, queue: .main) { [weak self] _ in
                self?.objectWillChange.send()
            })
        }
    }
    deinit { undoObservers.forEach(NotificationCenter.default.removeObserver) }
}

enum SidebarMode: String, CaseIterable, Identifiable {
    case structure = "Structure", tex = "TeX", folder = "Folder", result = "Result"
    var id: String { rawValue }
    var icon: String {
        switch self { case .structure: "doc.text"; case .tex: "doc.on.doc"; case .folder: "folder"; case .result: "exclamationmark.triangle" }
    }
}
enum SidebarPage: String, CaseIterable, Identifiable {
    /// The document library page: New / Open plus All Docs, Starred, Folders and Tags.
    case library = "Library"
    /// The project navigation page currently shown by Structure / TeX / Folder / Result.
    case structure = "Structure"
    var id: String { rawValue }
}

enum PaneMode: Int, CaseIterable { case editor, split, preview }
struct EditorLocation: Equatable { var url: URL; var offset: Int }

/// One tab in the window. A tab with no path is the New Tab page; opening a
/// document from it turns that tab into the document tab.
struct WorkspaceTab: Identifiable, Equatable {
    let id: UUID
    var path: URL?
    var title: String
    var isSettings: Bool
    /// A library page tab (home / All Documents / Unsorted) — not a document itself.
    var isLibrary: Bool
    var selection: LibrarySelection?
    /// Editing a template file: a normal text editor, no preview and no compile.
    var isTemplate: Bool
    /// The single library home tab. Its section changes between All Documents,
    /// Starred and Templates in place instead of opening one tab per section.
    var isHome: Bool
    init(id: UUID = UUID(), path: URL?, title: String, isSettings: Bool = false,
         isLibrary: Bool = false, selection: LibrarySelection? = nil,
         isTemplate: Bool = false, isHome: Bool = false) {
        self.id = id
        self.path = path
        self.title = title
        self.isSettings = isSettings
        self.isLibrary = isLibrary
        self.selection = selection
        self.isTemplate = isTemplate
        self.isHome = isHome
    }
    /// The transient New Tab page is a tab whose content is replaced by the next
    /// document, folder or section the user opens from it.
    var isNewTabPage: Bool { path == nil && !isSettings && !isLibrary }
}

/// A project's build outlives the tab that started it. Each workspace root keeps
/// one controller, its edit/build revisions and its stale-PDF flag while another
/// tab is in front, so switching tabs never cancels a running compile.
@MainActor
private final class ProjectBuildSlot {
    let root: URL
    let controller = BuildController()
    var editRevision = 0
    var buildRevision = 0
    var previewIsOutdated = false
    /// True once this controller has run in this window, so a restored session's
    /// old "outdated" flag does not overwrite a fresher background result.
    var didBuild = false
    var subscribers: [AnyCancellable] = []
    init(root: URL) { self.root = root }
}

@MainActor
final class ProjectStore: ObservableObject {
    let library: DocumentLibrary
    /// The user's document library. The app injects the shared catalog; tests leave it
    /// nil so opening a project never writes to the user's library.
    var catalog: DocumentCatalog?
    /// Typesetting is per project. The active tab's controller is exposed as
    /// `build`; controllers for background tabs keep running in `buildSlots`.
    private let idleBuild = BuildController()
    private var buildSlots: [URL: ProjectBuildSlot] = [:]
    private var activeBuildSlot: ProjectBuildSlot?
    var build: BuildController { activeBuildSlot?.controller ?? idleBuild }
    let sessionStore: WorkspaceSessionStore
    private var sessionTask: Task<Void, Never>?
    private var restoringSession = false
    private var sessionClosed = false
    private var retiredSessionRoots: Set<URL> = []
    private var buildObservers: [AnyCancellable] = []
    private let indexCache = ProjectIndexCache()
    private var indexWorker: Task<ProjectIndex, Never>?
    private var syncTask: Task<Void, Never>?
    private var editRevision: Int {
        get { activeBuildSlot?.editRevision ?? 0 }
        set { activeBuildSlot?.editRevision = newValue }
    }
    private var buildRevision: Int {
        get { activeBuildSlot?.buildRevision ?? 0 }
        set { activeBuildSlot?.buildRevision = newValue }
    }
    private(set) var previewIsOutdated: Bool {
        get { activeBuildSlot?.previewIsOutdated ?? false }
        set {
            guard activeBuildSlot?.previewIsOutdated != newValue else { return }
            activeBuildSlot?.previewIsOutdated = newValue
            objectWillChange.send()
        }
    }
    private let maintainsRootDirectives: Bool
    private var maintainingRootDirectives = false
    private var pendingRootDirectives: Set<URL> = []
    var sourceDirectory: URL?
    /// The sidebar width is window chrome rather than document state: the last
    /// width the user dragged is kept as an app-wide preference so it survives
    /// relaunch, including on the All Documents page where no project is open.
    static let sidebarWidthDefaultsKey = "workspace.sidebarWidth"
    static let defaultSidebarWidth: Double = 248
    static func clampedSidebarWidth(_ width: Double) -> Double {
        width.isFinite ? min(400, max(180, width)) : defaultSidebarWidth
    }
    @Published var sidebarWidth: Double = defaultSidebarWidth
    @Published var editorFraction: Double = 0.5
    @Published var pdfReadingState: PDFReadingState?
    @Published var syncStatusMessage: String?
    @Published var recoveryMessage: String?
    private let defaults: UserDefaults
    init(library: DocumentLibrary? = nil, catalog: DocumentCatalog? = nil,
         maintainsRootDirectives: Bool = true, defaults: UserDefaults = .standard) {
        self.maintainsRootDirectives = maintainsRootDirectives
        self.catalog = catalog
        let library = library ?? .shared
        self.library = library
        self.defaults = defaults
        let savedWidth = defaults.object(forKey: Self.sidebarWidthDefaultsKey) as? Double
        sidebarWidth = Self.clampedSidebarWidth(savedWidth ?? Self.defaultSidebarWidth)
        sessionStore = WorkspaceSessionStore(directory: library.directory.appendingPathComponent("WorkspaceSessions"))
        catalog?.$entries.dropFirst().sink { [weak self] entries in
            self?.updateProjectTitles(from: entries)
        }.store(in: &buildObservers)
        BuildSettings.shared.$outputDirectory.dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.updateFileMonitoring()
                self?.checkExternalChanges()
            }
        }.store(in: &buildObservers)
    }
    @Published var projectNamePrompt: QuillPromptRequest?

    /// The New Document dialog.
    @Published var showNewDocument = false
    /// Open tabs in this window; a nil path is the New Tab page.
    @Published var tabs: [WorkspaceTab] = []
    @Published var activeTabID: UUID? {
        didSet {
            guard oldValue != activeTabID else { return }
            synchronizeTabVisibility()
        }
    }
    /// The library surface is showing while the window's tabs stay open.
    @Published var showingLibrary = true
    /// The Settings tab is showing in the window content.
    @Published var showingSettings = false
    /// Which library view the browser is showing.
    @Published var librarySelection: LibrarySelection = .all
    /// Last section shown by the home tab. Switching to a document or folder folds
    /// the home tab away; the next home visit returns to this section.
    @Published private(set) var homeSelection: LibrarySelection = .all
    /// Library folder the next New Document sheet should file the document into.
    @Published var pendingNewDocumentFolder: UUID?
    /// Template editing must not write root directives, catalog links or builds.
    private var openingTemplate = false
    private var paneModeBeforeTemplate: PaneMode?
    /// Display title of `librarySelection`, mirrored in the library top strip.
    @Published var libraryLocationTitle: String = "All Documents"
    /// Which of the two sliding sidebar pages is visible.
    @Published var sidebarPage: SidebarPage = .library
    @Published var root: URL? { didSet { updateFileMonitoring() } }
    @Published var documents: [SourceDocument] = [] { didSet { updateFileMonitoring() } }
    @Published var activeID: UUID?
    @Published var index = ProjectIndex()
    /// TeX Project is a native part of the editor now.
    var texProjectEnabled: Bool { true }
    @Published var sidebarMode: SidebarMode = .structure {
        didSet { if sidebarMode == .tex && !texProjectEnabled { sidebarMode = .folder } }
    }
    @Published var sidebarVisible = true
    @Published var paneMode: PaneMode = .split
    @Published private(set) var splitLayoutVersion = 0
    func showEditorAndPDF() {
        // Clicking the split button (from either single pane or with an
        // off-centre divider) asks for the two panes to be equal again. The split
        // controller still ignores a click when the divider is already at 50/50,
        // so an already-even layout never nudges by a pixel.
        paneMode = .split
        splitLayoutVersion += 1
    }
    /// Set by the window hook: full screen hides the window controls, so the top bar moves over.
    @Published var isFullScreen = false
    @Published var selectedNodes: [SidebarMode: String] = [:]
    /// Only explicitly opened branches expand; newly indexed branches start collapsed.
    @Published var expandedNodes: Set<String> = []
    @Published var selectedFolder: URL?
    struct SidebarNameEdit {
        enum Kind: Equatable { case file, folder, rename }
        let id = UUID()
        let kind: Kind
        let parent: URL
        let originalURL: URL?
        let defaultName: String
        var text: String
        var error: String?
        var isCreation: Bool { originalURL == nil }
        var placeholderID: String { "pending-name:" + id.uuidString }
    }
    @Published var sidebarNameEdit: SidebarNameEdit?
    private var committingSidebarName = false

    @Published var isIndexing = false
    /// macOS blocks reads in protected folders (Desktop, Documents, Downloads) unless
    /// the app holds a matching privacy grant. Ad-hoc builds lose it on every rebuild.
    @Published var needsFolderAccess = false
    @Published var showBuildSettings = false
    @Published var history: [EditorLocation] = []
    @Published var historyPosition = -1
    var activeDocument: SourceDocument? { documents.first { $0.id == activeID } }
    var directory: URL? { root?.deletingLastPathComponent() }
    var canGoBack: Bool { historyPosition > 0 }
    var canGoForward: Bool { historyPosition >= 0 && historyPosition < history.count - 1 }
    private var accessPromptedFor: URL?
    private var autoCompileTask: Task<Void, Never>?
    private var indexTask: Task<Void, Never>?
    private var includePromotionTask: Task<Void, Never>?
    private var includeSignatures: [URL: Set<String>] = [:]
    private var generation = 0
    private var checkingExternal = false
    private var externalCheckPending = false
    weak var window: NSWindow? { didSet { updateFileMonitoring() } }
    private let fileMonitor = ProjectFileMonitor()
    private var observedPDFData: Data?
    enum ExternalChangeChoice { case keepMine, useExternal }
    /// The same decision is used by live updates and the save preflight.
    var externalChangeDecision: ((SourceDocument) -> ExternalChangeChoice)?
    /// Tests replace the modal close confirmation so a headless run can tell a
    /// real close intent apart from an ordinary tab switch.
    var closeConfirmationHandler: (([SourceDocument]) -> Bool)?
    /// Tests capture modal errors instead of blocking the run with an alert.
    var errorAlertHandler: ((String, String) -> Void)?

    // MARK: - Per-project builds

    /// Return the slot for a workspace root, creating and observing it on first
    /// use. The controller runs independently of whichever tab is visible.
    private func buildSlot(for root: URL) -> ProjectBuildSlot {
        let key = root.standardizedFileURL
        if let existing = buildSlots[key] { return existing }
        let slot = ProjectBuildSlot(root: key)
        buildSlots[key] = slot
        observe(slot)
        return slot
    }

    /// Make a project's build controller the one shown by the preview, Result
    /// pane and compile controls. The previous controller is deliberately left
    /// alone so its compile keeps running.
    private func activateBuild(for root: URL) {
        let slot = buildSlot(for: root)
        guard activeBuildSlot !== slot else { return }
        activeBuildSlot = slot
        if !slot.controller.status.isRunning, let pdf = slot.controller.pdfURL {
            observedPDFData = try? Data(contentsOf: pdf)
        }
        objectWillChange.send()
    }

    private func observe(_ slot: ProjectBuildSlot) {
        let controller = slot.controller
        // Mirror only the controller state the UI reads. Forwarding every
        // objectWillChange would redraw the whole workspace for each log poll.
        controller.$status.dropFirst().sink { [weak self, weak slot] status in
            guard let self, let slot else { return }
            if case .idle = status {} else { slot.didBuild = true }
            if status.isRunning {
                slot.buildRevision = controller.activeSourceRevision ?? slot.editRevision
            }
            if case .succeeded = status {
                slot.previewIsOutdated = slot.buildRevision != slot.editRevision
                // A build refreshes the .toc, which now feeds the outline for
                // custom environments that write their own TOC entries.
                if self.activeBuildSlot === slot { self.refreshIndex(immediate: true) }
            }
            self.forwardBuildChange(from: slot)
        }.store(in: &slot.subscribers)
        controller.$diagnostics.sink { [weak self, weak slot] diagnostics in
            guard let self, let slot else { return }
            guard self.activeBuildSlot === slot else { return }
            for document in self.documents { document.editorSurface?.updateDiagnostics(diagnostics) }
            self.objectWillChange.send()
        }.store(in: &slot.subscribers)
        controller.$pdfVersion.dropFirst().sink { [weak self, weak slot] _ in
            guard let self, let slot, self.activeBuildSlot === slot else { return }
            self.syncTask?.cancel()
            self.syncStatusMessage = nil
            self.observedPDFData = controller.pdfURL.flatMap { try? Data(contentsOf: $0) }
            self.updateFileMonitoring()
            self.objectWillChange.send()
        }.store(in: &slot.subscribers)
        controller.$stepProgress.dropFirst().sink { [weak self, weak slot] _ in
            guard let self, let slot else { return }
            self.forwardBuildChange(from: slot)
        }.store(in: &slot.subscribers)
        controller.$selectedDiagnosticID.dropFirst().sink { [weak self, weak slot] _ in
            guard let self, let slot else { return }
            self.forwardBuildChange(from: slot)
        }.store(in: &slot.subscribers)
        controller.$highlight.dropFirst().sink { [weak self, weak slot] _ in
            guard let self, let slot else { return }
            self.forwardBuildChange(from: slot)
        }.store(in: &slot.subscribers)
    }

    private func forwardBuildChange(from slot: ProjectBuildSlot) {
        guard activeBuildSlot === slot else { return }
        objectWillChange.send()
    }

    /// Forget a project's controller after its last tab closes, cancelling any
    /// run it still owns. Its output files stay on disk.
    private func discardBuild(for root: URL) {
        guard let slot = buildSlots.removeValue(forKey: root.standardizedFileURL) else { return }
        slot.subscribers.forEach { $0.cancel() }
        slot.subscribers = []
        slot.controller.cancel()
        if activeBuildSlot === slot {
            activeBuildSlot = nil
            objectWillChange.send()
        }
    }

    private func discardAllBuilds() {
        let slots = Array(buildSlots.values)
        buildSlots.removeAll()
        activeBuildSlot = nil
        for slot in slots {
            slot.subscribers.forEach { $0.cancel() }
            slot.subscribers = []
            slot.controller.cancel()
        }
        idleBuild.cancel()
    }

    /// Keep a project's running build attached after its main file is renamed.
    private func migrateBuildSlot(from old: URL, to new: URL) {
        let old = old.standardizedFileURL, new = new.standardizedFileURL
        guard old != new, let slot = buildSlots.removeValue(forKey: old) else { return }
        buildSlots[new] = slot
    }

    private func updateFileMonitoring() {
        guard window != nil, root != nil, !sessionClosed else { fileMonitor.stop(); return }
        var urls = Set(documents.map(\.url))
        if let pdf = expectedPDF { urls.insert(pdf) }
        if let pdf = build.pdfURL { urls.insert(pdf) }
        fileMonitor.watch(urls) { [weak self] in self?.checkExternalChanges() }
    }

    var previewStatusText: String? {
        guard build.pdfURL != nil else { return nil }
        if build.status.isRunning { return "Compiling · showing the previous PDF" }
        if case .failed = build.status { return "Build failed · showing the last available PDF" }
        if previewIsOutdated { return "PDF is awaiting compilation" }
        return nil
    }

    func updatePDFReadingState(_ state: PDFReadingState) {
        pdfReadingState = state
        scheduleSessionSave()
    }
    /// Store the width dragged in either the library page or a document. It is
    /// shared by every window and restored at launch before any project opens.
    func setSidebarWidth(_ width: Double) {
        let clamped = Self.clampedSidebarWidth(width)
        guard clamped != sidebarWidth else { return }
        sidebarWidth = clamped
        defaults.set(clamped, forKey: Self.sidebarWidthDefaultsKey)
    }

    func scheduleSessionSave() {
        guard !restoringSession, !sessionClosed, root != nil else { return }
        sessionTask?.cancel()
        sessionTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            self?.persistSession()
        }
    }
    func persistSession(includeDrafts: Bool = true, force: Bool = false) {
        guard !restoringSession, let root else { return }
        sessionTask?.cancel()
        guard !includeDrafts || force || !documents.contains(where: { $0.hasMarkedText }) else { return }
        let previous = force && includeDrafts ? (sessionStore.load(root: root) ?? retiredSessionRoots.first.flatMap { sessionStore.load(root: $0) }) : nil
        let state = WorkspaceSession(rootPath: root.path, documents: documents.map { document in
            if includeDrafts, document.hasMarkedText, let saved = previous?.documents.first(where: { $0.path == document.url.path }) { return saved }
            let hasDraft = includeDrafts && document.isDirty && !document.hasMarkedText
            return WorkspaceSession.Document(path: document.url.path,
                selectionLocation: document.selection.location, selectionLength: document.selection.length,
                scrollX: document.scrollOrigin.x, scrollY: document.scrollOrigin.y,
                draft: hasDraft ? document.text : nil, savedText: hasDraft ? document.savedText : nil,
                diskText: hasDraft ? document.diskText : nil)
        }, activePath: activeDocument?.url.path, sidebarVisible: sidebarVisible, sidebarMode: sidebarMode.rawValue,
            paneMode: paneMode.rawValue, expandedNodes: Array(expandedNodes),
            sidebarWidth: sidebarWidth, pdf: pdfReadingState, pdfIsOutdated: previewIsOutdated,
            sourceDirectoryPath: sourceDirectory?.path)
        let retiring = Array(retiredSessionRoots.filter { $0 != root })
        sessionStore.save(state, retiringRoots: retiring) { [weak self] error in
            Task { @MainActor in
                if let error { self?.recoveryMessage = "Could not save recovery data: \(error)" }
                else { self?.retiredSessionRoots.subtract(retiring) }
            }
        }
    }
    func finishClosing() {
        sidebarNameEdit = nil
        persistSession(includeDrafts: false)
        sessionClosed = true
        sessionTask?.cancel()
        sessionStore.flush()
        indexTask?.cancel(); indexWorker?.cancel(); syncTask?.cancel(); autoCompileTask?.cancel()
        includePromotionTask?.cancel()
        discardAllBuilds()
        fileMonitor.stop()
    }
    private func restoreSession(_ state: WorkspaceSession?) {
        guard let state, state.rootPath == root?.path else { return }
        if let path = state.sourceDirectoryPath, let root {
            let base = URL(fileURLWithPath: path, isDirectory: true)
            if ProjectIndexer.isWithin(root, directory: base) { sourceDirectory = base }
        }
        var restored: [SourceDocument] = []
        for saved in state.documents {
            let url = URL(fileURLWithPath: saved.path).standardizedFileURL
            guard url.pathExtension.lowercased() == "tex", !restored.contains(where: { $0.url == url }) else { continue }
            let disk = try? String(contentsOf: url, encoding: .utf8)
            guard let text = saved.draft ?? disk else { continue }
            let document = documents.first(where: { $0.url == url }) ?? SourceDocument(url: url, text: text)
            document.text = text
            document.savedText = saved.draft == nil ? text : (saved.savedText ?? disk ?? "")
            document.diskText = saved.draft == nil ? (disk ?? text) : (saved.diskText ?? disk ?? "")
            let length = (text as NSString).length
            let location = min(max(0, saved.selectionLocation), length)
            document.selection = NSRange(location: location, length: min(max(0, saved.selectionLength), length - location))
            document.scrollOrigin = NSPoint(x: max(0, saved.scrollX), y: max(0, saved.scrollY))
            document.restoresEditorPosition = true
            restored.append(document)
        }
        if let main = documents.first(where: { $0.url == root }), !restored.contains(where: { $0.url == root }) { restored.insert(main, at: 0) }
        restored = restored.filter { $0.url == root } + restored.filter { $0.url != root }
        documents = restored
        activeID = restored.first(where: { $0.url.path == state.activePath })?.id ?? restored.first?.id
        sidebarVisible = state.sidebarVisible
        sidebarMode = state.sidebarMode == "Subfiles" ? .tex : (SidebarMode(rawValue: state.sidebarMode) ?? .structure)
        paneMode = PaneMode(rawValue: state.paneMode) ?? .split
        expandedNodes = Set(state.expandedNodes)
        // Sidebar width is an app-wide preference now. Adopt the width stored with
        // the session only while no app-wide value exists yet, so existing
        // projects keep their layout once after upgrading.
        if defaults.object(forKey: Self.sidebarWidthDefaultsKey) == nil {
            sidebarWidth = Self.clampedSidebarWidth(state.sidebarWidth)
        }
        // Every project opens with the editor and preview equal.
        editorFraction = 0.5
        pdfReadingState = state.pdf
        let restoredDirty = restored.contains { $0.isDirty }
        let sourcesChanged = sourcesAreNewerThanPDF(restored.map(\.url))
        if activeBuildSlot?.didBuild == true {
            // A background build may have finished after this session snapshot was
            // written; its controller is the fresher source of truth.
            previewIsOutdated = previewIsOutdated || restoredDirty || sourcesChanged
        } else {
            previewIsOutdated = state.pdfIsOutdated == true || restoredDirty || sourcesChanged
        }
        if restoredDirty { recoveryMessage = "Recovered unsaved edits. Save when you are ready." }
        window?.isDocumentEdited = restored.contains { $0.isDirty }
        refreshIndex(immediate: true)
    }

    func importTemplates() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "tex") ?? .plainText]
        panel.allowsMultipleSelection = true; panel.message = "Choose .tex files to add to your template library"; panel.prompt = "Add Templates"
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            do { try library.importTemplate(url) }
            catch { showError("Could Not Add Template", "\(url.lastPathComponent): \(error.localizedDescription)") }
        }
    }
    private var folderExpansionOrder: [URL] = []
    static func folderExpansionKey(_ url: URL) -> String { "Folder:folder:" + url.resolvingSymlinksInPath().standardizedFileURL.path }

    func isProjectRootFolder(_ url: URL) -> Bool {
        url.resolvingSymlinksInPath().standardizedFileURL.path == directory?.resolvingSymlinksInPath().standardizedFileURL.path
    }

    private func visibleExpandedFolder(_ url: URL) -> Bool {
        guard let directory, ProjectIndexer.isWithin(url, directory: directory),
              (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return false }
        var ancestor = url.resolvingSymlinksInPath().standardizedFileURL
        while true {
            if isProjectRootFolder(ancestor) { return true }
            guard expandedNodes.contains(Self.folderExpansionKey(ancestor)) else { return false }
            ancestor = ancestor.deletingLastPathComponent()
        }
    }

    var creationDirectory: URL? {
        guard let directory else { return nil }
        guard sidebarMode == .folder else { return directory }
        if let selectedFolder, visibleExpandedFolder(selectedFolder) { return selectedFolder }
        if let recent = folderExpansionOrder.reversed().first(where: visibleExpandedFolder) { return recent }
        // Restored workspaces have expansion state but no click history yet.
        let prefix = "Folder:folder:"
        return expandedNodes.filter { $0.hasPrefix(prefix) }
            .map { URL(fileURLWithPath: String($0.dropFirst(prefix.count))) }
            .filter(visibleExpandedFolder)
            .sorted { first, second in
                if first.pathComponents.count != second.pathComponents.count { return first.pathComponents.count > second.pathComponents.count }
                return first.path < second.path
            }.first ?? directory
    }

    func toggleFolder(_ url: URL) {
        let url = url.standardizedFileURL
        let key = Self.folderExpansionKey(url)
        if isProjectRootFolder(url) {
            selectedFolder = url; selectedNodes[.folder] = "folder:" + url.path
            return
        }
        if expandedNodes.contains(key) { expandedNodes.remove(key) }
        else {
            expandedNodes.insert(key)
            folderExpansionOrder.removeAll { $0 == url }
            folderExpansionOrder.append(url)
        }
        selectedFolder = url
        selectedNodes[.folder] = "folder:" + url.path
        scheduleSessionSave()
    }

    private func revealCreationParent(_ parent: URL) {
        guard let directory else { return }
        var ancestor = parent.standardizedFileURL
        while ProjectIndexer.isWithin(ancestor, directory: directory) {
            expandedNodes.insert(Self.folderExpansionKey(ancestor))
            if ancestor.path == directory.standardizedFileURL.path { break }
            ancestor = ancestor.deletingLastPathComponent()
        }
        folderExpansionOrder.removeAll { $0 == parent }
        folderExpansionOrder.append(parent)
        selectedFolder = parent
    }

    private func defaultSidebarName(folder: Bool, in parent: URL) -> String {
        let stem = folder ? "New Folder" : "Untitled"
        let suffix = folder ? "" : ".tex"
        var name = stem + suffix
        var number = 2
        while FileManager.default.fileExists(atPath: parent.appendingPathComponent(name).path) {
            name = stem + " " + String(number) + suffix; number += 1
        }
        return name
    }

    func beginSidebarCreation(folder: Bool, in parent: URL? = nil) {
        guard commitSidebarNameEdit(), let parent = parent ?? creationDirectory,
              let directory, ProjectIndexer.isWithin(parent, directory: directory) else { return }
        revealCreationParent(parent)
        sidebarMode = .folder
        let name = defaultSidebarName(folder: folder, in: parent)
        sidebarNameEdit = SidebarNameEdit(kind: folder ? .folder : .file, parent: parent,
            originalURL: nil, defaultName: name, text: name)
        selectedNodes[.folder] = sidebarNameEdit?.placeholderID
    }

    func beginSidebarRename(_ url: URL) {
        guard commitSidebarNameEdit(), let directory, ProjectIndexer.isWithin(url, directory: directory),
              FileManager.default.fileExists(atPath: url.path) else { return }
        sidebarNameEdit = SidebarNameEdit(kind: .rename, parent: url.deletingLastPathComponent(),
            originalURL: url, defaultName: url.lastPathComponent, text: url.lastPathComponent)
        // TeX and Folder rename in place; Structure/Result have no file rows,
        // so show the editor on the Folder page instead of doing nothing.
        if sidebarMode != .folder && sidebarMode != .tex { sidebarMode = .folder }
        selectedNodes[.folder] = "file:" + url.path
    }

    func updateSidebarName(_ text: String, id: UUID) {
        guard sidebarNameEdit?.id == id else { return }
        sidebarNameEdit?.text = text; sidebarNameEdit?.error = nil
    }

    @discardableResult
    func commitSidebarNameEdit(id: UUID? = nil) -> Bool {
        guard !committingSidebarName else { return true }
        guard let edit = sidebarNameEdit, id == nil || id == edit.id else { return true }
        committingSidebarName = true
        defer { committingSidebarName = false }
        var name = edit.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let extensionOnly = edit.kind != .folder && name == "." + (edit.defaultName as NSString).pathExtension
        if name.isEmpty || extensionOnly { name = edit.defaultName }
        do {
            if let original = edit.originalURL { _ = try renameProjectFile(original, to: name) }
            else {
                if name == edit.defaultName { name = defaultSidebarName(folder: edit.kind == .folder, in: edit.parent) }
                if edit.kind == .folder { _ = try createFolder(named: name, in: edit.parent) }
                else { _ = try createTeXFile(named: name, in: edit.parent) }
            }
            if sidebarNameEdit?.id == edit.id { sidebarNameEdit = nil }
            return true
        } catch {
            if sidebarNameEdit?.id == edit.id { sidebarNameEdit?.error = error.localizedDescription }
            return false
        }
    }

    func cancelSidebarNameEdit(id: UUID) {
        guard sidebarNameEdit?.id == id else { return }
        sidebarNameEdit = nil
    }

    func sidebarChildren(of node: NavigationNode) -> [NavigationNode] {
        guard node.kind == .folder, let edit = sidebarNameEdit, edit.isCreation,
              node.url?.resolvingSymlinksInPath().path == edit.parent.resolvingSymlinksInPath().path else { return node.children }
        let url = edit.parent.appendingPathComponent(edit.defaultName, isDirectory: edit.kind == .folder)
        return node.children + [NavigationNode(id: edit.placeholderID, title: edit.defaultName,
            kind: edit.kind == .folder ? .folder : .source, url: url)]
    }

    func sidebarIsNaming(_ node: NavigationNode) -> Bool {
        guard let edit = sidebarNameEdit else { return false }
        return edit.isCreation ? node.id == edit.placeholderID : node.url == edit.originalURL
    }

    @discardableResult
    func createTeXFile(named proposedName: String, in parent: URL) throws -> URL {
        let name = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0") else {
            throw ProjectError.message("Enter a file name without path separators.")
        }
        let filename = name.lowercased().hasSuffix(".tex") ? name : name + ".tex"
        let url = parent.appendingPathComponent(filename).standardizedFileURL
        try createSubfile(at: url)
        revealCreationParent(parent)
        selectedNodes[.folder] = "file:" + url.path
        scheduleSessionSave()
        return url
    }

    @discardableResult
    func createFolder(named name: String, in parent: URL) throws -> URL {
        guard let directory, !name.isEmpty, name != ".", name != "..",
              !name.contains("/"), !name.contains("\0"), ProjectIndexer.isWithin(parent, directory: directory) else {
            throw ProjectError.message("Choose a folder name and location inside the current project.")
        }
        let target = parent.appendingPathComponent(name, isDirectory: true).standardizedFileURL
        guard !FileManager.default.fileExists(atPath: target.path) else {
            throw ProjectError.message("A file or folder with this name already exists.")
        }
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        indexCache.invalidateInventory()
        revealCreationParent(parent)
        selectedNodes[.folder] = "folder:" + target.path
        refreshIndex(immediate: true)
        scheduleSessionSave()
        return target
    }

    /// Create and link a new child; leave the main document's edits unsaved and
    /// use its native editor so inserting the reference can be undone normally.
    func createSubfile(at url: URL) throws {
        guard let root, let directory, let main = documents.first(where: { $0.url == root }) else {
            throw ProjectError.message("Open a project before creating a subfile.")
        }
        let url = url.standardizedFileURL
        guard url.pathExtension.lowercased() == "tex", ProjectIndexer.isWithin(url, directory: directory) else {
            throw ProjectError.message("Choose a .tex file inside the current project folder.")
        }
        guard !main.hasMarkedText else {
            throw ProjectError.message("Finish the current input method composition before creating a subfile.")
        }
        let inputPath = Self.relativeFilePath(to: url, from: directory)
        guard inputPath.rangeOfCharacter(from: CharacterSet(charactersIn: "%#{}\\\r\n")) == nil else {
            throw ProjectError.message("Choose a file and folder name without %, #, braces, backslashes or line breaks so LaTeX can include it.")
        }
        let newline = main.text.contains("\r\n") ? "\r\n" : "\n"
        let rootPath = Self.relativeFilePath(to: root, from: url.deletingLastPathComponent())
        let source = "% !TeX root = \(rootPath)" + newline + newline
        try Data(source.utf8).write(to: url, options: .withoutOverwriting)
        indexCache.invalidateInventory()
        let offset = ProjectIndexer.matches(#"\\end\s*\{document\}"#, in: ProjectIndexer.masked(main.text)).last?.range.location
            ?? (main.text as NSString).length
        let ns = main.text as NSString
        let prefix = offset > 0 && ns.substring(with: NSRange(location: offset - 1, length: 1)) != "\n" ? newline : ""
        let insertion = prefix + "\\input{\(inputPath)}" + newline
        if let surface = main.editorSurface {
            surface.textView.undoManager?.beginUndoGrouping()
            surface.textView.breakUndoCoalescing()
            surface.textView.insertText(insertion, replacementRange: NSRange(location: offset, length: 0))
            surface.textView.breakUndoCoalescing()
            surface.textView.undoManager?.setActionName("Add Subfile")
            surface.textView.undoManager?.endUndoGrouping()
        } else {
            main.text = ns.replacingCharacters(in: NSRange(location: offset, length: 0), with: insertion)
            edited(main)
        }
        openSource(url, offset: (source as NSString).length)
        refreshIndex(immediate: true)
    }

    /// Only project sources participate; hidden/build folders, application data
    /// and symlinks leaving the project are never edited by metadata maintenance.
    private var projectTeXFiles: [URL] {
        guard let directory = sourceDirectory ?? directory, let enumerator = FileManager.default.enumerator(at: directory,
            includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return documents.map(\.url) }
        var files = Set(documents.map(\.url).filter { ProjectIndexer.isWithin($0, directory: directory) })
        // Other open main files are independent projects even when they share a
        // folder. They must not receive this project's root directive or be
        // rewritten as if they were subfiles.
        let otherProjectRoots = Set(tabs.compactMap(\.path).map(\.standardizedFileURL)
            .filter { $0 != root?.standardizedFileURL })
        for case let url as URL in enumerator {
            let standardized = url.standardizedFileURL
            if otherProjectRoots.contains(standardized) {
                enumerator.skipDescendants(); continue
            }
            if url.lastPathComponent == "build" || standardized == library.directory.standardizedFileURL
                || !ProjectIndexer.isWithin(url, directory: directory) {
                enumerator.skipDescendants(); continue
            }
            if url.pathExtension.lowercased() == "tex", (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) != true {
                files.insert(standardized)
            }
        }
        return files.sorted { $0.path < $1.path }
    }

    static func updatingRootDirective(in text: String, to path: String, replacingExisting: Bool) -> String {
        let newline = text.contains("\r\n") ? "\r\n" : "\n"
        let directive = "% !TeX root = " + path
        let literal = LaTeXHighlighter.spans(in: text).filter { $0.token == .verbatim }
        let matches = ProjectIndexer.matches(#"(?im)^(?:\x{FEFF})?[\t ]*(%[\t ]*![\t ]*tex[\t ]+root[\t ]*=[^\r\n]*)"#, in: text)
            .filter { match in !literal.contains { NSIntersectionRange($0.range, match.range).length > 0 } }
        if !matches.isEmpty {
            guard replacingExisting else { return text }
            let result = NSMutableString(string: text)
            for match in matches.reversed() { result.replaceCharacters(in: match.range(at: 1), with: directive) }
            return result as String
        }
        // Keep a UTF-8 BOM at the start of the file, before the new first line.
        if text.hasPrefix("\u{FEFF}") { return "\u{FEFF}" + directive + newline + text.dropFirst() }
        return directive + newline + text
    }

    /// The main file owns the project's root comment; files it actually includes
    /// become subfiles and are annotated too. Other files receive a comment only
    /// when the user moves them into Sub in the sidebar, or when their existing
    /// comment points at a main file that was renamed.
    func maintainProjectRootDirectives(replacingExisting: Bool, additionalFiles: [URL] = [],
                                       previousRoot: URL? = nil, pendingOnly: Bool = false) {
        guard maintainsRootDirectives, texProjectEnabled, !maintainingRootDirectives, let root else { return }
        maintainingRootDirectives = true
        defer { maintainingRootDirectives = false }
        let rootURL = root.standardizedFileURL
        var targets: Set<URL>
        var includedTargets: Set<URL> = []
        if pendingOnly {
            // An input-method composition deferred only the files that were
            // already targets; do not widen the maintenance pass afterwards.
            targets = pendingRootDirectives
            guard !targets.isEmpty else { return }
        } else {
            targets = [rootURL]
            // The main file's include graph defines its subfiles: files it
            // actually inputs become subfiles and receive their comment.
            let included = includedTeXFiles(from: rootURL, within: sourceDirectory ?? rootURL.deletingLastPathComponent())
            targets.formUnion(included)
            includedTargets = Set(included)
            if replacingExisting {
                for url in projectTeXFiles + additionalFiles {
                    let standardized = url.standardizedFileURL
                    guard standardized != rootURL, hasRootDirective(at: standardized) else { continue }
                    // A renamed main only follows comments that actually pointed at
                    // its previous path; unrelated projects sharing the folder keep
                    // their own root comments.
                    if let previousRoot, !declaresRoot(previousRoot, at: standardized) { continue }
                    targets.insert(standardized)
                }
            }
        }
        var failed: [String] = []
        for url in targets.sorted(by: { $0.path < $1.path }) {
            let document = documents.first { $0.url == url }
            if document?.hasMarkedText == true { pendingRootDirectives.insert(url); continue }
            pendingRootDirectives.remove(url)
            do {
                var disk = try String(contentsOf: url, encoding: .utf8)
                if let document, disk != document.diskText {
                    guard reconcile(document, with: disk) else { continue }
                    disk = try String(contentsOf: url, encoding: .utf8)
                }
                let path = Self.relativeFilePath(to: root, from: url.deletingLastPathComponent())
                // The main file always names itself, even after an explicit open
                // that bypassed a stale directive. Files in the include graph are
                // made subfiles deliberately, so an outdated comment is corrected.
                let replace = replacingExisting || url == rootURL || includedTargets.contains(url)
                let updated = Self.updatingRootDirective(in: disk, to: path, replacingExisting: replace)
                if updated != disk {
                    guard try String(contentsOf: url, encoding: .utf8) == disk else {
                        failed.append(url.lastPathComponent); continue
                    }
                    try updated.write(to: url, atomically: true, encoding: .utf8)
                }
                if let document {
                    let buffer = Self.updatingRootDirective(in: document.text, to: path, replacingExisting: replace)
                    document.savedText = updated; document.diskText = updated
                    applyMetadataText(buffer, to: document)
                }
            } catch { failed.append(url.lastPathComponent) }
        }
        if !failed.isEmpty { recoveryMessage = "Could not update main-file comments: " + failed.joined(separator: ", ") }
        if let text = maintenanceText(at: rootURL) {
            includeSignatures[rootURL] = Self.includeSignature(in: text)
        }
        indexCache.invalidateInventory()
        refreshIndex(immediate: true); scheduleSessionSave()
        objectWillChange.send(); window?.isDocumentEdited = documents.contains { $0.isDirty }
    }

    /// Check both the live buffer and the file on disk so an unsaved comment is
    /// not silently dropped when the main file moves.
    private func hasRootDirective(at url: URL) -> Bool {
        if let document = documents.first(where: { $0.url == url }),
           ProjectIndexer.rootDirective(in: document.text) != nil { return true }
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return false }
        return ProjectIndexer.rootDirective(in: text) != nil
    }

    private func declaresRoot(_ target: URL, at url: URL) -> Bool {
        let text: String
        if let document = documents.first(where: { $0.url == url }) { text = document.text }
        else {
            guard let disk = try? String(contentsOf: url, encoding: .utf8) else { return false }
            text = disk
        }
        guard let directive = ProjectIndexer.rootDirective(in: text) else { return false }
        let path = (directive as NSString).expandingTildeInPath
        return URL(fileURLWithPath: path, relativeTo: url.deletingLastPathComponent())
            .standardizedFileURL == target.standardizedFileURL
    }

    /// Follow `\input`, `\include`, `\subfile` and the import package's commands
    /// from the main document. Comments and verbatim blocks are masked out before
    /// scanning, and every discovered file is followed in turn so transitive
    /// includes also become subfiles.
    private func includedTeXFiles(from main: URL, within directory: URL) -> [URL] {
        var included: [URL] = []
        var seen = Set([main.standardizedFileURL])
        var pending = [main.standardizedFileURL]
        while let file = pending.popLast() {
            guard let text = maintenanceText(at: file) else { continue }
            let clean = ProjectIndexer.masked(text)
            for reference in Self.includeReferences(in: clean) {
                guard let url = resolveIncluded(reference.value, prefix: reference.prefix,
                                                from: file, within: directory),
                      seen.insert(url).inserted else { continue }
                included.append(url)
                pending.append(url)
            }
        }
        return included
    }

    /// The include commands that can bring another TeX file into the document.
    /// Values stay raw here; callers resolve them against the including file.
    private static func includeReferences(in clean: String) -> [(prefix: String, value: String)] {
        let ns = clean as NSString
        var references: [(prefix: String, value: String)] = []
        for match in ProjectIndexer.matches(#"\\(?:input|include|subfile)\*?\s*(?:\{([^{}]*)\}|([^\s{}%]+))"#, in: clean) {
            let range = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
            references.append(("", ns.substring(with: range).trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        for match in ProjectIndexer.matches(#"\\(?:import|subimport|inputfrom|subinputfrom)\*?\s*\{([^{}]*)\}\s*\{([^{}]*)\}"#, in: clean) {
            references.append((ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines),
                               ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        return references
    }

    /// Cheap enough to run after a typing pause: only files that mention an
    /// include command are masked and parsed, so prose edits do not rescan the
    /// whole include graph.
    private static func includeSignature(in text: String) -> Set<String> {
        guard text.contains("\\input") || text.contains("\\include") || text.contains("\\subfile")
                || text.contains("\\import") || text.contains("\\subimport")
                || text.contains("\\subinputfrom") else { return [] }
        return Set(includeReferences(in: ProjectIndexer.masked(text)).map { $0.prefix + "\u{1F}" + $0.value })
    }

    private func maintenanceText(at url: URL) -> String? {
        if let document = documents.first(where: { $0.url == url }) { return document.text }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    private func resolveIncluded(_ value: String, prefix: String, from file: URL,
                                 within directory: URL) -> URL? {
        guard !value.isEmpty, !value.contains("\\"), !value.contains("#") else { return nil }
        let bases: [URL]
        if prefix.isEmpty {
            // LaTeX also finds inputs from the project root when the file lives
            // in a subfolder.
            bases = [file.deletingLastPathComponent(), directory]
        } else {
            guard !prefix.contains("\\"), !prefix.contains("#") else { return nil }
            bases = [file.deletingLastPathComponent().appendingPathComponent(prefix)]
        }
        for base in bases {
            let candidate = (value.hasPrefix("/") ? URL(fileURLWithPath: value) : base.appendingPathComponent(value)).standardizedFileURL
            let variants = candidate.pathExtension.isEmpty ? [candidate.appendingPathExtension("tex")] : [candidate]
            if let found = variants.first(where: {
                $0.pathExtension.lowercased() == "tex"
                    && ProjectIndexer.isWithin($0, directory: directory)
                    && !$0.pathComponents.contains("build")
                    && FileManager.default.fileExists(atPath: $0.path)
            }) { return found.standardizedFileURL }
        }
        return nil
    }

    /// Register one minimal native edit, preserving existing undo and unsaved body
    /// text rather than reloading a dirty buffer wholesale.
    func applyMetadataText(_ text: String, to doc: SourceDocument, actionName: String = "Update Main File Comment") {
        guard text != doc.text else { return }
        let before = doc.text as NSString, after = text as NSString
        var prefix = 0, suffix = 0
        while prefix < min(before.length, after.length), before.character(at: prefix) == after.character(at: prefix) { prefix += 1 }
        if prefix > 0, prefix < before.length, (0xDC00...0xDFFF).contains(before.character(at: prefix)) { prefix -= 1 }
        while suffix < min(before.length, after.length) - prefix,
              before.character(at: before.length - suffix - 1) == after.character(at: after.length - suffix - 1) { suffix += 1 }
        if suffix > 0, (0xDC00...0xDFFF).contains(before.character(at: before.length - suffix)) { suffix -= 1 }
        let range = NSRange(location: prefix, length: before.length - prefix - suffix)
        let replacement = after.substring(with: NSRange(location: prefix, length: after.length - prefix - suffix))
        let oldSelection = doc.selection
        let delta = replacement.utf16.count - range.length
        let location = oldSelection.location >= NSMaxRange(range) ? oldSelection.location + delta : min(oldSelection.location, prefix)
        let selection = NSRange(location: max(0, location), length: min(oldSelection.length, max(0, after.length - location)))
        if let surface = doc.editorSurface {
            let scroll = surface.contentView.bounds.origin
            doc.undoManager.beginUndoGrouping()
            surface.textView.breakUndoCoalescing()
            surface.textView.insertText(replacement, replacementRange: range)
            surface.textView.breakUndoCoalescing()
            doc.undoManager.setActionName(actionName)
            doc.undoManager.endUndoGrouping()
            surface.textView.setSelectedRange(selection)
            surface.contentView.scroll(to: scroll); surface.reflectScrolledClipView(surface.contentView)
        } else { doc.text = text; doc.selection = selection }
    }

    static func relativeFilePath(to url: URL, from directory: URL) -> String {
        let target = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let base = directory.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        var common = 0
        while common < min(target.count, base.count), target[common] == base[common] { common += 1 }
        return (Array(repeating: "..", count: base.count - common) + target.dropFirst(common)).joined(separator: "/")
    }

    func relativePath(_ url: URL) -> String {
        guard let directory else { return url.lastPathComponent }
        let prefix = directory.path + "/"
        return url.path.hasPrefix(prefix) ? String(url.path.dropFirst(prefix.count)) : url.path
    }
    func showError(_ title: String, _ message: String) {
        if let errorAlertHandler { errorAlertHandler(title, message); return }
        QuillDialogCenter.shared.showAlert(title, message)
    }
    // MARK: - Document library

    /// Open a document chosen in the library. The sidebar flips to the project page
    /// only once the document actually became the workspace root.
    func openLibraryEntry(_ entry: LibraryEntry, inNewTab: Bool = false) {
        let entry = catalog?.entry(id: entry.id) ?? entry
        if let catalog, catalog.isMissing(entry) {
            catalog.removeEntry(entry.id)
            return
        }
        guard FileManager.default.fileExists(atPath: entry.path) else {
            showError("Document Unavailable", "Could not access “\(entry.displayName)” at \(entry.path).")
            return
        }
        if entry.kind == .file {
            QuillToast.shared.show("Opened \(entry.displayName)")
        }
        requestOpenProject(entry.url, explicitRoot: true, newTab: inNewTab)
    }

    /// Folder action: choose a local .tex or a folder, file the result into this
    /// library folder and open it. A folder imports all of its main documents;
    /// subfiles stay grouped with their main file.
    func chooseDocumentForFolder(_ folderID: UUID?) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose a LaTeX file, or a folder of LaTeX documents, to open in this folder."
        panel.prompt = "Open"
        // Filtering the panel by the tex type also disables folders in NSOpenPanel.
        // Accept both here and reject a non-tex file after the user chooses.
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if Self.directoryExists(url) {
            importFolder(at: url, into: folderID, assignFolder: true)
        } else {
            importDocument(at: url, into: folderID)
        }
    }

    private static func directoryExists(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
            && isDirectory.boolValue
    }

    /// Find the main documents a folder declares through TeX root comments.
    ///
    /// A `% !TeX root = …` comment names its project's main file, so a subfile
    /// identifies its main even when that main has no comment of its own. Files
    /// without a root comment are not imported on their own: an unrelated folder
    /// of TeX fragments has no discoverable main document. Build folders, hidden
    /// files and symlinks leaving the folder are not part of the document set.
    static func mainDocuments(in folder: URL) -> [URL] {
        guard let walker = FileManager.default.enumerator(
            at: folder,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }
        var documents: [URL] = []
        var seen = Set<URL>()
        while let item = walker.nextObject() as? URL {
            if Task.isCancelled { break }
            let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true {
                walker.skipDescendants()
                continue
            }
            if values?.isDirectory == true {
                let name = item.lastPathComponent.lowercased()
                if name == "build" || name == ".build" || name == "node_modules" {
                    walker.skipDescendants()
                }
                continue
            }
            guard item.pathExtension.lowercased() == "tex",
                  let text = try? String(contentsOf: item, encoding: .utf8),
                  let directive = ProjectIndexer.rootDirective(in: text) else { continue }
            let path = (directive as NSString).expandingTildeInPath
            let declared = URL(fileURLWithPath: path, relativeTo: item.deletingLastPathComponent()).standardizedFileURL
            guard ProjectIndexer.isWithin(declared, directory: folder),
                  declared.pathExtension.lowercased() == "tex",
                  FileManager.default.fileExists(atPath: declared.path),
                  let resolved = try? resolveMainFile(declared).url,
                  ProjectIndexer.isWithin(resolved, directory: folder),
                  resolved.pathExtension.lowercased() == "tex",
                  FileManager.default.fileExists(atPath: resolved.path) else { continue }
            if seen.insert(resolved).inserted { documents.append(resolved) }
        }
        return documents.sorted { lhs, rhs in
            let lhsMain = lhs.lastPathComponent.lowercased() == "main.tex"
            let rhsMain = rhs.lastPathComponent.lowercased() == "main.tex"
            if lhsMain != rhsMain { return lhsMain }
            return lhs.path.localizedStandardCompare(rhs.path) == .orderedAscending
        }
    }

    /// Import every main document found in a folder. With `assignFolder` the
    /// documents are moved into the requested library folder; otherwise their
    /// existing folder assignment is preserved. The first main document is opened
    /// in the current tab.
    @discardableResult
    func importFolder(at url: URL, into folderID: UUID?, assignFolder: Bool = true,
                      newTab: Bool = false) -> [LibraryEntry] {
        let folder = url.standardizedFileURL
        guard Self.directoryExists(folder) else {
            importDocument(at: folder, into: folderID)
            return []
        }
        let roots = Self.mainDocuments(in: folder)
        guard !roots.isEmpty else {
            showError("No Main File Found",
                      "“\(folder.lastPathComponent)” does not contain a TeX root comment pointing to an existing main file. Open a file directly, or add % !TeX root = main.tex to the file that includes it.")
            return []
        }
        var imported: [LibraryEntry] = []
        for root in roots {
            guard let catalog else {
                imported.append(LibraryEntry(
                    path: root.path,
                    displayName: root.lastPathComponent == "main.tex"
                        ? root.deletingLastPathComponent().lastPathComponent
                        : root.deletingPathExtension().lastPathComponent))
                continue
            }
            do {
                let entry = try catalog.link(root)
                if assignFolder { catalog.setFolder(entry.id, folderID: folderID) }
                catalog.touch(entry.id)
                imported.append(catalog.entry(id: entry.id) ?? entry)
            } catch {
                // One unreadable document must not discard the rest of the folder.
                continue
            }
        }
        guard let first = imported.first else {
            showError("Could Not Add Documents",
                      "None of the documents in “\(folder.lastPathComponent)” could be added to the library.")
            return []
        }
        if imported.count == 1 {
            QuillToast.shared.show("Imported \(first.displayName)")
            requestOpenProject(first.url, explicitRoot: true, newTab: newTab)
        } else {
            // Several independent projects were found. Keep the current document
            // untouched and let the user pick one from the library.
            QuillToast.shared.show("Imported \(imported.count) documents from \(folder.lastPathComponent)")
        }
        return imported
    }

    /// Link a local document into the library, move it into `folderID`, and open
    /// it. Linking first means the filename prompt is skipped; the document is
    /// already part of the library by the time the project opens.
    func importDocument(at url: URL, into folderID: UUID?) {
        let url = url.standardizedFileURL
        guard url.pathExtension.lowercased() == "tex" else {
            showError("Choose a LaTeX File", "Select a file with the .tex extension.")
            return
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            showError("Document Not Found", "“\(url.lastPathComponent)” could not be found.")
            return
        }
        var linked: LibraryEntry?
        if let catalog {
            do {
                let entry = try catalog.link(url)
                catalog.setFolder(entry.id, folderID: folderID)
                catalog.touch(entry.id)
                linked = catalog.entry(id: entry.id) ?? entry
            } catch {
                showError("Could Not Add Document", error.localizedDescription)
                return
            }
        }
        openLibraryEntry(linked ?? LibraryEntry(path: url.path,
                                                displayName: url.deletingPathExtension().lastPathComponent))
    }

    // MARK: - Tabs and the library surface

    /// The home tab is the one tab that hosts All Documents, Starred and
    /// Templates. It remembers the last section and is folded back into the home
    /// button while another tab is active.
    static func isHomeSection(_ selection: LibrarySelection) -> Bool {
        switch selection {
        case .all, .starred, .templates: true
        default: false
        }
    }

    static func homeTitle(for selection: LibrarySelection) -> String {
        switch selection {
        case .starred: "Starred"
        case .templates: "Templates"
        default: "All Documents"
        }
    }

    /// Show the library home at the section it last displayed.
    func showLibraryPage() {
        showLibrary(selection: homeSelection, title: Self.homeTitle(for: homeSelection))
    }

    /// Show any library surface. All Documents, Starred and Templates update the
    /// single home tab in place; the other surfaces replace the active tab unless
    /// the caller explicitly asks for `inNewTab`, which always appends a tab so
    /// the same section or folder can live in several tabs at once.
    func showLibrary(selection: LibrarySelection, title: String, inNewTab: Bool = false) {
        showingSettings = false
        sidebarPage = .library
        if !inNewTab, Self.isHomeSection(selection) {
            homeSelection = selection
        }
        if inNewTab {
            // An explicit new tab is additive: never reuse or replace another tab.
            let tab = WorkspaceTab(path: nil, title: title, isLibrary: true, selection: selection)
            tabs.append(tab)
            activateTab(tab)
        } else if Self.isHomeSection(selection) {
            showHomeTab(selection: selection, title: title)
        } else if let existing = tabs.first(where: {
            $0.isLibrary && !$0.isHome && $0.selection == selection
        }) {
            // A folder or tag that is already open comes back instead of stacking
            // a duplicate tab; an explicit New Tab is the way to duplicate it.
            activateTab(existing)
        } else if let index = activeTabIndex, !tabs[index].isSettings {
            // Without an explicit new tab, the active tab becomes this library page.
            tabs[index].path = nil
            tabs[index].title = title
            tabs[index].isSettings = false
            tabs[index].isLibrary = true
            tabs[index].selection = selection
            tabs[index].isTemplate = false
            tabs[index].isHome = false
            activeTabID = tabs[index].id
        } else {
            let tab = WorkspaceTab(path: nil, title: title, isLibrary: true, selection: selection)
            tabs.append(tab)
            activeTabID = tab.id
        }
        showingLibrary = true
        librarySelection = selection
        libraryLocationTitle = title
    }

    private var activeTabIndex: Int? {
        activeTabID.flatMap { id in tabs.firstIndex { $0.id == id } }
    }

    /// Update the one home tab to a section, creating it at the head of the strip
    /// if the previous tab was folded away. The section is remembered even when
    /// the tab is not currently in the strip.
    private func showHomeTab(selection: LibrarySelection, title: String) {
        if let index = tabs.firstIndex(where: \.isHome) {
            tabs[index].path = nil
            tabs[index].title = title
            tabs[index].isSettings = false
            tabs[index].isLibrary = true
            tabs[index].selection = selection
            tabs[index].isTemplate = false
            activateTab(tabs[index])
            return
        }
        let tab = WorkspaceTab(path: nil, title: title, isLibrary: true,
                               selection: selection, isHome: true)
        tabs.insert(tab, at: 0)
        activateTab(tab)
    }

    /// Open the New Tab page as a tab. Opening a document from it turns that tab
    /// into the document tab instead of adding a second one.
    func showNewTabPage() {
        if let existing = tabs.first(where: \.isNewTabPage) {
            fadingTabIDs.remove(existing.id)
            activateTab(existing)
        } else {
            let tab = WorkspaceTab(path: nil, title: "New Tab")
            tabs.append(tab)
            activateTab(tab)
        }
        librarySelection = .newTab
        libraryLocationTitle = "New Tab"
        sidebarPage = .library
    }

    /// Tabs that are fading out in the top bar. The UI removes them after the
    /// 0.22s fade; keeping them in `tabs` until then lets every exit path
    /// (sidebar, menu, tab click) share the same non-squashing animation.
    @Published private(set) var fadingTabIDs: Set<UUID> = []

    /// A New Tab page is ephemeral: leaving it without creating or opening a
    /// document removes the tab, so the "+ New Tab" control comes back.
    private func discardUnusedNewTab() {
        guard let id = activeTabID,
              let tab = tabs.first(where: { $0.id == id }),
              tab.isNewTabPage else { return }
        fadingTabIDs.insert(tab.id)
    }

    /// Called by the top bar once the fade has finished.
    func finishFadingTab(_ id: UUID) {
        guard fadingTabIDs.contains(id) else { return }
        tabs.removeAll { $0.id == id }
        fadingTabIDs.remove(id)
        if activeTabID == id { activeTabID = tabs.last?.id }
    }

    /// The home tab folds back into the home icon whenever another tab becomes
    /// active. Its last section stays in `homeSelection` for the next visit.
    private func discardHomeTab() {
        guard tabs.contains(where: \.isHome) else { return }
        tabs.removeAll(where: \.isHome)
        if activeTabID == nil || !tabs.contains(where: { $0.id == activeTabID }) {
            activeTabID = tabs.last?.id
        }
    }

    /// Open Settings as a tab instead of a separate window.
    func openSettingsTab() {
        if let existing = tabs.first(where: \.isSettings) {
            activateTab(existing)
            return
        }
        let tab = WorkspaceTab(path: nil, title: "Settings", isSettings: true)
        if let index = activeTabIndex, tabs[index].isNewTabPage {
            tabs[index] = tab
        } else {
            tabs.append(tab)
        }
        activateTab(tab)
    }

    // MARK: - Tab activation and closing

    /// The active tab is the single source of truth for which surface is shown;
    /// no code path may leave a document tab active while the library is drawn.
    private func synchronizeTabVisibility() {
        guard let id = activeTabID, let tab = tabs.first(where: { $0.id == id }) else {
            showingLibrary = true
            showingSettings = false
            return
        }
        if tab.isSettings {
            showingSettings = true
            showingLibrary = false
        } else if tab.isLibrary {
            showingSettings = false
            showingLibrary = true
            if let selection = tab.selection {
                librarySelection = selection
                libraryLocationTitle = tab.title
            }
        } else if tab.path == nil {
            showingSettings = false
            showingLibrary = true
            librarySelection = .newTab
            libraryLocationTitle = "New Tab"
        } else {
            showingSettings = false
            showingLibrary = false
        }
    }

    func projectTitle(for path: URL) -> String {
        if !openingTemplate, let entry = catalog?.entry(forMainFile: path) {
            return entry.displayName
        }
        return path.deletingPathExtension().lastPathComponent
    }

    private func updateProjectTitles(from entries: [LibraryEntry]) {
        for index in tabs.indices where !tabs[index].isTemplate {
            guard let path = tabs[index].path?.standardizedFileURL.path,
                  let name = entries.first(where: { $0.path == path })?.displayName,
                  tabs[index].title != name else { continue }
            tabs[index].title = name
        }
        if !isEditingTemplate, let path = root?.standardizedFileURL.path,
           let name = entries.first(where: { $0.path == path })?.displayName {
            window?.title = "QuillTeX — \(name)"
        }
    }

    func requestRenameProject(_ main: URL) {
        guard let catalog else { return }
        projectNamePrompt = QuillPromptRequest(
            title: "Rename Project",
            message: main.deletingLastPathComponent().path,
            initial: projectTitle(for: main),
            placeholder: "Project Name",
            confirmTitle: "Rename"
        ) { [weak self] name in
            guard let name else { return }
            do {
                if let entry = catalog.entry(forMainFile: main) {
                    try catalog.rename(entry.id, to: name)
                } else {
                    try catalog.link(main, displayName: name)
                }
            } catch {
                self?.showError("Could Not Rename Project", error.localizedDescription)
            }
        }
    }

    /// Rename the file on disk, unlike `requestRenameProject` which only edits
    /// the library/tab display label.
    func requestRenameFile(_ url: URL) {
        guard let directory, ProjectIndexer.isWithin(url, directory: directory) else {
            showError("Could Not Rename File", "Choose a file inside this project.")
            return
        }
        let initial = url.deletingPathExtension().lastPathComponent
        let isMainFile = root?.standardizedFileURL == url.standardizedFileURL
            || catalog?.entry(forMainFile: url) != nil
        projectNamePrompt = QuillPromptRequest(
            title: isMainFile ? "Rename Main File" : "Rename File",
            message: url.deletingLastPathComponent().path,
            initial: initial,
            placeholder: "File Name",
            confirmTitle: "Rename"
        ) { [weak self] name in
            guard let name else { return }
            do { _ = try self?.renameProjectFile(url, to: name) }
            catch { self?.showError("Could Not Rename File", error.localizedDescription) }
        }
    }

    /// Give the document a tab. Without an explicit new tab the active tab is
    /// converted in place; reopening a document that already has a tab returns to
    /// that tab. An explicit New Tab always appends, which lets one document or
    /// folder live in several tabs at once.
    private func registerDocumentTab(for main: URL, inNewTab: Bool = false, asTemplate: Bool = false) {
        let title = asTemplate
            ? main.deletingPathExtension().lastPathComponent
            : projectTitle(for: main)
        let normalized = main.standardizedFileURL
        let matches = tabs.indices.filter { tabs[$0].path?.standardizedFileURL == normalized }

        if !inNewTab, !matches.isEmpty {
            let keepID: UUID
            if let active = activeTabID, let match = matches.first(where: { tabs[$0].id == active }) {
                keepID = tabs[match].id
            } else {
                keepID = tabs[matches[0]].id
            }
            discardUnusedNewTab()
            discardHomeTab()
            if let index = tabs.firstIndex(where: { $0.id == keepID }) {
                tabs[index].title = title
                tabs[index].isTemplate = asTemplate
            }
            activeTabID = keepID
            showingLibrary = false
            showingSettings = false
            sidebarPage = asTemplate ? .library : .structure
            return
        }

        if inNewTab {
            discardUnusedNewTab()
            discardHomeTab()
            let tab = WorkspaceTab(path: main, title: title, isTemplate: asTemplate)
            tabs.append(tab)
            activeTabID = tab.id
            showingLibrary = false
            showingSettings = false
            sidebarPage = asTemplate ? .library : .structure
            return
        }

        if let index = activeTabIndex, !tabs[index].isSettings {
            // No explicit new tab: the active page becomes the document tab.
            tabs[index].path = main
            tabs[index].title = title
            tabs[index].isSettings = false
            tabs[index].isLibrary = false
            tabs[index].selection = nil
            tabs[index].isTemplate = asTemplate
            tabs[index].isHome = false
            activeTabID = tabs[index].id
        } else {
            // Settings is a utility tab: opening a document from it leaves it open.
            discardUnusedNewTab()
            let tab = WorkspaceTab(path: main, title: title, isTemplate: asTemplate)
            tabs.append(tab)
            activeTabID = tab.id
            showingLibrary = false
            showingSettings = false
            sidebarPage = asTemplate ? .library : .structure
            return
        }
        showingLibrary = false
        showingSettings = false
        sidebarPage = asTemplate ? .library : .structure
    }

    /// Persist the current tab's draft before another tab or project takes over.
    /// Editors and build state are recreated when the user comes back.
    func prepareToLeaveCurrentTab() {
        guard root != nil else { return }
        persistSession(includeDrafts: true)
    }

    /// The tab surface a failed activation returns to. Opening a document replaces
    /// the buffers, so a failed open must not leave the window on a tab whose
    /// document never loaded.
    private struct TabActivationSnapshot {
        var tabs: [WorkspaceTab]
        var activeTabID: UUID?
        var showingLibrary: Bool
        var showingSettings: Bool
        var sidebarPage: SidebarPage
        var librarySelection: LibrarySelection
        var libraryLocationTitle: String
        var paneMode: PaneMode
        var paneModeBeforeTemplate: PaneMode?
    }

    private func tabActivationSnapshot() -> TabActivationSnapshot {
        TabActivationSnapshot(tabs: tabs, activeTabID: activeTabID, showingLibrary: showingLibrary,
            showingSettings: showingSettings, sidebarPage: sidebarPage, librarySelection: librarySelection,
            libraryLocationTitle: libraryLocationTitle, paneMode: paneMode,
            paneModeBeforeTemplate: paneModeBeforeTemplate)
    }

    private func restoreTabActivation(_ snapshot: TabActivationSnapshot, keepingTabs: Bool = false) {
        if !keepingTabs { tabs = snapshot.tabs }
        activeTabID = snapshot.activeTabID
        showingLibrary = snapshot.showingLibrary
        showingSettings = snapshot.showingSettings
        sidebarPage = snapshot.sidebarPage
        librarySelection = snapshot.librarySelection
        libraryLocationTitle = snapshot.libraryLocationTitle
        paneMode = snapshot.paneMode
        paneModeBeforeTemplate = snapshot.paneModeBeforeTemplate
    }

    func activateTab(_ tab: WorkspaceTab) {
        let snapshot = tabActivationSnapshot()
        if tab.id != activeTabID {
            if isEditingTemplate { paneMode = paneModeBeforeTemplate ?? .split }
        }
        let wasEditingTemplate = isEditingTemplate
        if tab.id != activeTabID {
            discardUnusedNewTab()
            // The home tab is the one surface that remembers All Documents,
            // Starred and Templates. Switching to any other tab folds it back
            // into the home icon; switching to home keeps it in place.
            if !tab.isHome {
                discardHomeTab()
            }
        }
        activeTabID = tab.id
        if tab.isSettings {
            showingSettings = true
            showingLibrary = false
            sidebarPage = .structure
            return
        }
        showingSettings = false
        if tab.isLibrary {
            showingLibrary = true
            sidebarPage = .library
            if let selection = tab.selection {
                librarySelection = selection
                libraryLocationTitle = tab.title
            }
            return
        }
        guard let path = tab.path else {
            showingLibrary = true
            sidebarPage = .library
            librarySelection = .newTab
            libraryLocationTitle = "New Tab"
            return
        }
        guard FileManager.default.fileExists(atPath: path.path) else {
            showError("Document Not Found", "“\(tab.title)” is no longer at \(path.path).")
            let removedIndex = tabs.firstIndex(where: { $0.id == tab.id }) ?? 0
            tabs.removeAll { $0.id == tab.id }
            if tab.id != snapshot.activeTabID {
                restoreTabActivation(snapshot, keepingTabs: true)
            } else if tabs.isEmpty {
                activeTabID = nil
                showNewTabPage()
            } else {
                activateTab(tabs[min(removedIndex, tabs.count - 1)])
            }
            return
        }
        // A template tab is a real editor page, never a project: activating it keeps
        // the template path so no root comment, recent entry or catalog link is written.
        if tab.isTemplate, !wasEditingTemplate { paneModeBeforeTemplate = paneMode }
        showingLibrary = false
        showingSettings = false
        sidebarPage = tab.isTemplate ? .library : .structure
        if root?.standardizedFileURL == path.standardizedFileURL {
            if tab.isTemplate { paneMode = .editor }
            if let doc = documents.first(where: { $0.url.standardizedFileURL == path.standardizedFileURL }) {
                openSource(doc.url)
            }
            return
        }
        guard switchToTab(path, asTemplate: tab.isTemplate) else {
            restoreTabActivation(snapshot)
            return
        }
        if tab.isTemplate {
            if let index = tabs.firstIndex(where: { $0.id == tab.id }) {
                tabs[index].isTemplate = true
                tabs[index].title = tab.title
            }
            paneMode = .editor
            showingLibrary = false
            showingSettings = false
            sidebarPage = .library
        }
    }

    @discardableResult
    private func switchToTab(_ path: URL, asTemplate: Bool = false) -> Bool {
        prepareToLeaveCurrentTab()
        // A document tab identifies a workspace root, even when two main files
        // share a directory and one already appears in the other's buffers.
        return openProject(path, explicitRoot: true, asTemplate: asTemplate)
    }

    /// Reorder a non-home tab among the scrollable tabs. The home tab is pinned
    /// and cannot be dragged or displaced.
    func moveTab(_ id: UUID, by delta: Int) {
        guard delta != 0,
              let index = tabs.firstIndex(where: { $0.id == id }),
              !tabs[index].isHome else { return }
        let homeTabs = tabs.filter(\.isHome)
        var others = tabs.filter { !$0.isHome }
        guard let current = others.firstIndex(where: { $0.id == id }) else { return }
        let target = min(max(0, current + delta), others.count - 1)
        guard target != current else { return }
        let tab = others.remove(at: current)
        others.insert(tab, at: target)
        tabs = homeTabs + others
    }

    /// A project tab owns all its open source drafts, including subfiles. A
    /// background project's buffers have already moved into its session store.
    func unsavedDocuments(forTab tab: WorkspaceTab) -> [SourceDocument] {
        guard let path = tab.path?.standardizedFileURL else { return [] }
        if path == root?.standardizedFileURL { return documents.filter(\.isDirty) }
        guard let state = sessionStore.load(root: path) else { return [] }
        return state.documents.compactMap { saved in
            let savedURL = URL(fileURLWithPath: saved.path).standardizedFileURL
            // The same file can also be open as a subfile of the active project.
            // Its live buffer is newer than the session copy, so saving the session
            // draft would overwrite those edits. Prefer (and save) the live buffer.
            if let live = documents.first(where: { $0.url.standardizedFileURL == savedURL }) {
                return live.isDirty ? live : nil
            }
            guard let text = saved.draft else { return nil }
            let document = SourceDocument(url: savedURL, text: text)
            document.savedText = saved.savedText ?? saved.diskText ?? ""
            document.diskText = saved.diskText ?? document.savedText
            return document.isDirty ? document : nil
        }
    }

    func closeTab(_ tab: WorkspaceTab) {
        guard tabs.contains(where: { $0.id == tab.id }), commitSidebarNameEdit() else { return }
        let dirty = unsavedDocuments(forTab: tab)
        if !dirty.isEmpty {
            // Explicit tab close keeps the synchronous seam for tests, while the
            // app uses the non-blocking overlay so the button never freezes.
            if let closeConfirmationHandler {
                guard closeConfirmationHandler(dirty) else { return }
                finishCloseTab(tab)
                return
            }
            QuillDialogCenter.shared.showSaveChanges(title: "Save Changes Before Closing?",
                detail: dirty.map { $0.url.lastPathComponent }.joined(separator: "\n")) { [weak self] choice in
                guard let self else { return }
                switch choice {
                case .save:
                    guard dirty.allSatisfy({ self.save($0, allowDetached: true) }) else { return }
                    self.finishCloseTab(tab)
                case .discard:
                    self.finishCloseTab(tab)
                case .cancel:
                    break
                }
            }
            return
        }
        finishCloseTab(tab)
    }

    private func finishCloseTab(_ tab: WorkspaceTab) {
        guard let removedIndex = tabs.firstIndex(where: { $0.id == tab.id }) else { return }
        let wasActive = activeTabID == tab.id
        if let path = tab.path?.standardizedFileURL {
            if path == root?.standardizedFileURL {
                // Resolve the whole workspace before activating its neighbour;
                // otherwise switching tabs would save discarded drafts again.
                persistSession(includeDrafts: false)
                sessionStore.flush()
                sessionTask?.cancel()
                indexTask?.cancel(); indexWorker?.cancel(); syncTask?.cancel(); autoCompileTask?.cancel()
                generation += 1; isIndexing = false
                root = nil; sourceDirectory = nil; documents = []; activeID = nil
                index = ProjectIndex(); history = []; historyPosition = -1
                pdfReadingState = nil; syncStatusMessage = nil; recoveryMessage = nil
                selectedNodes = [:]; expandedNodes = []; selectedFolder = nil; folderExpansionOrder = []
                window?.representedURL = nil
                window?.title = "QuillTeX"
                window?.isDocumentEdited = false
            } else if var state = sessionStore.load(root: path) {
                for index in state.documents.indices {
                    state.documents[index].draft = nil
                    state.documents[index].savedText = nil
                    state.documents[index].diskText = nil
                }
                sessionStore.save(state, updateLastWorkspace: false)
                sessionStore.flush()
            }
        }
        tabs.remove(at: removedIndex)
        fadingTabIDs.remove(tab.id)
        if let closedPath = tab.path?.standardizedFileURL,
           !tabs.contains(where: { $0.path?.standardizedFileURL == closedPath }) {
            // No tab can return to this workspace, so stop its compiler and
            // release its state. A project still open in another tab keeps its run.
            discardBuild(for: closedPath)
        }
        guard wasActive else { return }
        // The removed tab must not remain the activation fallback if the next
        // project fails to open.
        activeTabID = nil
        if tabs.isEmpty {
            showNewTabPage()
            return
        }
        let next = tabs[min(removedIndex, tabs.count - 1)]
        activateTab(next)
    }

    /// Turn the final tab back into the library home, keeping the open project
    /// buffers alive in case the user returns to them.
    func closeDocumentToLibrary() {
        prepareToLeaveCurrentTab()
        showingLibrary = true
        showingSettings = false
        sidebarPage = .library
        librarySelection = .all
        libraryLocationTitle = "All Documents"
    }

    var isEditingTemplate: Bool {
        guard let id = activeTabID else { return false }
        return tabs.first(where: { $0.id == id })?.isTemplate == true
    }

    /// Open a template as a direct editor page: no PDF preview, no compile
    /// controls, and no library/build side effects for the template file. Without
    /// an explicit new tab the active page becomes the template editor.
    func openTemplate(_ template: DocumentTemplate, inNewTab: Bool = false) {
        let wasEditingTemplate = isEditingTemplate
        let keepActive = activeTabID
        let previousSidebarPage = sidebarPage
        if !wasEditingTemplate { paneModeBeforeTemplate = paneMode }
        guard openProject(template.url, explicitRoot: true, asTemplate: true, newTab: inNewTab),
              root?.standardizedFileURL == template.url.standardizedFileURL else {
            activeTabID = keepActive
            sidebarPage = previousSidebarPage
            return
        }
        if let id = activeTabID, let index = tabs.firstIndex(where: { $0.id == id }) {
            tabs[index].isTemplate = true
            tabs[index].title = template.displayTitle
        }
        paneMode = .editor
        showingLibrary = false
        showingSettings = false
        sidebarPage = .library
    }

    var currentLibraryFolderID: UUID? {
        if case .folder(let id) = librarySelection { return id }
        return nil
    }

    /// Open the New Document sheet, optionally filing the result into a library folder.
    func openNewDocumentSheet(folderID: UUID? = nil) {
        pendingNewDocumentFolder = folderID
        showNewDocument = true
    }

    /// Create a new document from the dialog: one folder named after the document,
    /// with a same-named main .tex inside the configured default location.
    func createNewDocument(named name: String, projectName: String? = nil, template: DocumentTemplate?, in chosenDirectory: URL? = nil) {
        do {
            let source = template.flatMap { try? library.source(for: $0) } ?? ""
            let directory = chosenDirectory ?? LibraryPreferences.shared.newDocumentDirectory
            let main = try LibraryDocumentCreator.create(named: name, templateSource: source, in: directory)
            let entry = try catalog?.link(main, displayName: projectName ?? name)
            if let entry {
                if let folder = pendingNewDocumentFolder { catalog?.setFolder(entry.id, folderID: folder) }
                catalog?.touch(entry.id)
            }
            pendingNewDocumentFolder = nil
            showNewDocument = false
            prepareToLeaveCurrentTab()
            openProject(main, explicitRoot: true)
            if root?.standardizedFileURL == main.standardizedFileURL { sidebarPage = .structure }
        } catch {
            showError("Could Not Create Document", error.localizedDescription)
        }
    }
    func openPanel(folder: Bool = false, newTab: Bool = false) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        if folder {
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.message = "Choose the project folder."
        } else {
            panel.canChooseDirectories = true
            panel.canChooseFiles = true
            panel.message = "Choose a LaTeX file, or a folder of LaTeX documents."
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if folder {
            openFolder(url)
        } else if Self.directoryExists(url) {
            // A folder imports its main documents; subfiles are not separate entries.
            importFolder(at: url, into: nil, assignFolder: false, newTab: newTab)
        } else if url.pathExtension.lowercased() == "tex" {
            requestOpenProject(url, newTab: newTab)
        } else {
            showError("Choose a LaTeX File", "Select a .tex file, or a folder of LaTeX documents.")
        }
    }
    /// Adopt an existing folder as the project: use its `main.tex`, or ask which file
    /// is the main one. Used by the breadcrumb's parent-folder menu.
    func openFolder(_ url: URL) {
        let candidate = url.appendingPathComponent("main.tex")
        if FileManager.default.fileExists(atPath: candidate.path) { requestOpenProject(candidate) }
        else if let selected = chooseRoot(directory: url) { requestOpenProject(selected, explicitRoot: true) }
    }
    /// User-initiated opens name the project. Tab activation and recovery open it directly.
    func requestOpenProject(_ incoming: URL, explicitRoot: Bool = false, newTab: Bool = false) {
        let main = explicitRoot ? incoming : (try? Self.resolveMainFile(incoming).url) ?? incoming
        if catalog?.entry(forMainFile: main) != nil {
            openProject(incoming, explicitRoot: explicitRoot, newTab: newTab)
            return
        }
        projectNamePrompt = QuillPromptRequest(
            title: "Open Project",
            message: main.deletingLastPathComponent().path,
            initial: incoming.deletingPathExtension().lastPathComponent,
            placeholder: "Project Name",
            confirmTitle: "Open"
        ) { [weak self] name in
            guard let name else { return }
            self?.openProject(incoming, explicitRoot: explicitRoot, projectName: name, newTab: newTab)
        }
    }

    private func chooseRoot(directory: URL) -> URL? {
        let panel = NSOpenPanel(); panel.directoryURL = directory
        panel.allowedContentTypes = [UTType(filenameExtension: "tex") ?? .plainText]
        panel.message = "Choose the main .tex file."; panel.prompt = "Open Project"
        return panel.runModal() == .OK ? panel.url : nil
    }
    // MARK: - Folder access

    /// Whether the project folder can actually be listed. A folder the app may not
    /// read is the one failure mode a user cannot diagnose from the editor alone.
    @discardableResult
    func verifyFolderAccess(prompt: Bool = true) -> Bool {
        guard let directory else { needsFolderAccess = false; return true }
        let readable = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) != nil
        needsFolderAccess = !readable
        if readable { accessPromptedFor = nil }
        else if prompt, accessPromptedFor != directory { accessPromptedFor = directory; promptForFolderAccess() }
        return readable
    }

    func promptForFolderAccess() {
        guard let directory else { return }
        QuillDialogCenter.shared.showConfirm(
            title: "Allow Project Access?",
            message: "Allow access to “\(directory.lastPathComponent)” to open and save project files.",
            confirmTitle: "Grant Access…",
            secondaryTitle: "Open System Settings",
            completion: { [weak self] granted in
                if granted { self?.requestFolderAccess() }
            },
            secondaryCompletion: { [weak self] in self?.openPrivacySettings() })
    }

    /// Asking the user for the folder itself is what grants access to everything in
    /// it: macOS records the selection for the whole directory, not just one file.
    func requestFolderAccess() {
        guard let directory else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = directory.deletingLastPathComponent()
        panel.message = "Choose “\(directory.lastPathComponent)” to grant project access."
        panel.prompt = "Grant Access"
        guard panel.runModal() == .OK else { return }
        accessPromptedFor = nil
        verifyFolderAccess(prompt: false)
        refreshIndex(immediate: true)
    }

    func openPrivacySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") else { return }
        NSWorkspace.shared.open(url)
    }

    struct MainFileResolution {
        let url: URL
        let warning: String?
    }

    /// Only an explicit root directive changes a standalone open's main file.
    /// Invalid directives never prevent opening the original file for editing.
    static func resolveMainFile(_ incoming: URL) throws -> MainFileResolution {
        let incoming = incoming.standardizedFileURL
        var current = incoming
        var seen = Set<URL>()
        do {
            while true {
                guard seen.insert(current).inserted else {
                    throw ProjectError.message("The TeX root directives form a loop.")
                }
                guard current.pathExtension.lowercased() == "tex" else {
                    throw ProjectError.message("The TeX root must refer to a .tex file.")
                }
                let text = try String(contentsOf: current, encoding: .utf8)
                guard let directive = ProjectIndexer.rootDirective(in: text) else { break }
                let path = (directive as NSString).expandingTildeInPath
                let next = URL(fileURLWithPath: path, relativeTo: current.deletingLastPathComponent()).standardizedFileURL
                if next == current { break }
                current = next
            }
            return MainFileResolution(url: current, warning: nil)
        } catch {
            // Fail normally if the file the user actually opened is unreadable.
            _ = try String(contentsOf: incoming, encoding: .utf8)
            return MainFileResolution(url: incoming, warning: "The declared main file could not be used: \(error.localizedDescription)\nThis file is now the main file for this workspace.")
        }
    }

    /// The main file is fixed for this workspace. Opening another project uses
    /// the restoration path to configure a separate workspace root.
    func selectMainFile(_ incoming: URL) throws {
        let main = incoming.standardizedFileURL
        guard root == nil || root == main || restoringSession else {
            throw ProjectError.message("The main file is fixed for this project.")
        }
        if sourceDirectory == nil { sourceDirectory = root?.deletingLastPathComponent() ?? main.deletingLastPathComponent() }
        guard main.pathExtension.lowercased() == "tex" else {
            throw ProjectError.message("Choose a .tex file as the main file.")
        }
        let document: SourceDocument
        if let existing = documents.first(where: { $0.url == main }) { document = existing }
        else { document = SourceDocument(url: main, text: try String(contentsOf: main, encoding: .utf8)) }
        if root == main { activate(document); return }
        rememberCurrentLocation()
        indexTask?.cancel(); indexWorker?.cancel(); generation += 1; isIndexing = false
        syncTask?.cancel(); syncStatusMessage = nil; pdfReadingState = nil
        autoCompileTask?.cancel()
        // The outgoing project keeps its own controller and any running compile.
        activateBuild(for: main)
        root = main
        documents = [document] + documents.filter { $0.id != document.id }
        previewIsOutdated = previewIsOutdated || documents.contains { $0.isDirty }
        activeID = document.id
        index = ProjectIndex(); expandedNodes = []; selectedNodes = [:]; selectedFolder = nil; folderExpansionOrder = []
        window?.title = "QuillTeX — \(projectTitle(for: main))"
        window?.representedURL = main
        window?.isDocumentEdited = documents.contains { $0.isDirty }
        verifyFolderAccess()
        refreshIndex(immediate: true)
        if build.pdfURL == nil, !build.status.isRunning { adoptExistingPDF() }
        if !restoringSession, !openingTemplate { maintainProjectRootDirectives(replacingExisting: false) }
        if !openingTemplate {
            do { try library.record(main) } catch { showError("History Not Saved", error.localizedDescription) }
        }
        if !restoringSession, !openingTemplate, let catalog, let entry = try? catalog.link(main) {
            catalog.touch(entry.id)
        }
        sidebarPage = openingTemplate ? .library : .structure
        if !restoringSession { persistSession(force: true); sessionStore.flush() }
        scheduleSessionSave()
    }

    /// Open a document or project as this window's workspace. Opening another tab
    /// or document is not a close: the current tab hands its unsaved drafts to the
    /// session and no close confirmation interrupts the switch. Only an explicit
    /// close intent (closing a tab, window or app) passes `closeIntent: true`.
    /// Templates open through the same path with `asTemplate: true`, which skips
    /// root-directive maintenance, history and catalog links for the template file.
    @discardableResult
    func openProject(_ incoming: URL, explicitRoot: Bool = false, closeIntent: Bool = false,
                     asTemplate: Bool = false, projectName: String? = nil,
                     newTab: Bool = false) -> Bool {
        guard commitSidebarNameEdit() else { return false }
        let incoming = incoming.standardizedFileURL
        let outgoingRoot = root?.standardizedFileURL
        let wasOpeningTemplate = openingTemplate
        openingTemplate = openingTemplate || asTemplate
        defer { openingTemplate = wasOpeningTemplate }
        do {
            let recoverableMain = !FileManager.default.fileExists(atPath: incoming.path)
                && sessionStore.load(root: incoming)?.documents.contains(where: { $0.path == incoming.path && $0.draft != nil }) == true
            let resolution = explicitRoot || recoverableMain ? MainFileResolution(url: incoming, warning: nil) : try Self.resolveMainFile(incoming)
            let main = resolution.url
            if root == main {
                openSource(incoming)
            } else {
                let savedSession = sessionStore.load(root: main)
                let mainText: String
                do { mainText = try String(contentsOf: main, encoding: .utf8) }
                catch {
                    guard let draft = savedSession?.documents.first(where: { $0.path == main.path })?.draft else { throw error }
                    mainText = draft
                }
                if closeIntent {
                    guard confirmClose(documents) else { return false }
                    if !documents.isEmpty { persistSession(includeDrafts: false) }
                } else {
                    // Keep the outgoing tab's unsaved edits recoverable; the session
                    // draft is never overwritten by a later includeDrafts:false save.
                    prepareToLeaveCurrentTab()
                }
                restoringSession = true
                defer { restoringSession = false; scheduleSessionSave() }
                sessionClosed = false
                sourceDirectory = main.deletingLastPathComponent()
                if ProjectIndexer.isWithin(main, directory: incoming.deletingLastPathComponent()) {
                    sourceDirectory = incoming.deletingLastPathComponent()
                }
                recoveryMessage = nil
                documents = []; history = []; historyPosition = -1
                documents = [SourceDocument(url: main, text: mainText)]
                editorFraction = 0.5
                try selectMainFile(main)
                history = [EditorLocation(url: main, offset: 0)]; historyPosition = 0
                restoreSession(savedSession)
                if incoming != main { openSource(incoming) }
            }
            if !openingTemplate { maintainProjectRootDirectives(replacingExisting: false) }
            if let warning = resolution.warning { showError("Main File Directive", warning) }
            if !openingTemplate, let catalog {
                do {
                    let entry = try catalog.link(main, displayName: projectName)
                    catalog.touch(entry.id)
                } catch {
                    if projectName != nil { showError("Project Name Not Saved", error.localizedDescription) }
                }
            }
            window?.title = "QuillTeX — \(projectTitle(for: main))"
            registerDocumentTab(for: main, inNewTab: newTab, asTemplate: asTemplate)
            if let outgoingRoot, outgoingRoot != main.standardizedFileURL,
               !tabs.contains(where: { $0.path?.standardizedFileURL == outgoingRoot }) {
                // The outgoing project was replaced in this tab rather than kept
                // in a background tab, so nothing can show its compile anymore.
                discardBuild(for: outgoingRoot)
            }
            return true
        } catch {
            showError("Could Not Open Project", error.localizedDescription)
            return false
        }
    }

    func openSource(_ url: URL, offset: Int? = nil, recordHistory: Bool = true,
                    preserveDisplayMode: Bool = false) {
        guard commitSidebarNameEdit() else { return }
        let url = url.standardizedFileURL
        if !texProjectEnabled, recordHistory, url != root,
           let resolution = try? Self.resolveMainFile(url), resolution.url != root {
            openProject(url)
            return
        }
        do {
            if recordHistory { rememberCurrentLocation() }
            if activeDocument?.url != url {
                activeDocument?.pendingHighlightedLine = nil
                activeDocument?.editorSurface?.textView.clearSourceLineHighlight()
                syncTask?.cancel(); syncStatusMessage = nil
            }
            activeDocument?.editorSurface?.textView.breakUndoCoalescing()
            let doc: SourceDocument
            if let existing = documents.first(where: { $0.url == url }) { doc = existing }
            else { doc = SourceDocument(url: url, text: try String(contentsOf: url, encoding: .utf8)); documents.append(doc) }
            activeID = doc.id
            scheduleSessionSave()
            if let offset {
                doc.restoresEditorPosition = false
                doc.selection = NSRange(location: min(max(0, offset), (doc.text as NSString).length), length: 0)
                doc.editorSurface?.navigate(to: doc.selection)
            }
            if recordHistory {
                let next = EditorLocation(url: url, offset: doc.selection.location)
                if history.indices.contains(historyPosition), history[historyPosition] == next { return }
                history = Array(history.prefix(historyPosition + 1)); history.append(next); historyPosition = history.count - 1
            }
        } catch {
            if ProjectIndexer.isPermissionError(error) { verifyFolderAccess() }
            else { showError("Could Not Open File", error.localizedDescription) }
        }
    }
    func activate(_ doc: SourceDocument) { openSource(doc.url) }

    /// UTF-16 offset of the first character of a one-based line.
    static func offset(ofLine line: Int, in text: String) -> Int {
        guard line > 1 else { return 0 }
        let ns = text as NSString
        var position = 0, current = 1
        while current < line, position < ns.length {
            let next = NSMaxRange(ns.lineRange(for: NSRange(location: position, length: 0)))
            if next <= position { break }
            position = next; current += 1
        }
        return min(position, ns.length)
    }

    /// Opens a file at a one-based line — used by SyncTeX inverse search.
    func openSource(_ url: URL, line: Int) {
        let standardized = url.standardizedFileURL
        let text = documents.first { $0.url == standardized }?.text
            ?? (try? String(contentsOf: standardized, encoding: .utf8))
        guard let text else { return }
        openSource(standardized, offset: Self.offset(ofLine: line, in: text))
    }

    // MARK: - SyncTeX

    // MARK: - Compile choices

    /// Engine and strategy are remembered per project, falling back to the global
    /// default for a project that has never chosen one.
    var engine: BuildEngine {
        get { BuildSettings.shared.engine(forProject: directory) }
        set { BuildSettings.shared.setEngine(newValue, forProject: directory); objectWillChange.send() }
    }

    var strategy: BuildStrategy {
        get { BuildSettings.shared.strategy(forProject: directory) }
        set { BuildSettings.shared.setStrategy(newValue, forProject: directory); objectWillChange.send() }
    }

    var canSync: Bool { BuildSettings.shared.synctexPath != nil && build.pdfURL != nil }
    private func labelNode(for diagnostic: BuildDiagnostic) -> NavigationNode? {
        guard diagnostic.category == .references, let key = diagnostic.relatedKey else { return nil }
        func find(_ nodes: [NavigationNode]) -> NavigationNode? {
            for node in nodes {
                if node.kind == .label && node.title == key { return node }
                if let found = find(node.children) { return found }
            }
            return nil
        }
        return find(index.structure)
    }
    func resolvedDiagnostic(_ diagnostic: BuildDiagnostic) -> BuildDiagnostic? {
        if let file = diagnostic.file, ["tex", "sty", "cls", "bib"].contains(file.pathExtension.lowercased()) {
            var located = diagnostic; located.line = diagnostic.line ?? 1
            return located
        }
        guard let label = labelNode(for: diagnostic), let file = label.url else { return nil }
        var located = diagnostic; located.file = file; located.line = 1
        return located
    }
    func openDiagnostic(_ diagnostic: BuildDiagnostic) {
        build.selectDiagnostic(diagnostic)
        if let label = labelNode(for: diagnostic), diagnostic.message.localizedCaseInsensitiveContains("multiply"), let file = label.url {
            openSource(file, offset: label.offset)
        } else if let located = resolvedDiagnostic(diagnostic), let file = located.file {
            openSource(file, line: located.line ?? 1)
        } else { return }
        if diagnostic.category.isProofreading, canSync, let document = activeDocument {
            syncSourceToPDF(line: EditorSurface.lineNumber(atCharacter: document.selection.location, in: document.text))
        }
    }
    func navigateDiagnostic(_ offset: Int) {
        let candidates = build.diagnostics.compactMap(resolvedDiagnostic)
        guard let diagnostic = build.neighboringDiagnostic(offset: offset, in: candidates) else { return }
        sidebarVisible = true; sidebarMode = .result
        openDiagnostic(diagnostic)
    }

    /// Show a source line in the PDF: used by ⌘-click and by sidebar navigation.
    /// Does nothing when the project has never been built, which keeps those gestures
    /// harmless before the first compile.
    func syncSourceToPDF(line: Int) {
        guard let document = activeDocument else { return }
        guard let pdf = build.pdfURL else { syncStatusMessage = "Build the PDF first"; return }
        guard let synctex = BuildSettings.shared.synctexPath else { syncStatusMessage = "SyncTeX tool not configured"; return }
        syncTask?.cancel(); syncStatusMessage = "Locating in PDF…"
        let source = document.url, main = root, version = build.pdfVersion
        syncTask = Task { [weak self] in
            do {
                let found = try await SyncTeXService.forward(line: line, file: source, pdf: pdf, executable: synctex)
                guard !Task.isCancelled, let self, self.root == main, self.build.pdfVersion == version else { return }
                self.build.highlight(page: found.page, point: found.point, width: found.width, height: found.height)
                self.syncStatusMessage = nil
            } catch {
                guard !Task.isCancelled else { return }
                self?.syncStatusMessage = error.localizedDescription
            }
        }
    }

    /// ⌘-click in the PDF: open the matching source line.
    func syncPDFToSource(page: Int, point: CGPoint) {
        guard let pdf = build.pdfURL else { syncStatusMessage = "Build the PDF first"; return }
        guard let synctex = BuildSettings.shared.synctexPath else { syncStatusMessage = "SyncTeX tool not configured"; return }
        syncTask?.cancel(); syncStatusMessage = "Locating source…"
        let main = root, version = build.pdfVersion, sourceDirectory = directory
        syncTask = Task { [weak self] in
            do {
                let found = try await SyncTeXService.inverse(page: page, x: point.x, y: point.y, pdf: pdf, executable: synctex, sourceDirectory: sourceDirectory)
                guard !Task.isCancelled, let self, self.root == main, self.build.pdfVersion == version else { return }
                self.openSource(found.file, line: found.line)
                if let document = self.activeDocument, document.url == found.file.standardizedFileURL {
                    if let surface = document.editorSurface { surface.textView.highlightSourceLine(found.line) }
                    else { document.pendingHighlightedLine = found.line }
                }
                self.syncStatusMessage = nil
            } catch {
                guard !Task.isCancelled else { return }
                self?.syncStatusMessage = error.localizedDescription
            }
        }
    }
    func navigate(_ node: NavigationNode) {
        selectedNodes[sidebarMode] = node.id
        guard let url = node.url else { return }
        if node.kind == .folder || node.kind == .group { return }
        if node.kind == .resource { NSWorkspace.shared.open(url); return }
        openSource(url, offset: node.offset, preserveDisplayMode: true)
        let text = documents.first { $0.url == url.standardizedFileURL }?.text ?? ""
        let line = EditorSurface.lineNumber(atCharacter: node.offset, in: text)
        // Only the panes the user is actually looking at follow the outline: a
        // PDF-only window scrolls the PDF, a visible editor shows the source line,
        // and a split window does both. A hidden pane is left alone.
        if paneMode != .preview, let surface = activeDocument?.editorSurface {
            surface.textView.highlightSourceLine(line)
        }
        if paneMode != .editor,
           node.kind == .section || node.kind == .label || node.kind == .figure || node.kind == .table {
            syncSourceToPDF(line: line)
        }
    }
    private func rememberCurrentLocation() {
        if let doc = activeDocument, history.indices.contains(historyPosition) {
            history[historyPosition] = EditorLocation(url: doc.url, offset: doc.selection.location)
        }
    }
    func moveHistory(_ delta: Int) {
        let target = historyPosition + delta
        guard history.indices.contains(target) else { return }
        rememberCurrentLocation(); historyPosition = target
        let location = history[target]; openSource(location.url, offset: location.offset, recordHistory: false)
    }
    /// A newly typed include must become a subfile without waiting for a reopen.
    /// Wait for a short pause so a half-typed path is not treated as a reference,
    /// then follow the main file's include graph and annotate the new file.
    private func scheduleIncludePromotion(for url: URL) {
        guard !openingTemplate, !isEditingTemplate, let root else { return }
        let standardized = url.standardizedFileURL
        guard standardized == root.standardizedFileURL || indexedSourceURLs.contains(standardized) else { return }
        includePromotionTask?.cancel()
        includePromotionTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled, let self, !self.maintainingRootDirectives,
                  self.root != nil, !self.openingTemplate, !self.isEditingTemplate else { return }
            let signature = Self.includeSignature(in: self.maintenanceText(at: standardized) ?? "")
            // Ordinary prose edits leave the include list alone; skip the graph
            // walk unless the file's include commands actually changed.
            guard self.includeSignatures[standardized] != signature else { return }
            self.includeSignatures[standardized] = signature
            self.maintainProjectRootDirectives(replacingExisting: false)
        }
    }

    /// Source files in the last indexed include graph. Editing one of them can add
    /// another include even though it is not the main file.
    private var indexedSourceURLs: Set<URL> {
        func collect(_ nodes: [NavigationNode], into urls: inout Set<URL>) {
            for node in nodes {
                if node.kind == .source, let url = node.url { urls.insert(url.standardizedFileURL) }
                collect(node.children, into: &urls)
            }
        }
        var urls: Set<URL> = []
        collect(index.subfiles, into: &urls)
        return urls
    }

    func edited(_ doc: SourceDocument) {
        guard !maintainingRootDirectives else { return }
        if pendingRootDirectives.contains(doc.url), !doc.hasMarkedText {
            maintainProjectRootDirectives(replacingExisting: true, pendingOnly: true)
        }
        editRevision += 1; previewIsOutdated = true
        scheduleSessionSave()
        objectWillChange.send()
        let dirty = documents.contains { $0.isDirty }
        if window?.isDocumentEdited != dirty { window?.isDocumentEdited = dirty }
        refreshIndex()
        scheduleIncludePromotion(for: doc.url)
        scheduleAutoCompile()
    }
    @discardableResult func save(_ doc: SourceDocument, allowDetached: Bool = false) -> Bool {
        guard !doc.hasMarkedText else { showError("Finish Typing First", "Confirm the current input before saving."); return false }
        do {
            let current = try? String(contentsOf: doc.url, encoding: .utf8)
            if let current, current != doc.diskText {
                guard reconcile(doc, with: current, allowDetached: allowDetached) else { return false }
                if !doc.isDirty {
                    objectWillChange.send(); window?.isDocumentEdited = documents.contains { $0.isDirty }
                    refreshIndex(immediate: true)
                    return true
                }
            } else if current == nil {
                guard QuillDialog.confirm(title: "File Changed on Disk",
                                          message: "“\(doc.url.lastPathComponent)” is missing or unreadable. Replace it with your edits?",
                                          confirmTitle: "Overwrite") else { return false }
            }
            try doc.text.write(to: doc.url, atomically: true, encoding: .utf8)
            doc.savedText = doc.text; doc.diskText = doc.text
            objectWillChange.send(); window?.isDocumentEdited = documents.contains { $0.isDirty }
            refreshIndex(immediate: true); scheduleSessionSave(); return true
        } catch {
            if ProjectIndexer.isPermissionError(error) { verifyFolderAccess(prompt: false); promptForFolderAccess() }
            else { showError("Could Not Save", error.localizedDescription) }
            return false
        }
    }
    func updateActiveFile(_ destination: URL, tags: [String]) throws {
        guard let doc = activeDocument else { return }
        let previousProjectFiles = projectTeXFiles
        let oldURL = doc.url
        try updateDocumentFile(from: oldURL, to: destination, tags: tags)
        doc.url = destination
        if root == oldURL {
            root = destination
            migrateBuildSlot(from: oldURL, to: destination)
            try? library.record(destination)
            renameBuildArtifacts(from: oldURL, to: destination)
        }
        updateFileMonitoring()
        relocateDocumentReferences(from: oldURL, to: destination)
        indexCache.invalidateInventory()
        if selectedFolder == oldURL.deletingLastPathComponent() { selectedFolder = destination.deletingLastPathComponent() }
        objectWillChange.send()
        refreshIndex(immediate: true)
        updateProjectReferences(from: oldURL, to: destination, files: previousProjectFiles.filter { $0 != oldURL } + [destination])
        if root == destination {
            maintainProjectRootDirectives(replacingExisting: true,
                additionalFiles: previousProjectFiles.filter { $0 != oldURL } + [destination],
                previousRoot: oldURL)
        }
        persistSession(force: true); sessionStore.flush()
    }

    /// Keep every representation of a renamed source on the same path. The tab
    /// ID stays stable, and a custom project name remains independent of filenames.
    private func relocateDocumentReferences(from old: URL, to new: URL) {
        let oldStem = old.deletingPathExtension().lastPathComponent
        let entry = catalog?.entry(forMainFile: old)
        for index in tabs.indices where tabs[index].path?.standardizedFileURL == old.standardizedFileURL {
            tabs[index].path = new
            if tabs[index].title == oldStem { tabs[index].title = new.deletingPathExtension().lastPathComponent }
        }
        if let entry {
            do {
                try catalog?.relocate(entry.id, to: new.standardizedFileURL.path,
                    displayName: entry.displayName == oldStem ? new.deletingPathExtension().lastPathComponent : nil)
            } catch { recoveryMessage = "The file was renamed, but its library location could not be saved: " + error.localizedDescription }
        }
        // A background tab's drafts live in its session file. Renaming that main
        // file must carry those drafts to the new root, or the next activation
        // would open the renamed file without them.
        if root?.standardizedFileURL != new.standardizedFileURL,
           var state = sessionStore.load(root: old) {
            state.rootPath = new.standardizedFileURL.path
            for index in state.documents.indices
            where URL(fileURLWithPath: state.documents[index].path).standardizedFileURL == old.standardizedFileURL {
                state.documents[index].path = new.standardizedFileURL.path
            }
            if let activePath = state.activePath,
               URL(fileURLWithPath: activePath).standardizedFileURL == old.standardizedFileURL {
                state.activePath = new.standardizedFileURL.path
            }
            sessionStore.save(state, retiringRoots: [old], updateLastWorkspace: false)
        }
        history = history.map { $0.url == old ? EditorLocation(url: new, offset: $0.offset) : $0 }
        if root == new {
            retiredSessionRoots.insert(old)
            window?.representedURL = new
            window?.title = "QuillTeX — \(projectTitle(for: new))"
        }
    }

    /// LaTeX writes its outputs beside the main document with the same base name.
    /// Renaming the main file carries the compiled PDF and auxiliary files along,
    /// so the preview, SyncTeX and next compile keep using one set of outputs.
    private static let buildArtifactExtensions = [
        "pdf", "aux", "log", "out", "toc", "lof", "lot", "nav", "snm", "vrb",
        "synctex", "synctex.gz", "fls", "fdb_latexmk", "xdv", "dvi", "ps",
        "bbl", "blg", "bcf", "run.xml", "idx", "ind", "ilg", "glo", "gls", "glg",
        "acn", "acr", "alg", "loa"
    ]

    private func renameBuildArtifacts(from oldMain: URL, to newMain: URL) {
        let oldBase = oldMain.deletingPathExtension().lastPathComponent
        let newBase = newMain.deletingPathExtension().lastPathComponent
        guard !oldBase.isEmpty, !newBase.isEmpty, oldBase != newBase else { return }
        let output = buildOutputDirectory.standardizedFileURL
        let fileManager = FileManager.default
        var renamedPDF: URL?
        for suffix in Self.buildArtifactExtensions {
            let source = output.appendingPathComponent(oldBase + "." + suffix)
            let destination = output.appendingPathComponent(newBase + "." + suffix)
            guard fileManager.fileExists(atPath: source.path),
                  !fileManager.fileExists(atPath: destination.path) else { continue }
            do {
                try fileManager.moveItem(at: source, to: destination)
                if suffix == "pdf" { renamedPDF = destination }
            } catch {}
        }
        if let renamedPDF { build.followRenamedPDF(renamedPDF) }
    }

    @discardableResult
    func renameProjectFile(_ url: URL, to proposedName: String) throws -> URL {
        guard let directory, ProjectIndexer.isWithin(url, directory: directory) else {
            throw ProjectError.message("Choose a file inside this project.")
        }
        let name = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\"),
              !name.contains("\0"), !name.contains("\n"), !name.contains("\r") else {
            throw ProjectError.message("Enter a file name without path separators or line breaks.")
        }
        let filename = (name as NSString).pathExtension.isEmpty && !url.pathExtension.isEmpty ? name + "." + url.pathExtension : name
        let destination = url.deletingLastPathComponent().appendingPathComponent(filename).standardizedFileURL
        guard destination != url else { return url }
        let previousProjectFiles = projectTeXFiles
        let doc = documents.first { $0.url == url }
        guard doc?.hasMarkedText != true else { throw ProjectError.message("Finish the current input method composition before renaming.") }
        let tags = (try? url.resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []
        try updateDocumentFile(from: url, to: destination, tags: tags)
        doc?.url = destination
        if root == url {
            root = destination
            migrateBuildSlot(from: url, to: destination)
            try? library.record(destination)
            window?.representedURL = destination
            renameBuildArtifacts(from: url, to: destination)
        }
        relocateDocumentReferences(from: url, to: destination)
        selectedNodes[.folder] = "file:" + destination.path
        updateFileMonitoring(); indexCache.invalidateInventory()
        updateProjectReferences(from: url, to: destination, files: previousProjectFiles.filter { $0 != url } + [destination])
        if root == destination {
            maintainProjectRootDirectives(replacingExisting: true,
                additionalFiles: previousProjectFiles.filter { $0 != url } + [destination],
                previousRoot: url)
        }
        refreshIndex(immediate: true); persistSession(force: true); sessionStore.flush()
        return destination
    }

    @discardableResult
    func trashProjectFile(_ url: URL) throws -> Bool {
        guard let directory, ProjectIndexer.isWithin(url, directory: directory),
              (try url.resourceValues(forKeys: [.isDirectoryKey])).isDirectory != true else {
            throw ProjectError.message("Choose a file inside this project.")
        }
        let deletingMain = url == root
        let affected = deletingMain ? documents : documents.filter { $0.url == url }
        guard confirmClose(affected) else { return false }
        try moveFileToTrash(url)
        if deletingMain {
            persistSession(includeDrafts: false); sessionStore.flush()
            discardBuild(for: url)
            indexTask?.cancel(); indexWorker?.cancel(); syncTask?.cancel(); autoCompileTask?.cancel()
            generation += 1; isIndexing = false
            root = nil; sourceDirectory = nil; documents = []; activeID = nil
            index = ProjectIndex(); history = []; historyPosition = -1
            selectedNodes = [:]; expandedNodes = []; selectedFolder = nil; folderExpansionOrder = []
            pdfReadingState = nil; syncStatusMessage = nil
            window?.representedURL = nil
        } else {
            documents.removeAll { $0.url == url }
            if !documents.contains(where: { $0.id == activeID }) { activeID = documents.first?.id }
            history = history.filter { $0.url != url }
            historyPosition = min(historyPosition, history.count - 1)
            selectedNodes[.folder] = nil
            indexCache.invalidateInventory(); refreshIndex(immediate: true)
            persistSession(force: true); sessionStore.flush()
        }
        window?.isDocumentEdited = documents.contains { $0.isDirty }
        return true
    }

    var moveFileToTrash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }

    static func updatingFileReferences(in text: String, owner: URL, from old: URL, to new: URL) -> String {
        let clean = ProjectIndexer.masked(text)
        let matches = ProjectIndexer.matches(#"\\(?:input|include|subfile|includegraphics|addbibresource|bibliography)\*?(?:\[[^\]\r\n]*\])?[\t ]*\{([^{}\r\n]+)\}"#, in: clean)
        let result = NSMutableString(string: text)
        for match in matches.reversed() {
            let range = match.range(at: 1)
            let original = (text as NSString).substring(with: range)
            let parts = original.components(separatedBy: ",").map { part -> String in
                let path = part.trimmingCharacters(in: .whitespaces)
                guard !path.contains("\\"), !path.contains("#") else { return part }
                let target = URL(fileURLWithPath: path, relativeTo: owner.deletingLastPathComponent()).standardizedFileURL
                let hasExtension = !(path as NSString).pathExtension.isEmpty
                let resolved = hasExtension ? target : target.appendingPathExtension(old.pathExtension)
                guard resolved.path == old.standardizedFileURL.path else { return part }
                let replacement = path.hasPrefix("/") ? new.path : relativeFilePath(to: new, from: owner.deletingLastPathComponent())
                let final = hasExtension ? replacement : (replacement as NSString).deletingPathExtension
                return part.replacingOccurrences(of: path, with: final)
            }
            result.replaceCharacters(in: range, with: parts.joined(separator: ","))
        }
        return result as String
    }

    private func updateProjectReferences(from old: URL, to new: URL, files: [URL]) {
        guard old != new else { return }
        let wasMaintaining = maintainingRootDirectives
        maintainingRootDirectives = true
        defer { maintainingRootDirectives = wasMaintaining }
        for file in files where file.pathExtension.lowercased() == "tex" {
            do {
                let doc = documents.first { $0.url == file }
                if doc?.hasMarkedText == true { continue }
                var disk = try String(contentsOf: file, encoding: .utf8)
                if let doc, disk != doc.diskText {
                    guard reconcile(doc, with: disk) else { continue }
                    disk = try String(contentsOf: file, encoding: .utf8)
                }
                let updated = Self.updatingFileReferences(in: disk, owner: file, from: old, to: new)
                if disk != updated {
                    guard try String(contentsOf: file, encoding: .utf8) == disk else { continue }
                    try updated.write(to: file, atomically: true, encoding: .utf8)
                }
                if let doc {
                    let buffer = Self.updatingFileReferences(in: doc.text, owner: file, from: old, to: new)
                    doc.savedText = updated; doc.diskText = updated
                    applyMetadataText(buffer, to: doc)
                }
            } catch { recoveryMessage = "Could not update file references in " + file.lastPathComponent }
        }
    }

    func saveActive() {
        guard let doc = activeDocument, save(doc) else { return }
        compileAfterExplicitSave()
    }
    func saveAllFromCommand() {
        guard saveAll() else { return }
        compileAfterExplicitSave()
    }
    private func compileAfterExplicitSave() {
        guard BuildSettings.shared.mode == .manual, BuildSettings.shared.compileOnSave else { return }
        buildNow()
    }
    /// Returns false as soon as one document cannot be written, so a compile never
    /// runs against half-saved sources.
    @discardableResult
    func saveAll() -> Bool {
        for doc in documents where doc.isDirty {
            if !save(doc) { return false }
        }
        return true
    }
    func confirmClose(_ docs: [SourceDocument]) -> Bool {
        guard commitSidebarNameEdit() else { return false }
        if let closeConfirmationHandler { return closeConfirmationHandler(docs) }
        let dirty = docs.filter { $0.isDirty }
        guard !dirty.isEmpty else { return true }
        let names = dirty.map { $0.url.lastPathComponent }.joined(separator: "\n")
        let choice = QuillDialog.present(
            title: "Save Changes Before Closing?",
            width: 420,
            actions: [.primary("Save"),
                      .destructive("Discard Changes", code: 2)]) {
            QuillDialogMessage(names)
        }
        switch choice {
        case 1:
            let saved = dirty.allSatisfy { save($0) }
            if saved { persistSession(); sessionStore.flush() }
            return saved
        case 2: return true
        default: return false
        }
    }
    func close(_ doc: SourceDocument) {
        guard doc.url != root, confirmClose([doc]) else { return }
        if activeID == doc.id {
            syncTask?.cancel(); syncStatusMessage = nil
            activeID = documents.first?.id
        }
        documents.removeAll { $0.id == doc.id }
        persistSession(force: true); sessionStore.flush()
        window?.isDocumentEdited = documents.contains { $0.isDirty }
        refreshIndex(immediate: true)
    }
    // MARK: - Intermediate files

    /// Auxiliary files LaTeX, BibTeX and Biber regenerate on every build. The PDF
    /// and the sources are deliberately absent: clearing intermediates must never
    /// remove the document the reader is looking at.
    static let intermediateBuildSuffixes: [String] = [
        ".aux", ".log", ".toc", ".lof", ".lot", ".out", ".bbl", ".blg", ".bcf",
        ".run.xml", ".fls", ".fdb_latexmk", ".synctex", ".synctex.gz", ".synctex(busy)",
        ".xdv", ".dvi", ".ps", ".nav", ".snm", ".vrb", ".idx", ".ind", ".ilg", ".glo",
        ".gls", ".glg", ".acn", ".acr", ".alg", ".loa", ".thm", ".spl", ".brf",
        ".blx.bib", ".auxlock", ".dpth", ".md5", ".abspath", ".xmpi", ".xmpdata",
        ".upa", ".upb", ".pyg", ".pygtex"
    ]

    private static let sortedIntermediateBuildSuffixes =
        intermediateBuildSuffixes.sorted { $0.count > $1.count }

    /// The base name of an intermediate file (`main.run.xml` → `main`), or nil if
    /// the file is not one of the regenerable build artifacts.
    static func intermediateStem(of fileName: String) -> String? {
        let lower = fileName.lowercased()
        for suffix in sortedIntermediateBuildSuffixes where lower.hasSuffix(suffix) {
            let stem = String(fileName.dropLast(suffix.count))
            return stem.isEmpty ? nil : stem
        }
        return nil
    }

    static func isIntermediateBuildFile(_ url: URL) -> Bool {
        intermediateStem(of: url.lastPathComponent) != nil
    }

    /// Output folder for any main file, even a background tab's project.
    static func outputDirectory(forMain main: URL, configured: String) -> URL {
        let expanded = (configured as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded) }
        let base = main.deletingLastPathComponent()
        if expanded.isEmpty || expanded == "." { return base }
        return base.appendingPathComponent(expanded)
    }

    /// Remove the auxiliary files that belong to one main document, looking in
    /// both the output folder and the source folder. Returns how many existed.
    @discardableResult
    static func removeIntermediateFiles(main: URL, outputDirectory: URL) -> Int {
        let fileManager = FileManager.default
        let stem = main.deletingPathExtension().lastPathComponent
        guard !stem.isEmpty else { return 0 }
        var removed = 0
        var folders = Set<URL>()
        folders.insert(outputDirectory.standardizedFileURL)
        folders.insert(main.deletingLastPathComponent().standardizedFileURL)
        for folder in folders {
            guard let items = try? fileManager.contentsOfDirectory(
                at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else { continue }
            for item in items {
                guard intermediateStem(of: item.lastPathComponent) == stem,
                      (try? item.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                do {
                    try fileManager.removeItem(at: item)
                    removed += 1
                } catch {}
            }
        }
        return removed
    }

    /// Remove auxiliary files under a folder, but only for the TeX bases that
    /// exist there. A `.log` unrelated to any document in the folder is left alone.
    @discardableResult
    static func removeIntermediateFiles(in folder: URL) -> Int {
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(
            at: folder,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return 0 }
        var texStems = Set<String>()
        var intermediateFiles: [URL] = []
        for case let url as URL in enumerator {
            guard (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            if url.pathExtension.lowercased() == "tex" {
                texStems.insert(url.deletingPathExtension().lastPathComponent)
            } else if intermediateStem(of: url.lastPathComponent) != nil {
                intermediateFiles.append(url)
            }
        }
        var removed = 0
        for url in intermediateFiles {
            guard let stem = intermediateStem(of: url.lastPathComponent),
                  texStems.isEmpty || texStems.contains(stem) else { continue }
            do {
                try fileManager.removeItem(at: url)
                removed += 1
            } catch {}
        }
        return removed
    }

    /// Clear the intermediates for a sidebar/tab target. A folder is scanned
    /// recursively; a `.tex` file clears its own base name in the configured output
    /// directory and beside the source.
    @discardableResult
    func clearIntermediateFiles(at url: URL) -> Int {
        let standard = url.standardizedFileURL
        let isDirectory = (try? standard.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        let removed: Int
        if isDirectory {
            removed = Self.removeIntermediateFiles(in: standard)
        } else if standard.pathExtension.lowercased() == "tex" {
            let output = Self.outputDirectory(forMain: standard, configured: BuildSettings.shared.outputDirectory)
            removed = Self.removeIntermediateFiles(main: standard, outputDirectory: output)
        } else {
            return 0
        }
        if removed == 0 {
            QuillToast.shared.show("No intermediate files to clear")
        } else {
            QuillToast.shared.show("Cleared \(removed) intermediate file\(removed == 1 ? "" : "s")")
        }
        objectWillChange.send()
        return removed
    }

    @discardableResult
    func clearIntermediateFilesForProject() -> Int {
        guard let root else { return 0 }
        return clearIntermediateFiles(at: root)
    }

    @discardableResult
    func clearIntermediateFiles(forTabMain path: URL) -> Int {
        clearIntermediateFiles(at: path)
    }

    // MARK: - Building

    /// Where the compiler writes: "." is the folder the main file lives in (the
    /// default), any other relative value becomes a folder inside the project, and an
    /// absolute path is used as is.
    var buildOutputDirectory: URL {
        let configured = (BuildSettings.shared.outputDirectory as NSString).expandingTildeInPath
        if configured.hasPrefix("/") { return URL(fileURLWithPath: configured) }
        let base = directory ?? URL(fileURLWithPath: NSTemporaryDirectory())
        if configured.isEmpty || configured == "." { return base }
        return base.appendingPathComponent(configured)
    }

    var expectedPDF: URL? {
        guard let root else { return nil }
        return buildOutputDirectory.appendingPathComponent(root.deletingPathExtension().lastPathComponent + ".pdf")
    }

    /// Manual compile: save everything first, and stop if any save fails.
    func buildNow() {
        guard !isEditingTemplate else { return }
        guard let root else { return }
        let preflight = BuildSettings.shared.preflight(engine: engine, strategy: strategy)
        guard preflight.isReady else {
            showError("Compile Tools Missing", preflight.message)
            return
        }
        guard saveAll() else { return }
        let settings = BuildSettings.shared
        build.compile(BuildController.Request(mainFile: root,
                                              outputDirectory: buildOutputDirectory,
                                              engine: engine,
                                              steps: strategy.steps,
                                              toolPaths: settings.toolchain.paths,
                                              environment: settings.environment,
                                              sourceRevision: editRevision))
    }

    /// AUTO mode: save after typing settles, then compile after a second pause.
    func scheduleAutoCompile() {
        guard BuildSettings.shared.mode == .auto, root != nil else { return }
        autoCompileTask?.cancel()
        autoCompileTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(BuildSettings.shared.autoSaveDelay))
            guard !Task.isCancelled, let self, self.root != nil else { return }
            // Never save or build in the middle of an input method composition.
            guard !self.documents.contains(where: { $0.hasMarkedText }) else { return }
            guard self.saveAll() else { return }
            try? await Task.sleep(for: .seconds(BuildSettings.shared.autoCompileDelay))
            guard !Task.isCancelled, self.root != nil else { return }
            self.buildNow()
        }
    }

    /// Shows a PDF left behind by an earlier session without compiling again.
    func adoptExistingPDF() {
        autoCompileTask?.cancel()
        guard let pdf = expectedPDF, FileManager.default.fileExists(atPath: pdf.path) else { return }
        build.adoptExistingPDF(pdf)
        previewIsOutdated = previewIsOutdated || sourcesAreNewerThanPDF(documents.map(\.url))
    }

    private func sourcesAreNewerThanPDF(_ urls: [URL]) -> Bool {
        guard let pdf = build.pdfURL,
              let date = try? pdf.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return false }
        return urls.contains { url in
            guard let changed = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return false }
            return changed > date
        }
    }

    func refreshIndex(immediate: Bool = false) {
        indexTask?.cancel(); indexWorker?.cancel(); generation += 1
        let token = generation
        guard let root else { return }
        let snapshots = Dictionary(uniqueKeysWithValues: documents.map { ($0.url, $0.text) })
        indexTask = Task { [weak self] in
            if !immediate { try? await Task.sleep(for: .milliseconds(500)) }
            guard !Task.isCancelled else { return }
            self?.isIndexing = true
            guard let self else { return }
            let cache = self.indexCache
            let worker = Task.detached(priority: .userInitiated) { ProjectIndexer(root: root, overrides: snapshots, cache: cache).build() }
            self.indexWorker = worker
            let result = await worker.value
            guard !Task.isCancelled, token == self.generation else { return }
            self.index = result; self.isIndexing = false
            func sourceURLs(_ nodes: [NavigationNode]) -> [URL] {
                nodes.flatMap { node in (node.kind == .source ? node.url.map { [$0] } ?? [] : []) + sourceURLs(node.children) }
            }
            if self.sourcesAreNewerThanPDF(sourceURLs(result.subfiles) + [root]) { self.previewIsOutdated = true }
        }
    }
    func checkExternalChanges() {
        indexCache.invalidateInventory()
        guard !checkingExternal else { externalCheckPending = true; return }
        checkingExternal = true
        defer {
            checkingExternal = false
            if externalCheckPending { externalCheckPending = false; fileMonitor.requestCheck() }
        }
        for doc in documents {
            guard let text = try? String(contentsOf: doc.url, encoding: .utf8), text != doc.diskText else { continue }
            if doc.hasMarkedText { fileMonitor.requestCheck(); continue }
            _ = reconcile(doc, with: text)
        }
        refreshExternalPDF()
        objectWillChange.send(); window?.isDocumentEdited = documents.contains { $0.isDirty }
        refreshIndex(immediate: true)
    }

    @discardableResult
    private func reconcile(_ doc: SourceDocument, with external: String, allowDetached: Bool = false) -> Bool {
        var text = external
        while text != doc.diskText {
            if !doc.isDirty || doc.text == text { replace(doc, with: text); return true }
            let choice: ExternalChangeChoice
            if let externalChangeDecision {
                choice = externalChangeDecision(doc)
            }
            else {
                let result = QuillDialog.present(
                    title: "External Change Detected",
                    width: 420,
                    actions: [.primary("Keep My Edits"),
                              .secondary("Use External Version", code: 2)]) {
                    QuillDialogMessage("“\(doc.url.lastPathComponent)” changed on disk. Keep your edits or use the external version?")
                }
                choice = result == 2 ? .useExternal : .keepMine
            }
            // The file may change again while the user is deciding. Never accept
            // a stale snapshot, or overwrite a file which disappeared meanwhile.
            guard allowDetached || documents.contains(where: { $0 === doc }),
                  let latest = try? String(contentsOf: doc.url, encoding: .utf8) else { return false }
            if latest != text { text = latest; continue }
            if choice == .useExternal { replace(doc, with: text) }
            else {
                doc.diskText = text; doc.savedText = text
                scheduleSessionSave()
            }
        }
        return true
    }

    private func refreshExternalPDF() {
        // A compiler can briefly truncate its output. Keep displaying the last
        // valid document until the build finishes or a valid external PDF arrives.
        guard !build.status.isRunning, let pdf = expectedPDF,
              let data = try? Data(contentsOf: pdf), data != observedPDFData,
              let document = PDFDocument(data: data), document.pageCount > 0 else { return }
        build.adoptExistingPDF(pdf)
        previewIsOutdated = documents.contains { $0.isDirty } || sourcesAreNewerThanPDF(documents.map(\.url))
    }
    private func replace(_ doc: SourceDocument, with text: String) {
        editRevision += 1; previewIsOutdated = true
        doc.text = text; doc.savedText = text; doc.diskText = text
        let length = (text as NSString).length
        doc.selection.location = min(doc.selection.location, length)
        doc.selection.length = min(doc.selection.length, length - doc.selection.location)
        doc.undoManager.removeAllActions()
        doc.editorSurface?.reloadFromDisk()
        scheduleSessionSave()
    }
}

/// Watch both the file and its directory: many editors save by renaming a new
/// inode over the old one. Re-arm after each settled event so subsequent writes
/// follow the replacement, including files created after opening the workspace.
@MainActor
private final class ProjectFileMonitor {
    private var urls: Set<URL> = []
    private var sources: [DispatchSourceFileSystemObject] = []
    private var pending: DispatchWorkItem?
    private var onChange: (() -> Void)?

    func watch(_ urls: Set<URL>, onChange: @escaping () -> Void) {
        self.onChange = onChange
        guard self.urls != urls else { return }
        self.urls = urls
        rearm()
        requestCheck()
    }

    func requestCheck() {
        guard !urls.isEmpty else { return }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.rearm()
                self.onChange?()
            }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private func rearm() {
        sources.forEach { $0.cancel() }; sources = []
        var paths = urls
        for url in urls {
            var parent = url.deletingLastPathComponent()
            while !FileManager.default.fileExists(atPath: parent.path), parent.path != "/" {
                parent = parent.deletingLastPathComponent()
            }
            paths.insert(parent)
        }
        for url in paths {
            let descriptor = open(url.path, O_EVTONLY)
            guard descriptor >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor,
                eventMask: [.write, .extend, .attrib, .rename, .delete, .revoke], queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.requestCheck() }
            }
            source.setCancelHandler { Darwin.close(descriptor) }
            sources.append(source)
            source.resume()
        }
    }

    func stop() {
        pending?.cancel(); pending = nil
        sources.forEach { $0.cancel() }; sources = []
        urls = []; onChange = nil
    }

    deinit { pending?.cancel(); sources.forEach { $0.cancel() } }
}

enum ProjectError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

/// Move without overwriting another file; roll back a move if metadata cannot be written.
@MainActor
private func updateDocumentFile(from oldURL: URL, to destination: URL, tags: [String]) throws {
    guard destination.pathExtension.lowercased() == oldURL.pathExtension.lowercased() else {
        throw NSError(domain: "DocumentName", code: 2, userInfo: [NSLocalizedDescriptionKey: "Keep the original file extension."])
    }
    let moved = oldURL.standardizedFileURL != destination.standardizedFileURL
    if moved { try FileManager.default.moveItem(at: oldURL, to: destination) }
    do {
        let currentTags = (try? destination.resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []
        if currentTags != tags { try (destination as NSURL).setResourceValue(tags, forKey: .tagNamesKey) }
    } catch {
        if moved { try FileManager.default.moveItem(at: destination, to: oldURL) }
        throw error
    }
}
