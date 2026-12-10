import SwiftUI
import AppKit

@main
struct QuillTeXApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    init() {
        // The hover underline is immediate; the system tooltip delay should not
        // make the two feel disconnected. Registering the AppKit default keeps
        // tooltips effectively instant without persisting a preference; an
        // explicit user value still wins.
        UserDefaults.standard.register(defaults: ["NSInitialToolTipDelay": 0.0])
        // Each window owns one writing workspace, so system window tabbing is not part
        // of the document workflow and its automatic View-menu commands stay hidden.
        NSWindow.allowsAutomaticWindowTabbing = false
        AppUpdater.shared.start()
    }
    var body: some Scene {
        WindowGroup(id: "workspace", for: URL.self) { url in
            WorkspaceView(openURL: url.wrappedValue)
        }
            .defaultSize(width: ChromeMetrics.workspaceWindowSize.width, height: ChromeMetrics.workspaceWindowSize.height)
            .windowStyle(.hiddenTitleBar)
            .commands { ProjectCommands() }
    }
}

struct ProjectCommands: Commands {
    @ObservedObject private var updater = AppUpdater.shared
    @FocusedObject private var store: ProjectStore?
    @FocusedValue(\.pdfPreviewControls) private var pdfControls
    @Environment(\.openWindow) private var openWindow
    @Environment(\.undoManager) private var undoManager
    private var editUndoManager: UndoManager? {
        if let textView = NSApp.keyWindow?.firstResponder as? NSTextView { return textView.undoManager }
        return store?.activeDocument?.undoManager ?? undoManager
    }
    private func openProjectPanel() {
        if let store { store.openPanel() }
        else { AppDelegate.pendingOpenPanel = false; openWindow(id: "workspace") }
    }
    var body: some Commands {
        CommandGroup(replacing: .undoRedo) {
            Button("Undo") { editUndoManager?.undo() }
                .keyboardShortcut("z").disabled(editUndoManager?.canUndo != true)
            Button("Redo") { editUndoManager?.redo() }
                .keyboardShortcut("z", modifiers: [.command, .shift]).disabled(editUndoManager?.canRedo != true)
        }
        CommandGroup(after: .textEditing) {
            Button("Show Completions") { (NSApp.keyWindow?.firstResponder as? SourceTextView)?.complete(nil) }
                .keyboardShortcut(CompletionShortcut.standard.equivalent, modifiers: [])
                .disabled(store?.activeDocument == nil)
        }
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") {
                if let store { store.openSettingsTab() }
                else { AppDelegate.pendingSettings = true; openWindow(id: "workspace") }
            }.keyboardShortcut(",", modifiers: .command)
            Button("Check for Updates…") { updater.checkForUpdates() }
                .disabled(!updater.canCheckForUpdates)
        }
        CommandGroup(replacing: .newItem) {
            Button("New Document…") {
                if let store { store.openNewDocumentSheet() }
                else { AppDelegate.pendingNewDocument = true; openWindow(id: "workspace") }
            }.keyboardShortcut("n")
            Button("New Window") { openWindow(id: "workspace") }.keyboardShortcut("n", modifiers: [.command, .shift])
            Button("Open LaTeX File or Folder…") { openProjectPanel() }.keyboardShortcut("o")
            Divider()
            Button("Reveal Project in Finder") {
                if let directory = store?.directory { NSWorkspace.shared.open(directory) }
            }.disabled(store?.root == nil)
        }
        CommandGroup(replacing: .saveItem) {
            Button("Rename…") {
                if let url = store?.activeDocument?.url { store?.requestRenameFile(url) }
            }.keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(store?.activeDocument == nil || store?.root == nil)
            Button("Save") { store?.saveActive() }.keyboardShortcut("s").disabled(store?.activeDocument == nil)
            Button("Save All") { store?.saveAllFromCommand() }.keyboardShortcut("s", modifiers: [.command, .option]).disabled(store?.root == nil)
        }
        CommandMenu("Compile") {
            Button("Compile Document") { store?.buildNow() }
                .keyboardShortcut("t")
                .disabled(store?.root == nil)
            Button("Compile Settings…") { store?.showBuildSettings = true }
            Divider()
            Button("Cancel Build") { store?.build.cancel() }.disabled(store?.build.status.isRunning != true)
        }
        CommandMenu("Navigate") {
            Button("Back") { store?.moveHistory(-1) }.keyboardShortcut("[", modifiers: [.command]).disabled(store?.canGoBack != true)
            Button("Forward") { store?.moveHistory(1) }.keyboardShortcut("]", modifiers: [.command]).disabled(store?.canGoForward != true)
            Button("Previous Problem") { store?.navigateDiagnostic(-1) }
                .keyboardShortcut(.upArrow, modifiers: [.command, .control])
                .disabled(store?.build.diagnostics.compactMap({ store?.resolvedDiagnostic($0) }).isEmpty != false)
            Button("Next Problem") { store?.navigateDiagnostic(1) }
                .keyboardShortcut(.downArrow, modifiers: [.command, .control])
                .disabled(store?.build.diagnostics.compactMap({ store?.resolvedDiagnostic($0) }).isEmpty != false)
        }
        CommandGroup(after: .sidebar) {
            Button("All Documents") { store?.showLibrary(selection: .all, title: "All Documents") }.keyboardShortcut("l", modifiers: [.command, .shift])
            Button("Show or Hide Sidebar") { store?.sidebarVisible.toggle() }.keyboardShortcut("s", modifiers: [.command, .control])
            Button("Editor Only") { store?.paneMode = .editor }.keyboardShortcut("1", modifiers: [.command, .option])
            Button("Editor and PDF") { store?.showEditorAndPDF() }.keyboardShortcut("2", modifiers: [.command, .option])
            Button("PDF Only") { store?.paneMode = .preview }.keyboardShortcut("3", modifiers: [.command, .option])
            Divider()
            Button("Zoom In") { pdfControls?.zoomIn() }.keyboardShortcut("=")
                .disabled(pdfControls?.hasDocument != true)
            Button("Zoom Out") { pdfControls?.zoomOut() }.keyboardShortcut("-")
                .disabled(pdfControls?.hasDocument != true)
            Button("Actual Size") { pdfControls?.actualSize() }.keyboardShortcut("0")
                .disabled(pdfControls?.hasDocument != true)
            Button("Fit Width") { pdfControls?.fitWidth() }.disabled(pdfControls?.hasDocument != true)
        }
    }
}

@MainActor final class WeakProject {
    weak var value: ProjectStore?
    init(_ value: ProjectStore) { self.value = value }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    static var stores: [ObjectIdentifier: WeakProject] = [:]
    static var pendingOpenURLs: [URL] = []
    static var openWorkspace: ((URL) -> Void)?
    static var pendingOpenPanel: Bool?
    static var pendingNewDocument = false
    static var pendingSettings = false
    /// `--open <path>` on the command line. Claimed once, by the launch window, so a
    /// later "New Window" starts at the launcher instead of reopening the project.
    private static var launchDocument: String? = {
        guard let index = CommandLine.arguments.firstIndex(of: "--open"),
              CommandLine.arguments.indices.contains(index + 1) else { return nil }
        return CommandLine.arguments[index + 1]
    }()
    static func consumeLaunchDocument() -> URL? {
        guard let path = launchDocument else { return nil }
        launchDocument = nil
        return URL(fileURLWithPath: path)
    }
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        AppUpdater.shared.start()
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        for item in Self.stores.values {
            if let store = item.value, !store.confirmClose(store.documents) { return .terminateCancel }
        }
        for item in Self.stores.values { item.value?.finishClosing() }
        return .terminateNow
    }
    func application(_ sender: NSApplication, open urls: [URL]) {
        Self.openDocuments(urls)
    }
    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        Self.openDocuments(filenames.map { URL(fileURLWithPath: $0) })
        sender.reply(toOpenOrPrint: .success)
    }
    static func openDocuments(_ urls: [URL]) {
        for incoming in urls where incoming.isFileURL {
            let url = incoming.standardizedFileURL
            let stores = Self.stores.values.compactMap(\.value)
            let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            let directory = isFolder ? url : url.deletingLastPathComponent()
            if let existing = stores.first(where: { store in
                store.projectNamePrompt == nil && !store.isEditingTemplate && store.directory?.path == directory.path
            }) {
                existing.requestOpenProject(url)
                existing.window?.makeKeyAndOrderFront(nil)
            } else if let welcome = stores.first(where: { $0.root == nil && $0.projectNamePrompt == nil }) {
                welcome.requestOpenProject(url)
                welcome.window?.makeKeyAndOrderFront(nil)
            } else if let openWorkspace = Self.openWorkspace {
                openWorkspace(url)
            } else {
                Self.pendingOpenURLs.append(url)
            }
        }
    }
}

